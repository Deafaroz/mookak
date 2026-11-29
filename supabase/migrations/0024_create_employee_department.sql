-- ============================================================================
-- 0024 - Tambah karyawan dengan divisi
-- ============================================================================
-- Salinan rpc_create_employee dari 0019, ditambah satu pilihan: divisi.
-- Divisi boleh berupa nama baru; RPC ini yang membuatnya bila belum ada.
-- Atasan tidak dikirim dari layar: trigger 0023 mengisinya otomatis dari
-- supervisor divisi tersebut.
-- ============================================================================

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
  v_dept_text   text := btrim(regexp_replace(
                     coalesce(p_employee ->> 'department_name', p_employee ->> 'department', ''),
                     '\s+', ' ', 'g'));
  v_dept_id     uuid;
  v_dept_name   text;
  v_company_row public.companies%rowtype;
  v_employee_id uuid;
  v_no          text;
  v_try         integer;
  v_supervisor  text;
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

  -- Divisi: pakai yang sudah ada (tanpa beda huruf besar/kecil), atau buat baru.
  if v_dept_text <> '' then
    if char_length(v_dept_text) < 2 then
      raise exception 'Nama divisi terlalu pendek.' using errcode = '22023';
    end if;

    if char_length(v_dept_text) > 60 then
      raise exception 'Nama divisi terlalu panjang, maksimal 60 huruf.' using errcode = '22023';
    end if;

    select d.id, d.name into v_dept_id, v_dept_name
    from public.departments d
    where d.company_id = v_company
      and d.is_active
      and lower(d.name) = lower(v_dept_text)
    limit 1;

    if v_dept_id is null then
      begin
        insert into public.departments (company_id, name)
        values (v_company, v_dept_text)
        returning id, name into v_dept_id, v_dept_name;
      exception
        when unique_violation then
          select d.id, d.name into v_dept_id, v_dept_name
          from public.departments d
          where d.company_id = v_company and d.name = v_dept_text
          limit 1;
      end;
    end if;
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
        company_id, branch_id, department_id, employee_no, full_name, email, phone, position, role,
        employment_status, schedule_type, default_shift_id, joined_at, is_active
      ) values (
        v_company, v_branch_id, v_dept_id, v_no, v_name, nullif(v_email, ''), nullif(v_phone, ''),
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

  select s.full_name into v_supervisor
  from public.employees e
  left join public.employees s on s.id = e.supervisor_id
  where e.id = v_employee_id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company, 'employee.create', 'employees', v_employee_id::text,
    jsonb_build_object(
      'role', v_role, 'employee_no', v_no,
      'branch_id', v_branch_id, 'shift_id', v_shift_id,
      'department_id', v_dept_id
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
    'shift_name', v_shift_name,
    'department_id', v_dept_id,
    'department_name', v_dept_name,
    'supervisor_name', v_supervisor
  );
end;
$$;

comment on function public.rpc_create_employee is
  'HR menambah karyawan tanpa akun login, lengkap dengan divisi, cabang, dan jam kerjanya. Atasan diisi otomatis dari supervisor divisi.';

revoke execute on function public.rpc_create_employee(jsonb) from public, anon;
grant execute on function public.rpc_create_employee(jsonb) to authenticated, service_role;
