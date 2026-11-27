-- ============================================================================
-- 0017 - Cabang (lokasi kantor): disiapkan sebelum menambah karyawan
-- ============================================================================
-- Kenapa cabang didahulukan:
--   1. Absensi memakai geofence per cabang. Tanpa titik cabang, rpc_punch
--      menolak absen ("Titik cabang kerja Anda belum diatur").
--   2. Satu perusahaan boleh punya banyak cabang; karyawan ditempatkan di
--      salah satunya. Shift juga bisa dibatasi per cabang (0004).
--
-- Aturan yang dijaga fungsi ini:
--   - Cabang pertama otomatis menjadi kantor pusat.
--   - Hanya satu kantor pusat per perusahaan.
--   - Cabang yang masih punya karyawan aktif tidak boleh dinonaktifkan,
--     supaya tidak ada karyawan yang tiba-tiba kehilangan titik absen.
--   - Saat cabang pertama dibuat, karyawan lama yang belum punya cabang
--     langsung ditempatkan di sana.
-- ----------------------------------------------------------------------------

create or replace function public.rpc_save_branch(p_branch jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company     uuid := app.current_company_id();
  v_company_row public.companies%rowtype;
  v_id_text     text := btrim(coalesce(p_branch ->> 'id', ''));
  v_id          uuid;
  v_name        text := btrim(coalesce(p_branch ->> 'name', ''));
  v_address     text := btrim(coalesce(p_branch ->> 'address', ''));
  v_lat         double precision := nullif(btrim(coalesce(p_branch ->> 'latitude', '')), '')::double precision;
  v_lng         double precision := nullif(btrim(coalesce(p_branch ->> 'longitude', '')), '')::double precision;
  v_radius      integer := coalesce(nullif(btrim(coalesce(p_branch ->> 'geofence_radius_m', '')), '')::integer, 100);
  v_head        boolean := coalesce(nullif(btrim(coalesce(p_branch ->> 'is_head_office', '')), '')::boolean, false);
  v_active      boolean := coalesce(nullif(btrim(coalesce(p_branch ->> 'is_active', '')), '')::boolean, true);
  v_tz          text := coalesce(nullif(btrim(coalesce(p_branch ->> 'timezone', '')), ''), 'Asia/Jakarta');
  v_row         public.branches%rowtype;
  v_old         public.branches%rowtype;
  v_code        text;
  v_employees   integer := 0;
  v_assigned    integer := 0;
  v_try         integer;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh mengatur cabang.'
      using errcode = '42501';
  end if;

  select * into v_company_row from public.companies where id = v_company;
  if v_company_row.status in ('suspended', 'closed') then
    raise exception 'Langganan perusahaan sedang tidak aktif. Hubungi admin platform.'
      using errcode = '45011';
  end if;

  if char_length(v_name) < 2 then
    raise exception 'Nama cabang belum diisi.' using errcode = '22023';
  end if;

  if char_length(v_name) > 80 then
    raise exception 'Nama cabang terlalu panjang (maksimal 80 huruf).' using errcode = '22023';
  end if;

  if (v_lat is null) <> (v_lng is null) then
    raise exception 'Titik lokasi harus berisi lintang dan bujur sekaligus.'
      using errcode = '22023';
  end if;

  if v_lat is not null and (v_lat < -90 or v_lat > 90) then
    raise exception 'Lintang tidak valid.' using errcode = '22023';
  end if;

  if v_lng is not null and (v_lng < -180 or v_lng > 180) then
    raise exception 'Bujur tidak valid.' using errcode = '22023';
  end if;

  if v_radius is null or v_radius < 10 or v_radius > 5000 then
    raise exception 'Radius absen harus antara 10 dan 5000 meter.' using errcode = '22023';
  end if;

  if v_tz not in ('Asia/Jakarta', 'Asia/Makassar', 'Asia/Jayapura') then
    raise exception 'Zona waktu tidak dikenal.' using errcode = '22023';
  end if;

  -- Cabang yang sedang diubah harus milik perusahaan sendiri.
  if v_id_text <> '' then
    if v_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'Cabang tidak dikenal.' using errcode = '22023';
    end if;

    v_id := v_id_text::uuid;

    select * into v_old
    from public.branches b
    where b.id = v_id and b.company_id = v_company
    for update;

    if v_old.id is null then
      raise exception 'Cabang tidak ditemukan di perusahaan ini.' using errcode = '45006';
    end if;

    -- Menonaktifkan cabang yang masih berisi karyawan aktif akan membuat
    -- mereka tidak bisa absen. Tolak, dan minta pindahkan dulu.
    if v_old.is_active and not v_active then
      select count(*) into v_employees
      from public.employees e
      where e.company_id = v_company
        and e.branch_id = v_id
        and e.is_active
        and e.employment_status <> 'resigned';

      if v_employees > 0 then
        raise exception 'Masih ada % karyawan aktif di cabang ini. Pindahkan mereka ke cabang lain dulu.',
          v_employees using errcode = '45009';
      end if;
    end if;
  end if;

  -- Cabang pertama otomatis jadi kantor pusat.
  if v_id is null and not exists (
    select 1 from public.branches b where b.company_id = v_company and b.is_active
  ) then
    v_head := true;
  end if;

  -- Hanya satu kantor pusat.
  if v_head then
    update public.branches
       set is_head_office = false
     where company_id = v_company
       and is_head_office
       and (v_id is null or id <> v_id);
  end if;

  if v_id is null then
    -- Kode internal unik per perusahaan, dibuat dari nama cabang.
    for v_try in 1..50 loop
      v_code := upper(substr(regexp_replace(v_name, '[^A-Za-z0-9]', '', 'g'), 1, 8));
      if v_try > 1 then
        v_code := v_code || v_try::text;
      end if;
      exit when not exists (
        select 1 from public.branches b where b.company_id = v_company and b.code = v_code
      );
    end loop;

    insert into public.branches (
      company_id, name, code, address, timezone, latitude, longitude,
      geofence_radius_m, is_head_office, is_active
    ) values (
      v_company, v_name, v_code, nullif(v_address, ''), v_tz, v_lat, v_lng,
      v_radius, v_head, v_active
    ) returning * into v_row;

    -- Karyawan yang dibuat sebelum cabang ada langsung ditempatkan di cabang
    -- pertama, supaya mereka tidak tertinggal tanpa titik absen.
    update public.employees
       set branch_id = v_row.id
     where company_id = v_company
       and branch_id is null;
    get diagnostics v_assigned = row_count;
  else
    update public.branches
       set name              = v_name,
           address           = nullif(v_address, ''),
           timezone          = v_tz,
           latitude          = v_lat,
           longitude         = v_lng,
           geofence_radius_m = v_radius,
           is_head_office    = v_head,
           is_active         = v_active
     where id = v_id
     returning * into v_row;
  end if;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), app.is_superadmin(), v_company,
    case when v_id is null then 'branch.create' else 'branch.update' end,
    'branches', v_row.id::text,
    jsonb_build_object(
      'name', v_row.name,
      'is_head_office', v_row.is_head_office,
      'is_active', v_row.is_active,
      'has_point', v_row.latitude is not null
    )
  );

  return jsonb_build_object(
    'status', 'ok',
    'branch_id', v_row.id,
    'name', v_row.name,
    'code', v_row.code,
    'is_head_office', v_row.is_head_office,
    'is_active', v_row.is_active,
    'has_point', v_row.latitude is not null,
    'assigned_employees', v_assigned
  );
end;
$$;

comment on function public.rpc_save_branch is
  'Membuat/mengubah cabang (lokasi kantor): titik GPS, radius absen, kantor pusat. Khusus HR dan admin perusahaan.';

-- ----------------------------------------------------------------------------
-- HR: tambah karyawan (sekarang dengan cabang)
-- p_employee: { full_name, email, phone, position, role, branch_id }
-- branch_id boleh kosong: otomatis memakai kantor pusat / cabang aktif pertama.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_create_employee(p_employee jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company     uuid := app.current_company_id();
  v_name        text := btrim(coalesce(p_employee ->> 'full_name', ''));
  v_email       text := lower(btrim(coalesce(p_employee ->> 'email', '')));
  v_phone       text := btrim(coalesce(p_employee ->> 'phone', ''));
  v_position    text := btrim(coalesce(p_employee ->> 'position', ''));
  v_role        app.member_role := coalesce(nullif(p_employee ->> 'role', ''), 'employee')::app.member_role;
  v_branch_text text := btrim(coalesce(p_employee ->> 'branch_id', ''));
  v_branch_id   uuid;
  v_branch_name text;
  v_company_row public.companies%rowtype;
  v_employee_id uuid;
  v_no          text;
  v_try         integer;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh menambah karyawan.'
      using errcode = '42501';
  end if;

  select * into v_company_row from public.companies where id = v_company;
  if v_company_row.status in ('suspended', 'closed') then
    raise exception 'Langganan perusahaan sedang tidak aktif. Hubungi admin platform.'
      using errcode = '45011';
  end if;

  if char_length(v_name) < 2 then
    raise exception 'Nama karyawan belum diisi.' using errcode = '22023';
  end if;

  if v_email <> '' and v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]{2,}$' then
    raise exception 'Email karyawan belum benar.' using errcode = '22023';
  end if;

  if v_phone <> '' and v_phone !~ '^(\+?62|0)8[0-9]{7,13}$' then
    raise exception 'Nomor WhatsApp belum benar. Contoh: 081234567890.' using errcode = '22023';
  end if;

  if v_role not in ('employee', 'supervisor', 'hr_admin') then
    raise exception 'Peran karyawan tidak dikenal.' using errcode = '22023';
  end if;

  -- Hanya admin perusahaan yang boleh membuat HR lain.
  if v_role = 'hr_admin' and not app.is_company_admin() then
    raise exception 'Hanya admin perusahaan yang boleh menambah HR.' using errcode = '42501';
  end if;

  if v_email <> '' and exists (
    select 1 from public.employees e where e.company_id = v_company and lower(e.email) = v_email
  ) then
    raise exception 'Email ini sudah dipakai karyawan lain.' using errcode = '45009';
  end if;

  -- Cabang: yang dipilih harus cabang aktif milik perusahaan sendiri.
  if v_branch_text <> '' then
    if v_branch_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'Cabang tidak dikenal.' using errcode = '22023';
    end if;

    select b.id, b.name into v_branch_id, v_branch_name
    from public.branches b
    where b.id = v_branch_text::uuid
      and b.company_id = v_company
      and b.is_active;

    if v_branch_id is null then
      raise exception 'Cabang tidak ditemukan atau sudah tidak aktif.' using errcode = '45006';
    end if;
  else
    -- Tanpa pilihan: kantor pusat lebih dulu, lalu cabang aktif terlama.
    select b.id, b.name into v_branch_id, v_branch_name
    from public.branches b
    where b.company_id = v_company and b.is_active
    order by b.is_head_office desc, b.created_at asc
    limit 1;
  end if;

  for v_try in 1..20 loop
    v_no := 'KAR-' || lpad(
      ((select count(*) from public.employees e where e.company_id = v_company) + v_try)::text, 4, '0'
    );

    begin
      insert into public.employees (
        company_id, branch_id, employee_no, full_name, email, phone, position, role,
        employment_status, schedule_type, default_shift_id, joined_at, is_active
      ) values (
        v_company, v_branch_id, v_no, v_name, nullif(v_email, ''), nullif(v_phone, ''),
        nullif(v_position, ''), v_role, 'permanent', 'regular',
        (select s.id from public.shifts s where s.company_id = v_company and s.is_default limit 1),
        current_date, true
      ) returning id into v_employee_id;
      exit;
    exception
      when unique_violation then
        v_employee_id := null;
    end;
  end loop;

  if v_employee_id is null then
    raise exception 'Gagal menyimpan karyawan. Coba lagi.' using errcode = '45009';
  end if;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company, 'employee.create', 'employees', v_employee_id::text,
    jsonb_build_object('role', v_role, 'employee_no', v_no, 'branch_id', v_branch_id)
  );

  return jsonb_build_object(
    'status', 'ok',
    'employee_id', v_employee_id,
    'employee_no', v_no,
    'full_name', v_name,
    'role', v_role,
    'branch_id', v_branch_id,
    'branch_name', v_branch_name
  );
end;
$$;

comment on function public.rpc_create_employee is
  'HR menambah data karyawan tanpa akun login, lengkap dengan cabangnya. Karyawan lalu aktivasi dengan kode 6 angka.';

-- ----------------------------------------------------------------------------
-- Batasi eksekusi
-- ----------------------------------------------------------------------------
revoke execute on function public.rpc_save_branch(jsonb) from public, anon;
revoke execute on function public.rpc_create_employee(jsonb) from public, anon;

grant execute on function public.rpc_save_branch(jsonb) to authenticated, service_role;
grant execute on function public.rpc_create_employee(jsonb) to authenticated, service_role;
