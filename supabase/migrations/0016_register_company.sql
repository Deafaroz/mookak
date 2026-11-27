-- ============================================================================
-- 0016 - Pendaftaran perusahaan (tenant baru) + tambah karyawan oleh HR
-- ============================================================================
-- Alur pendaftaran:
--   1. Wizard daftar-perusahaan.html mengirim data ke Edge Function
--      register-company.
--   2. Edge Function membuat akun Supabase Auth untuk admin (email sudah
--      dikonfirmasi, karena pendaftar memegang emailnya).
--   3. Edge Function memanggil rpc_register_company (fungsi ini) untuk membuat
--      perusahaan, karyawan admin pertama, langganan percobaan, dan data awal
--      (shift, kebijakan kehadiran, cuti, aturan lembur).
--   4. Bila langkah 3 gagal, Edge Function menghapus akun Auth supaya tidak ada
--      akun yatim.
--
-- Kedua fungsi di bawah adalah SECURITY DEFINER dan hanya boleh dipanggil
-- server (service_role), bukan dari browser.
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- Slug perusahaan untuk alamat/identitas internal.
-- ----------------------------------------------------------------------------
create or replace function app.slugify(p_text text)
returns text
language sql
immutable
as $$
  select coalesce(
    nullif(
      trim(both '-' from regexp_replace(lower(coalesce(p_text, '')), '[^a-z0-9]+', '-', 'g')),
      ''
    ),
    'perusahaan'
  );
$$;

comment on function app.slugify is
  'Mengubah nama menjadi slug huruf kecil tanpa spasi. Bukan pengenal unik; penambahan akhiran diurus pemanggil.';

-- ----------------------------------------------------------------------------
-- SERVER: daftarkan perusahaan baru beserta admin pertamanya
-- p_company: { name, industry, headcount, city }
-- p_admin:   { name, email, phone }
-- ----------------------------------------------------------------------------
create or replace function public.rpc_register_company(
  p_company jsonb,
  p_admin   jsonb,
  p_user_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_name       text := btrim(coalesce(p_company ->> 'name', ''));
  v_industry   text := btrim(coalesce(p_company ->> 'industry', ''));
  v_city       text := btrim(coalesce(p_company ->> 'city', ''));
  v_headcount  integer := coalesce(nullif(p_company ->> 'headcount', '')::integer, 0);
  v_admin_name text := btrim(coalesce(p_admin ->> 'name', ''));
  v_admin_mail text := lower(btrim(coalesce(p_admin ->> 'email', '')));
  v_admin_phone text := btrim(coalesce(p_admin ->> 'phone', ''));
  v_email_auth text;
  v_plan       public.plans%rowtype;
  v_company_id uuid;
  v_employee_id uuid;
  v_slug       text;
  v_try        integer;
begin
  if auth.uid() is not null then
    raise exception 'Pendaftaran perusahaan hanya boleh dilakukan server.' using errcode = '42501';
  end if;

  if v_name is null or char_length(v_name) < 2 then
    raise exception 'Nama perusahaan belum diisi.' using errcode = '22023';
  end if;

  if char_length(v_name) > 120 then
    raise exception 'Nama perusahaan terlalu panjang (maksimal 120 huruf).' using errcode = '22023';
  end if;

  if v_headcount < 1 or v_headcount > 5000 then
    raise exception 'Jumlah karyawan harus antara 1 dan 5000.' using errcode = '22023';
  end if;

  if v_admin_name is null or char_length(v_admin_name) < 2 then
    raise exception 'Nama admin belum diisi.' using errcode = '22023';
  end if;

  if v_admin_mail !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]{2,}$' then
    raise exception 'Email admin belum benar.' using errcode = '22023';
  end if;

  if v_admin_phone <> '' and v_admin_phone !~ '^(\+?62|0)8[0-9]{7,13}$' then
    raise exception 'Nomor WhatsApp belum benar. Contoh: 081234567890.' using errcode = '22023';
  end if;

  -- Akun Auth harus sudah dibuat Edge Function dan emailnya harus cocok.
  select lower(u.email) into v_email_auth from auth.users u where u.id = p_user_id;

  if v_email_auth is null then
    raise exception 'Akun login untuk pendaftaran ini tidak ditemukan.' using errcode = '45006';
  end if;

  if v_email_auth <> v_admin_mail then
    raise exception 'Email akun tidak cocok dengan email pendaftaran.' using errcode = '22023';
  end if;

  if exists (select 1 from public.employees e where e.user_id = p_user_id) then
    raise exception 'Akun ini sudah terhubung ke data karyawan. Masuk lewat halaman Masuk.'
      using errcode = '45009';
  end if;

  select * into v_plan from public.plans p where p.code = 'standard' and p.is_active limit 1;
  if v_plan.id is null then
    raise exception 'Paket langganan Standard belum tersedia. Hubungi admin platform.'
      using errcode = '45011';
  end if;

  -- Slug unik: nama yang sama boleh, alamat internalnya dibedakan akhiran angka.
  for v_try in 1..50 loop
    v_slug := app.slugify(v_name);
    if v_try > 1 then
      v_slug := v_slug || '-' || v_try::text;
    end if;
    exit when not exists (select 1 from public.companies c where c.slug = v_slug);
  end loop;

  insert into public.companies (name, slug, billing_email, address, status)
  values (v_name, v_slug, v_admin_mail, nullif(v_city, ''), 'trial')
  returning id into v_company_id;

  insert into public.employees (
    company_id, user_id, full_name, email, phone, position, role,
    employment_status, schedule_type, joined_at, is_active
  ) values (
    v_company_id, p_user_id, v_admin_name, v_admin_mail, nullif(v_admin_phone, ''),
    'Admin', 'company_admin', 'permanent', 'regular', current_date, true
  ) returning id into v_employee_id;

  insert into public.subscriptions (
    company_id, plan_id, status, billing_cycle, price_per_employee,
    seats, trial_ends_at, current_period_start, current_period_end, notes
  ) values (
    v_company_id, v_plan.id, 'trial', 'monthly', v_plan.price_per_employee,
    v_headcount, now() + interval '14 days', current_date, current_date + 14,
    'Percobaan 14 hari dari pendaftaran mandiri.'
  );

  -- Shift, kebijakan kehadiran, jenis cuti, dan aturan lembur.
  perform app.seed_company_defaults(v_company_id);

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    p_user_id, false, v_company_id, 'company.register', 'companies', v_company_id::text,
    jsonb_build_object(
      'industry', nullif(v_industry, ''),
      'headcount', v_headcount,
      'city', nullif(v_city, ''),
      'plan', v_plan.code
    )
  );

  return jsonb_build_object(
    'status', 'ok',
    'company_id', v_company_id,
    'company_name', v_name,
    'slug', v_slug,
    'employee_id', v_employee_id,
    'full_name', v_admin_name,
    'role', 'company_admin',
    'plan', v_plan.code,
    'trial_ends_at', now() + interval '14 days'
  );
end;
$$;

comment on function public.rpc_register_company is
  'Mendaftarkan perusahaan baru + karyawan admin pertama + langganan percobaan. Khusus service_role.';

-- ----------------------------------------------------------------------------
-- HR: tambah karyawan (belum punya akun; aktivasi lewat kode 6 angka)
-- p_employee: { full_name, email, phone, position, role }
-- ----------------------------------------------------------------------------
create or replace function public.rpc_create_employee(p_employee jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company    uuid := app.current_company_id();
  v_name       text := btrim(coalesce(p_employee ->> 'full_name', ''));
  v_email      text := lower(btrim(coalesce(p_employee ->> 'email', '')));
  v_phone      text := btrim(coalesce(p_employee ->> 'phone', ''));
  v_position   text := btrim(coalesce(p_employee ->> 'position', ''));
  v_role       app.member_role := coalesce(nullif(p_employee ->> 'role', ''), 'employee')::app.member_role;
  v_company_row public.companies%rowtype;
  v_employee_id uuid;
  v_no         text;
  v_try        integer;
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

  for v_try in 1..20 loop
    v_no := 'KAR-' || lpad(
      ((select count(*) from public.employees e where e.company_id = v_company) + v_try)::text, 4, '0'
    );

    begin
      insert into public.employees (
        company_id, employee_no, full_name, email, phone, position, role,
        employment_status, schedule_type, default_shift_id, joined_at, is_active
      ) values (
        v_company, v_no, v_name, nullif(v_email, ''), nullif(v_phone, ''),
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
    jsonb_build_object('role', v_role, 'employee_no', v_no)
  );

  return jsonb_build_object(
    'status', 'ok',
    'employee_id', v_employee_id,
    'employee_no', v_no,
    'full_name', v_name,
    'role', v_role
  );
end;
$$;

comment on function public.rpc_create_employee is
  'HR menambah data karyawan tanpa akun login. Karyawan lalu aktivasi sendiri dengan kode 6 angka.';

-- ----------------------------------------------------------------------------
-- Batasi eksekusi
-- ----------------------------------------------------------------------------
revoke execute on function public.rpc_register_company(jsonb, jsonb, uuid) from public, anon, authenticated;
revoke execute on function public.rpc_create_employee(jsonb) from public, anon;

grant execute on function public.rpc_register_company(jsonb, jsonb, uuid) to service_role;
grant execute on function public.rpc_create_employee(jsonb) to authenticated, service_role;
