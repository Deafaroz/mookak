-- ============================================================================
-- 0023 - Atasan otomatis dari divisi
-- ============================================================================
-- Atasan TIDAK dipilih manual. Cukup isi divisi karyawan:
--   * supervisor divisi otomatis menjadi atasan semua anggota divisi itu
--   * karyawan yang baru masuk divisi langsung mendapat atasan
--   * saat supervisor berganti / pindah divisi, atasannya ikut menyesuaikan
-- Dengan begitu pengajuan cuti & lembur langsung mengalir ke atasan yang benar
-- tanpa HR harus mengisi satu per satu.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Siapa supervisor satu divisi?
-- Prioritas: kepala divisi (departments.head_employee_id) bila ada, lalu
-- karyawan aktif berperan supervisor di divisi tersebut.
-- ----------------------------------------------------------------------------
create or replace function app.department_supervisor(p_company uuid, p_department uuid)
returns uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce(
    (
      select d.head_employee_id
      from public.departments d
      join public.employees h on h.id = d.head_employee_id
      where d.id = p_department
        and d.company_id = p_company
        and h.is_active
    ),
    (
      select e.id
      from public.employees e
      where e.company_id = p_company
        and e.department_id = p_department
        and e.role = 'supervisor'
        and e.is_active
      order by e.joined_at asc, e.created_at asc
      limit 1
    )
  );
$$;

comment on function app.department_supervisor is
  'Supervisor satu divisi: kepala divisi, atau karyawan aktif berperan supervisor di divisi itu.';

-- ----------------------------------------------------------------------------
-- Atasan bagi supervisor itu sendiri: HR lebih dulu, lalu admin perusahaan.
-- Supaya supervisor juga bisa mengajukan cuti/lembur, tidak menilai sendiri.
-- ----------------------------------------------------------------------------
create or replace function app.department_upper(p_company uuid, p_head uuid)
returns uuid
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select e.id
  from public.employees e
  where e.company_id = p_company
    and e.is_active
    and e.id <> p_head
    and e.role in ('hr_admin', 'company_admin')
  order by case e.role when 'hr_admin' then 0 else 1 end, e.created_at asc
  limit 1;
$$;

comment on function app.department_upper is
  'Atasan bagi kepala divisi: HR, lalu admin perusahaan.';

-- ----------------------------------------------------------------------------
-- Menyamakan atasan seluruh anggota satu divisi.
-- Hanya kolom supervisor_id yang disentuh, jadi trigger divisi tidak berulang.
-- ----------------------------------------------------------------------------
create or replace function app.sync_department_supervisor(p_company uuid, p_department uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_head  uuid;
  v_upper uuid;
begin
  if p_company is null or p_department is null then
    return;
  end if;

  v_head := app.department_supervisor(p_company, p_department);
  if v_head is null then
    return;
  end if;

  -- Semua anggota divisi (kecuali supervisor itu sendiri) beratasankan dia.
  update public.employees e
     set supervisor_id = v_head
   where e.company_id = p_company
     and e.department_id = p_department
     and e.is_active
     and e.id <> v_head
     and e.supervisor_id is distinct from v_head;

  -- Supervisor tetap punya atasan sendiri supaya bisa mengajukan cuti/lembur.
  v_upper := app.department_upper(p_company, v_head);

  update public.employees e
     set supervisor_id = v_upper
   where e.id = v_head
     and e.supervisor_id is distinct from v_upper;
end;
$$;

comment on function app.sync_department_supervisor is
  'Menyamakan atasan semua anggota divisi dengan supervisor divisi itu.';

-- ----------------------------------------------------------------------------
-- Saat karyawan disimpan: atasan langsung diisi dari divisinya.
-- ----------------------------------------------------------------------------
create or replace function app.set_employee_supervisor()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_head uuid;
begin
  if new.department_id is null then
    return new;
  end if;

  v_head := app.department_supervisor(new.company_id, new.department_id);

  if v_head is not null and v_head <> new.id then
    new.supervisor_id := v_head;
  end if;

  return new;
end;
$$;

comment on function app.set_employee_supervisor is
  'Mengisi atasan karyawan dari supervisor divisinya. Tidak diisi manual.';

drop trigger if exists trg_employees_supervisor_auto on public.employees;

create trigger trg_employees_supervisor_auto
  before insert or update of department_id, role on public.employees
  for each row execute function app.set_employee_supervisor();

-- ----------------------------------------------------------------------------
-- Setelah perubahan tersimpan: rapikan atasan seluruh anggota divisi, termasuk
-- divisi lama bila karyawan pindah divisi.
-- ----------------------------------------------------------------------------
create or replace function app.after_employee_department_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'UPDATE' and old.department_id is not null
     and old.department_id is distinct from new.department_id then
    perform app.sync_department_supervisor(old.company_id, old.department_id);
  end if;

  if new.department_id is not null then
    perform app.sync_department_supervisor(new.company_id, new.department_id);
  end if;

  return null;
end;
$$;

drop trigger if exists trg_employees_supervisor_sync on public.employees;

create trigger trg_employees_supervisor_sync
  after insert or update of department_id, role, is_active on public.employees
  for each row execute function app.after_employee_department_change();

-- ----------------------------------------------------------------------------
-- Bila kepala divisi ditunjuk langsung di tabel divisi, atasan ikut menyesuaikan.
-- ----------------------------------------------------------------------------
create or replace function app.after_department_head_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform app.sync_department_supervisor(new.company_id, new.id);
  return null;
end;
$$;

drop trigger if exists trg_departments_supervisor_sync on public.departments;

create trigger trg_departments_supervisor_sync
  after update of head_employee_id on public.departments
  for each row execute function app.after_department_head_change();

-- ----------------------------------------------------------------------------
-- Menambah / mengganti nama divisi (dipakai form karyawan).
-- Nama sama (tanpa membedakan huruf besar/kecil) memakai divisi yang sudah ada.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_save_department(p_name text, p_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company uuid := app.current_company_id();
  v_name    text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row     public.departments%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh mengatur divisi.'
      using errcode = '42501';
  end if;

  if char_length(v_name) < 2 then
    raise exception 'Nama divisi belum diisi.' using errcode = '22023';
  end if;

  if char_length(v_name) > 60 then
    raise exception 'Nama divisi terlalu panjang, maksimal 60 huruf.' using errcode = '22023';
  end if;

  if p_id is not null then
    select * into v_row
    from public.departments d
    where d.id = p_id and d.company_id = v_company;

    if v_row.id is null then
      raise exception 'Divisi tidak ditemukan.' using errcode = '45006';
    end if;

    update public.departments d
       set name = v_name
     where d.id = v_row.id
    returning * into v_row;
  else
    select * into v_row
    from public.departments d
    where d.company_id = v_company and lower(d.name) = lower(v_name)
    limit 1;

    if v_row.id is null then
      insert into public.departments (company_id, name)
      values (v_company, v_name)
      returning * into v_row;
    end if;
  end if;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company, 'department.save', 'departments', v_row.id::text,
    jsonb_build_object('name', v_row.name)
  );

  return jsonb_build_object('status', 'ok', 'id', v_row.id, 'name', v_row.name);
exception
  when unique_violation then
    raise exception 'Nama divisi ini sudah dipakai.' using errcode = '45009';
end;
$$;

comment on function public.rpc_save_department is
  'Membuat atau mengganti nama divisi. Nama yang sudah ada dipakai ulang (tanpa beda huruf besar/kecil).';

revoke execute on function public.rpc_save_department(text, uuid) from public, anon;
grant execute on function public.rpc_save_department(text, uuid) to authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Rapikan data lama satu kali.
-- ----------------------------------------------------------------------------
do $$
declare
  v_row record;
begin
  for v_row in select d.company_id, d.id from public.departments d loop
    perform app.sync_department_supervisor(v_row.company_id, v_row.id);
  end loop;
end $$;
