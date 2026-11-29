-- ============================================================================
-- 0019 - Template jam kerja: reguler + shift
-- ============================================================================
-- Kenapa dipisah dari 0004/0014:
--   1. Perusahaan baru langsung mendapat 4 template siap pakai: Reguler,
--      Shift Pagi, Shift Siang, Shift Malam. Admin tinggal memilih, bukan
--      mengisi jam dari nol.
--   2. Perusahaan yang sudah punya sistem shift sendiri boleh mengubah atau
--      menonaktifkan template itu lewat rpc_save_shift.
--   3. Saat menambah karyawan, HR memilih jam kerja (default: Reguler).
--      Supervisor/HR bisa mengganti jam kerja seorang karyawan tanpa
--      mengubah data karyawan lain.
--
-- Catatan: template hanya "pola jam". Penugasan per tanggal tetap memakai
-- public.shift_assignments (0004) untuk karyawan dengan schedule_type 'shift'.
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- Template bawaan sebuah perusahaan. Aman dipanggil berulang kali: nama yang
-- sudah ada tidak ditimpa, jadi perubahan perusahaan tidak hilang.
-- ----------------------------------------------------------------------------
create or replace function app.seed_shift_templates(p_company_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_has_default boolean;
begin
  if not exists (select 1 from public.companies where id = p_company_id) then
    raise exception 'Perusahaan tidak ditemukan.' using errcode = '45006';
  end if;

  select exists (
    select 1 from public.shifts s
    where s.company_id = p_company_id and s.is_active and s.is_default
  ) into v_has_default;

  insert into public.shifts (
    company_id, name, code, start_time, end_time,
    break_minutes, late_tolerance_minutes, work_days, is_default, is_active
  ) values (
    p_company_id, 'Reguler', 'REG', '08:00', '17:00',
    60, 10, '{1,2,3,4,5}'::smallint[], not v_has_default, true
  )
  on conflict (company_id, name) do nothing;

  insert into public.shifts (
    company_id, name, code, start_time, end_time,
    break_minutes, late_tolerance_minutes, work_days, is_default, is_active
  ) values
    (p_company_id, 'Shift Pagi',  'PAGI',  '07:00', '15:00',
     30, 10, '{1,2,3,4,5,6}'::smallint[], false, true),
    (p_company_id, 'Shift Siang', 'SIANG', '15:00', '23:00',
     30, 10, '{1,2,3,4,5,6}'::smallint[], false, true),
    (p_company_id, 'Shift Malam', 'MALAM', '23:00', '07:00',
     30, 10, '{1,2,3,4,5,6}'::smallint[], false, true)
  on conflict (company_id, name) do nothing;

  -- Kalau perusahaan sudah punya shift tetapi belum ada yang ditandai default,
  -- jadikan shift terlama sebagai default supaya karyawan baru tetap punya jam.
  if not exists (
    select 1 from public.shifts s
    where s.company_id = p_company_id and s.is_active and s.is_default
  ) then
    update public.shifts
       set is_default = true
     where id = (
       select s.id from public.shifts s
       where s.company_id = p_company_id and s.is_active
       order by s.created_at, s.name
       limit 1
     );
  end if;
end;
$$;

comment on function app.seed_shift_templates is
  'Template jam kerja bawaan: Reguler (Sen-Jum 08-17), Shift Pagi/Siang/Malam. Tidak menimpa template yang sudah diubah.';

-- Perusahaan yang sudah ada ikut mendapat template (bila belum punya).
select app.seed_shift_templates(id) from public.companies;

-- ----------------------------------------------------------------------------
-- HR memanggil ini bila template bawaan terhapus dan ingin menyiapkannya lagi.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_seed_shift_templates()
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company uuid := app.current_company_id();
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh menyiapkan jam kerja.'
      using errcode = '42501';
  end if;

  perform app.seed_shift_templates(v_company);

  return jsonb_build_object(
    'status', 'ok',
    'shifts', (
      select count(*) from public.shifts s where s.company_id = v_company and s.is_active
    )
  );
end;
$$;

comment on function public.rpc_seed_shift_templates is
  'Menyiapkan kembali template jam kerja bawaan tanpa menimpa template yang sudah ada.';

-- ----------------------------------------------------------------------------
-- Setiap perusahaan baru (pendaftaran mandiri, panel superadmin, atau SQL)
-- langsung mendapat template jam kerja. Ditaruh sebagai trigger supaya tidak
-- bergantung pada satu jalur pembuatan perusahaan saja.
-- ----------------------------------------------------------------------------
create or replace function app.seed_shift_templates_on_company()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform app.seed_shift_templates(new.id);
  return new;
end;
$$;

drop trigger if exists trg_companies_seed_shifts on public.companies;

create trigger trg_companies_seed_shifts
  after insert on public.companies
  for each row execute function app.seed_shift_templates_on_company();

-- ----------------------------------------------------------------------------
-- rpc_save_shift -- membuat / mengubah template jam kerja
-- p_shift: { id?, name, code?, start_time, end_time, break_minutes?,
--            late_tolerance_minutes?, work_days? [1..7], branch_id?,
--            is_default?, is_active? }
-- ----------------------------------------------------------------------------
create or replace function public.rpc_save_shift(p_shift jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company     uuid := app.current_company_id();
  v_id_text     text := btrim(coalesce(p_shift ->> 'id', ''));
  v_id          uuid;
  v_name        text := btrim(coalesce(p_shift ->> 'name', ''));
  v_code        text := upper(btrim(coalesce(p_shift ->> 'code', '')));
  v_start_text  text := btrim(coalesce(p_shift ->> 'start_time', ''));
  v_end_text    text := btrim(coalesce(p_shift ->> 'end_time', ''));
  v_start       time;
  v_end         time;
  v_break       integer := coalesce(
                   nullif(btrim(coalesce(p_shift ->> 'break_minutes', '')), '')::integer, 60);
  v_late        integer := coalesce(
                   nullif(btrim(coalesce(p_shift ->> 'late_tolerance_minutes', '')), '')::integer, 10);
  v_days        smallint[];
  v_branch_text text := btrim(coalesce(p_shift ->> 'branch_id', ''));
  v_branch      uuid;
  v_default     boolean := coalesce(
                   nullif(btrim(coalesce(p_shift ->> 'is_default', '')), '')::boolean, false);
  v_active      boolean := coalesce(
                   nullif(btrim(coalesce(p_shift ->> 'is_active', '')), '')::boolean, true);
  v_row         public.shifts%rowtype;
  v_others      integer;
  v_replacement uuid;
  v_moved       integer := 0;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh mengatur jam kerja.'
      using errcode = '42501';
  end if;

  if char_length(v_name) < 2 then
    raise exception 'Nama jam kerja belum diisi.' using errcode = '22023';
  end if;

  if char_length(v_name) > 60 then
    raise exception 'Nama jam kerja terlalu panjang (maksimal 60 huruf).' using errcode = '22023';
  end if;

  if v_start_text !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     or v_end_text !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then
    raise exception 'Jam belum benar. Contoh: 08:00 dan 17:00.' using errcode = '22023';
  end if;

  v_start := v_start_text::time;
  v_end := v_end_text::time;

  if v_start = v_end then
    raise exception 'Jam mulai dan jam selesai tidak boleh sama.' using errcode = '22023';
  end if;

  if v_break < 0 or v_break > 240 then
    raise exception 'Istirahat harus antara 0 dan 240 menit.' using errcode = '22023';
  end if;

  if v_late < 0 or v_late > 120 then
    raise exception 'Toleransi terlambat harus antara 0 dan 120 menit.' using errcode = '22023';
  end if;

  if jsonb_typeof(p_shift -> 'work_days') = 'array'
     and jsonb_array_length(p_shift -> 'work_days') > 0 then
    select array_agg(distinct d.day::smallint order by d.day::smallint) into v_days
    from jsonb_array_elements_text(p_shift -> 'work_days') as d(day);
  else
    v_days := '{1,2,3,4,5}'::smallint[];
  end if;

  if v_days is null or not (v_days <@ '{1,2,3,4,5,6,7}'::smallint[]) then
    raise exception 'Hari kerja tidak dikenal.' using errcode = '22023';
  end if;

  if v_branch_text <> '' then
    if v_branch_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'Cabang tidak dikenal.' using errcode = '22023';
    end if;

    select b.id into v_branch
    from public.branches b
    where b.id = v_branch_text::uuid
      and b.company_id = v_company
      and b.is_active;

    if v_branch is null then
      raise exception 'Cabang tidak ditemukan atau sudah tidak aktif.' using errcode = '45006';
    end if;
  end if;

  if not v_active and v_default then
    raise exception 'Jam kerja yang nonaktif tidak bisa menjadi default.' using errcode = '22023';
  end if;

  if v_id_text <> '' then
    if v_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'Jam kerja tidak dikenal.' using errcode = '22023';
    end if;

    v_id := v_id_text::uuid;

    select * into v_row
    from public.shifts s
    where s.id = v_id and s.company_id = v_company
    for update;

    if v_row.id is null then
      raise exception 'Jam kerja tidak ditemukan di perusahaan ini.' using errcode = '45006';
    end if;

    -- Jangan sampai perusahaan kehilangan semua jam kerja aktif.
    if v_row.is_active and not v_active then
      select count(*) into v_others
      from public.shifts s
      where s.company_id = v_company and s.is_active and s.id <> v_id;

      if v_others = 0 then
        raise exception 'Minimal satu jam kerja harus tetap aktif.' using errcode = '45009';
      end if;
    end if;
  end if;

  -- Hanya satu default aktif per perusahaan.
  if v_default then
    update public.shifts
       set is_default = false
     where company_id = v_company
       and is_default
       and (v_id is null or id <> v_id);
  end if;

  if v_id is null then
    begin
      insert into public.shifts (
        company_id, branch_id, name, code, start_time, end_time,
        break_minutes, late_tolerance_minutes, work_days, is_default, is_active
      ) values (
        v_company, v_branch, v_name, nullif(v_code, ''), v_start, v_end,
        v_break, v_late, v_days, v_default, v_active
      ) returning * into v_row;
    exception
      when unique_violation then
        raise exception 'Nama jam kerja "%" sudah dipakai.', v_name using errcode = '45009';
    end;
  else
    begin
      update public.shifts
         set branch_id              = v_branch,
             name                   = v_name,
             code                   = nullif(v_code, ''),
             start_time             = v_start,
             end_time               = v_end,
             break_minutes          = v_break,
             late_tolerance_minutes = v_late,
             work_days              = v_days,
             is_default             = v_default,
             is_active              = v_active
       where id = v_id
       returning * into v_row;
    exception
      when unique_violation then
        raise exception 'Nama jam kerja "%" sudah dipakai.', v_name using errcode = '45009';
    end;

    -- Karyawan yang memakai jam ini dipindahkan ke jam aktif lain saat
    -- jam kerjanya dinonaktifkan, supaya mereka tidak kehilangan jadwal.
    if not v_active then
      select s.id into v_replacement
      from public.shifts s
      where s.company_id = v_company and s.is_active and s.id <> v_id
      order by s.is_default desc, s.created_at asc
      limit 1;

      update public.employees
         set default_shift_id = v_replacement
       where company_id = v_company
         and default_shift_id = v_id;
      get diagnostics v_moved = row_count;
    end if;
  end if;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company,
    case when v_id is null then 'shift.create' else 'shift.update' end,
    'shifts', v_row.id::text,
    jsonb_build_object(
      'name', v_row.name,
      'start_time', v_row.start_time,
      'end_time', v_row.end_time,
      'is_default', v_row.is_default,
      'is_active', v_row.is_active,
      'moved_employees', v_moved
    )
  );

  return jsonb_build_object(
    'status', 'ok',
    'shift_id', v_row.id,
    'name', v_row.name,
    'start_time', v_row.start_time,
    'end_time', v_row.end_time,
    'crosses_midnight', v_row.crosses_midnight,
    'is_default', v_row.is_default,
    'is_active', v_row.is_active,
    'moved_employees', v_moved
  );
end;
$$;

comment on function public.rpc_save_shift is
  'Membuat/mengubah template jam kerja (reguler atau shift): jam, hari kerja, cabang, default, aktif. Khusus HR dan admin.';

-- ----------------------------------------------------------------------------
-- rpc_set_employee_shift -- menentukan jam kerja seorang karyawan
-- Dipakai HR/admin dan supervisor. Penugasan per tanggal (shift_assignments)
-- tetap terpisah; fungsi ini hanya menetapkan pola jam kerja karyawan.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_set_employee_shift(
  p_employee_id uuid,
  p_shift_id    uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company uuid := app.current_company_id();
  v_role    app.member_role := app.current_role();
  v_emp     public.employees%rowtype;
  v_shift   public.shifts%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or v_role not in ('supervisor', 'hr_admin', 'company_admin') then
    raise exception 'Hanya atasan, HR, atau admin yang boleh mengatur jam kerja karyawan.'
      using errcode = '42501';
  end if;

  select * into v_emp
  from public.employees e
  where e.id = p_employee_id and e.company_id = v_company;

  if v_emp.id is null then
    raise exception 'Karyawan tidak ditemukan di perusahaan ini.' using errcode = '45006';
  end if;

  select * into v_shift
  from public.shifts s
  where s.id = p_shift_id and s.company_id = v_company and s.is_active;

  if v_shift.id is null then
    raise exception 'Jam kerja tidak ditemukan atau sudah nonaktif.' using errcode = '45006';
  end if;

  update public.employees
     set default_shift_id = v_shift.id,
         schedule_type    = case when v_shift.is_default then 'regular' else 'shift' end
   where id = v_emp.id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company, 'employee.shift', 'employees', v_emp.id::text,
    jsonb_build_object(
      'shift_id', v_shift.id,
      'shift_name', v_shift.name,
      'schedule_type', case when v_shift.is_default then 'regular' else 'shift' end
    )
  );

  return jsonb_build_object(
    'status', 'ok',
    'employee_id', v_emp.id,
    'shift_id', v_shift.id,
    'shift_name', v_shift.name,
    'start_time', v_shift.start_time,
    'end_time', v_shift.end_time,
    'schedule_type', case when v_shift.is_default then 'regular' else 'shift' end
  );
end;
$$;

comment on function public.rpc_set_employee_shift is
  'Menetapkan jam kerja (reguler/shift) seorang karyawan. Bisa dipakai HR, admin, dan supervisor.';

-- ----------------------------------------------------------------------------
-- rpc_create_employee -- sama seperti 0017, ditambah pilihan jam kerja
-- p_employee: { full_name, email, phone, position, role, branch_id, shift_id }
-- shift_id boleh kosong: otomatis memakai jam kerja default perusahaan.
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
  v_shift_text  text := btrim(coalesce(p_employee ->> 'shift_id', ''));
  v_shift_id    uuid;
  v_shift_name  text;
  v_shift_default boolean := false;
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

  -- Jam kerja: yang dipilih harus jam aktif milik perusahaan sendiri.
  if v_shift_text <> '' then
    if v_shift_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'Jam kerja tidak dikenal.' using errcode = '22023';
    end if;

    select s.id, s.name, s.is_default into v_shift_id, v_shift_name, v_shift_default
    from public.shifts s
    where s.id = v_shift_text::uuid
      and s.company_id = v_company
      and s.is_active;

    if v_shift_id is null then
      raise exception 'Jam kerja tidak ditemukan atau sudah nonaktif.' using errcode = '45006';
    end if;
  else
    select s.id, s.name, s.is_default into v_shift_id, v_shift_name, v_shift_default
    from public.shifts s
    where s.company_id = v_company and s.is_active
    order by s.is_default desc, s.created_at asc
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
        nullif(v_position, ''), v_role, 'permanent',
        case when coalesce(v_shift_default, false) then 'regular' else 'shift' end,
        v_shift_id, current_date, true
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
    jsonb_build_object(
      'role', v_role, 'employee_no', v_no,
      'branch_id', v_branch_id, 'shift_id', v_shift_id
    )
  );

  return jsonb_build_object(
    'status', 'ok',
    'employee_id', v_employee_id,
    'employee_no', v_no,
    'full_name', v_name,
    'role', v_role,
    'branch_id', v_branch_id,
    'branch_name', v_branch_name,
    'shift_id', v_shift_id,
    'shift_name', v_shift_name
  );
end;
$$;

comment on function public.rpc_create_employee is
  'HR menambah data karyawan tanpa akun login, lengkap dengan cabang dan jam kerjanya. Karyawan lalu aktivasi dengan kode 6 angka.';

-- ----------------------------------------------------------------------------
-- Batasi eksekusi
-- ----------------------------------------------------------------------------
revoke execute on function public.rpc_save_shift(jsonb) from public, anon;
revoke execute on function public.rpc_set_employee_shift(uuid, uuid) from public, anon;
revoke execute on function public.rpc_seed_shift_templates() from public, anon;
revoke execute on function public.rpc_create_employee(jsonb) from public, anon;

grant execute on function public.rpc_save_shift(jsonb) to authenticated, service_role;
grant execute on function public.rpc_set_employee_shift(uuid, uuid) to authenticated, service_role;
grant execute on function public.rpc_seed_shift_templates() to authenticated, service_role;
grant execute on function public.rpc_create_employee(jsonb) to authenticated, service_role;
