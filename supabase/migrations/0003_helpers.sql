-- ============================================================================
-- 0003 - Fungsi bantu (schema app)
-- ============================================================================
-- Semua SECURITY DEFINER agar bisa membaca tabel tanpa memicu rekursi policy.
-- Semuanya STABLE dan memakai search_path tetap (mencegah search_path attack).
-- ----------------------------------------------------------------------------

create or replace function app.current_employee_id()
returns uuid
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_id uuid;
begin
  select e.id into v_id
  from public.employees e
  where e.user_id = auth.uid()
    and e.is_active
  limit 1;
  return v_id;
end;
$$;

comment on function app.current_employee_id is 'ID karyawan milik user yang sedang login.';

create or replace function app.current_company_id()
returns uuid
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_id uuid;
begin
  select e.company_id into v_id
  from public.employees e
  where e.user_id = auth.uid()
  limit 1;
  return v_id;
end;
$$;

create or replace function app.is_superadmin()
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  return exists (
    select 1 from public.platform_admins pa
    where pa.user_id = auth.uid() and pa.is_active
  );
end;
$$;

comment on function app.is_superadmin is
  'Superadmin platform (owner). Terpisah dari peran tenant; tidak otomatis boleh membaca absensi.';

create or replace function app.current_role()
returns app.member_role
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_role app.member_role;
begin
  select e.role into v_role
  from public.employees e
  where e.user_id = auth.uid()
  limit 1;
  return v_role;
end;
$$;

create or replace function app.is_company_admin()
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  return app.current_role() = 'company_admin';
end;
$$;

create or replace function app.can_manage_hr()
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  return app.current_role() in ('hr_admin', 'company_admin');
end;
$$;

-- ----------------------------------------------------------------------------
-- Cakupan pandang terhadap seorang karyawan.
-- Sengaja TIDAK memberi akses ke superadmin platform: owner hanya melihat
-- agregat tenant, bukan isi absensi per orang.
-- ----------------------------------------------------------------------------
create or replace function app.can_view_employee(p_employee_id uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_company    uuid;
  v_supervisor uuid;
  v_department uuid;
  v_me         uuid;
begin
  if p_employee_id is null then
    return false;
  end if;

  v_me := app.current_employee_id();
  if v_me is not null and p_employee_id = v_me then
    return true;
  end if;

  select e.company_id, e.supervisor_id, e.department_id
    into v_company, v_supervisor, v_department
  from public.employees e
  where e.id = p_employee_id;

  if v_company is null or v_company is distinct from app.current_company_id() then
    return false;
  end if;

  if app.can_manage_hr() then
    return true;
  end if;

  -- atasan langsung
  if v_supervisor is not null and v_supervisor = v_me then
    return true;
  end if;

  -- kepala divisi
  return exists (
    select 1 from public.departments d
    where d.id = v_department
      and d.head_employee_id = v_me
  );
end;
$$;

create or replace function app.can_approve_for(p_employee_id uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  return app.can_view_employee(p_employee_id) and app.current_role() is not null
         and app.current_role() <> 'employee';
end;
$$;

-- ----------------------------------------------------------------------------
-- Utilitas geografis
-- ----------------------------------------------------------------------------
create or replace function app.haversine_m(
  p_lat1 double precision,
  p_lng1 double precision,
  p_lat2 double precision,
  p_lng2 double precision
)
returns double precision
language sql
immutable
as $$
  select case
    when p_lat1 is null or p_lng1 is null or p_lat2 is null or p_lng2 is null then null
    else 2 * 6371000 * asin(
      sqrt(
        power(sin(radians(p_lat2 - p_lat1) / 2), 2) +
        cos(radians(p_lat1)) * cos(radians(p_lat2)) *
        power(sin(radians(p_lng2 - p_lng1) / 2), 2)
      )
    )
  end;
$$;

comment on function app.haversine_m is 'Jarak meter antara dua koordinat (rumus haversine).';

-- ----------------------------------------------------------------------------
-- Tanggal kerja menurut zona waktu cabang.
-- Shift malam yang melewati tengah malam tetap dihitung milik tanggal mulai.
-- ----------------------------------------------------------------------------
create or replace function app.work_date_for(
  p_company_id uuid,
  p_at         timestamptz,
  p_shift_id   uuid default null
)
returns date
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_tz       text;
  v_local_ts timestamp;
  v_date     date;
begin
  select coalesce(c.timezone, 'Asia/Jakarta') into v_tz
  from public.companies c where c.id = p_company_id;

  v_tz := coalesce(v_tz, 'Asia/Jakarta');
  v_local_ts := (coalesce(p_at, now()) at time zone v_tz);
  v_date := v_local_ts::date;

  if p_shift_id is not null then
    declare
      v_start time;
      v_end   time;
      v_cross boolean;
    begin
      select s.start_time, s.end_time, s.crosses_midnight
        into v_start, v_end, v_cross
      from public.shifts s where s.id = p_shift_id;

      if coalesce(v_cross, false) and v_local_ts::time < v_end then
        v_date := v_date - 1;
      end if;
    end;
  end if;

  return v_date;
end;
$$;

-- ----------------------------------------------------------------------------
-- Hari kerja menurut jadwal: hari libur nasional, pengecualian jadwal, lalu
-- pola hari kerja pada shift.
-- ----------------------------------------------------------------------------
create or replace function app.is_working_day(
  p_company_id  uuid,
  p_employee_id uuid,
  p_date        date
)
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_is_off    boolean;
  v_work_days smallint[];
begin
  if exists (
    select 1 from public.holidays h
    where h.company_id = p_company_id and h.holiday_date = p_date
  ) then
    return false;
  end if;

  select sa.is_day_off
    into v_is_off
  from public.shift_assignments sa
  where sa.employee_id = p_employee_id and sa.work_date = p_date;

  if found then
    return not v_is_off;
  end if;

  select s.work_days
    into v_work_days
  from public.employees e
  join public.shifts s on s.id = e.default_shift_id
  where e.id = p_employee_id;

  if v_work_days is null then
    v_work_days := array[1, 2, 3, 4, 5]::smallint[];  -- default Senin-Jumat
  end if;

  return extract(isodow from p_date)::smallint = any (v_work_days);
end;
$$;

-- ----------------------------------------------------------------------------
-- Upah per jam untuk lembur: 1/173 x (gaji pokok + tunjangan tetap)
-- ----------------------------------------------------------------------------
create or replace function app.hourly_wage(
  p_employee_id uuid,
  p_date        date
)
returns numeric
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_wage numeric(14, 2);
begin
  select ec.monthly_wage into v_wage
  from public.employee_compensations ec
  where ec.employee_id = p_employee_id
    and ec.effective_from <= p_date
    and (ec.effective_to is null or ec.effective_to >= p_date)
  order by ec.effective_from desc
  limit 1;

  return round(coalesce(v_wage, 0) / 173.0, 2);
end;
$$;

comment on function app.hourly_wage is
  'Upah sejam = 1/173 x upah sebulan (PP 35/2021). 0 bila kompensasi belum diisi.';
