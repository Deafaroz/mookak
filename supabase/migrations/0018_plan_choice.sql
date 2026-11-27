-- ============================================================================
-- 0018 - Pilihan paket & siklus penagihan saat pendaftaran perusahaan
-- ============================================================================
-- Wizard pendaftaran kini mengirim paket (standard/pro/enterprise) dan siklus
-- penagihan (monthly/semiannual/annual). Keduanya disimpan di baris
-- subscriptions, sehingga invoice yang diterbitkan kemudian memakai harga,
-- minimum seat, dan diskon yang benar.
--
-- Diskon siklus disalin juga ke subscriptions.discount_percent supaya sama
-- dengan perhitungan rpc_generate_invoice (yang memakai nilai terbesar antara
-- diskon negosiasi dan diskon siklus).
-- ----------------------------------------------------------------------------

-- Tanda tangan berubah (tambah p_plan_code & p_billing_cycle), jadi fungsi
-- lama harus dihapus dulu; kalau tidak, panggilan 3 argumen akan memakai
-- versi lama yang selalu Standard/bulanan.
drop function if exists public.rpc_register_company(jsonb, jsonb, uuid);

create or replace function public.rpc_register_company(
  p_company        jsonb,
  p_admin          jsonb,
  p_user_id        uuid,
  p_plan_code      text default 'standard',
  p_billing_cycle  text default 'monthly'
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
  v_plan_code  text := lower(btrim(coalesce(nullif(p_plan_code, ''), 'standard')));
  v_cycle      text := lower(btrim(coalesce(nullif(p_billing_cycle, ''), 'monthly')));
  v_discount   numeric(5, 2);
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

  if v_cycle not in ('monthly', 'semiannual', 'annual') then
    raise exception 'Siklus penagihan tidak dikenal.' using errcode = '22023';
  end if;

  select * into v_plan
  from public.plans p
  where p.code = v_plan_code and p.is_active
  limit 1;

  if v_plan.id is null then
    raise exception 'Paket langganan % tidak tersedia. Hubungi admin platform.', v_plan_code
      using errcode = '22023';
  end if;

  v_discount := case v_cycle
                  when 'annual' then 5
                  when 'semiannual' then 3
                  else 0
                end;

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
    seats, discount_percent, trial_ends_at, current_period_start, current_period_end, notes
  ) values (
    v_company_id, v_plan.id, 'trial', v_cycle, v_plan.price_per_employee,
    v_headcount, v_discount, now() + interval '14 days', current_date, current_date + 14,
    format('Percobaan 14 hari dari pendaftaran mandiri (%s, %s).', v_plan.code, v_cycle)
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
      'plan', v_plan.code,
      'billing_cycle', v_cycle,
      'discount_percent', v_discount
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
    'plan_name', v_plan.name,
    'billing_cycle', v_cycle,
    'discount_percent', v_discount,
    'price_per_employee', v_plan.price_per_employee,
    'min_seats', v_plan.min_seats,
    'free_seats', v_plan.free_seats,
    'trial_ends_at', now() + interval '14 days'
  );
end;
$$;

comment on function public.rpc_register_company(jsonb, jsonb, uuid, text, text) is
  'Mendaftarkan perusahaan baru + karyawan admin pertama + langganan percobaan dengan paket dan siklus penagihan pilihan pendaftar. Khusus service_role.';

-- ----------------------------------------------------------------------------
-- Batasi eksekusi
-- ----------------------------------------------------------------------------
revoke execute on function public.rpc_register_company(jsonb, jsonb, uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.rpc_register_company(jsonb, jsonb, uuid, text, text)
  to service_role;
