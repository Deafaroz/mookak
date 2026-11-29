-- ============================================================================
-- 0022 - Penanda "ikut absen" (sekaligus seat berbayar)
-- ============================================================================
-- Admin perusahaan (company_admin) adalah akun pengelola: tidak ikut absensi
-- harian dan tidak dihitung sebagai pengguna berbayar. HR, supervisor, dan
-- karyawan biasa tetap ikut absen dan tetap dihitung.
--
-- Penanda disimpan per baris, bukan ditebak dari peran, supaya pemilik usaha
-- kecil yang juga ikut bekerja shift bisa dinyalakan tanpa mengubah perannya.
-- ============================================================================

alter table public.employees
  add column if not exists is_attendee boolean not null default true;

comment on column public.employees.is_attendee is
  'Ikut absensi harian dan dihitung sebagai seat berbayar. Default ya, kecuali admin perusahaan.';

-- Baris lama: admin perusahaan dikeluarkan dari absensi dan tagihan.
update public.employees
   set is_attendee = false
 where role = 'company_admin'
   and is_attendee;

-- ----------------------------------------------------------------------------
-- Admin baru otomatis tidak ikut absen. Kalau peran dinaikkan menjadi admin,
-- penandanya ikut dimatikan. Penanda bisa dinyalakan lagi lewat halaman
-- karyawan tanpa mengubah peran.
-- ----------------------------------------------------------------------------
create or replace function app.default_attendee_flag()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    if new.role = 'company_admin' then
      new.is_attendee := false;
    end if;
  elsif new.role = 'company_admin' and old.role <> 'company_admin' then
    new.is_attendee := false;
  end if;

  return new;
end;
$$;

comment on function app.default_attendee_flag is
  'Admin perusahaan otomatis tidak ikut absensi; bisa dinyalakan lewat halaman karyawan.';

drop trigger if exists trg_employees_attendee_default on public.employees;

create trigger trg_employees_attendee_default
  before insert or update of role, is_attendee on public.employees
  for each row execute function app.default_attendee_flag();

-- ----------------------------------------------------------------------------
-- Penjagaan integritas karyawan (versi 0022): sama seperti 0002, ditambah
-- status ikut absen hanya boleh diubah admin perusahaan — karena penanda ini
-- menentukan tagihan.
-- ----------------------------------------------------------------------------
create or replace function app.guard_employee_write()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_privileged boolean;
begin
  if auth.uid() is null then
    return coalesce(new, old);
  end if;

  v_privileged := app.is_company_admin() or app.is_superadmin();

  if tg_op = 'INSERT' then
    if new.role in ('hr_admin', 'company_admin') and not v_privileged then
      raise exception 'Hanya admin perusahaan yang boleh membuat akun berperan %.', new.role
        using errcode = '42501';
    end if;
    return new;
  end if;

  if new.company_id <> old.company_id then
    raise exception 'Karyawan tidak boleh dipindahkan ke perusahaan lain.' using errcode = '42501';
  end if;

  if new.role <> old.role and not v_privileged then
    raise exception 'Hanya admin perusahaan yang boleh mengubah peran karyawan.' using errcode = '42501';
  end if;

  if new.user_id is distinct from old.user_id and not v_privileged then
    raise exception 'Hanya admin perusahaan yang boleh mengubah tautan akun login.' using errcode = '42501';
  end if;

  if new.is_attendee is distinct from old.is_attendee and not v_privileged then
    raise exception 'Hanya admin perusahaan yang boleh mengubah status ikut absen.' using errcode = '42501';
  end if;

  return new;
end;
$$;

comment on function app.guard_employee_write is
  'Mencegah eskalasi peran, perpindahan antar tenant, dan perubahan status ikut absen lewat API.';

-- ----------------------------------------------------------------------------
-- Absensi ditolak untuk karyawan yang tidak ikut absen (mis. admin perusahaan).
-- Penjagaan ditaruh di tabel, jadi berlaku untuk rpc_punch maupun koreksi manual.
-- ----------------------------------------------------------------------------
create or replace function app.block_non_attendee_punch()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_attendee boolean;
  v_name     text;
begin
  select e.is_attendee, e.full_name into v_attendee, v_name
  from public.employees e
  where e.id = new.employee_id;

  if v_attendee is not null and not v_attendee then
    raise exception 'Akun % tidak ikut absensi. Admin perusahaan dapat menyalakan "ikut absen" di halaman karyawan bila memang perlu.', v_name
      using errcode = '45012';
  end if;

  return new;
end;
$$;

comment on function app.block_non_attendee_punch is
  'Menolak pencatatan absensi untuk karyawan yang ditandai tidak ikut absen (mis. admin perusahaan).';

drop trigger if exists trg_attendance_days_attendee on public.attendance_days;

create trigger trg_attendance_days_attendee
  before insert on public.attendance_days
  for each row execute function app.block_non_attendee_punch();

-- ----------------------------------------------------------------------------
-- Admin perusahaan menyalakan / mematikan status ikut absen seorang karyawan.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_set_employee_attendee(
  p_employee_id uuid,
  p_is_attendee boolean
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company uuid := app.current_company_id();
  v_emp     public.employees%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or not app.is_company_admin() then
    raise exception 'Hanya admin perusahaan yang boleh mengubah status ikut absen.'
      using errcode = '42501';
  end if;

  select * into v_emp
  from public.employees e
  where e.id = p_employee_id and e.company_id = v_company;

  if v_emp.id is null then
    raise exception 'Karyawan tidak ditemukan.' using errcode = '45006';
  end if;

  update public.employees
     set is_attendee = coalesce(p_is_attendee, false)
   where id = v_emp.id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company, 'employee.attendee', 'employees', v_emp.id::text,
    jsonb_build_object('is_attendee', coalesce(p_is_attendee, false), 'role', v_emp.role)
  );

  return jsonb_build_object(
    'status', 'ok',
    'employee_id', v_emp.id,
    'is_attendee', coalesce(p_is_attendee, false)
  );
end;
$$;

comment on function public.rpc_set_employee_attendee is
  'Menyalakan/mematikan status ikut absen (dan seat berbayar) seorang karyawan. Khusus admin perusahaan.';

grant execute on function public.rpc_set_employee_attendee(uuid, boolean) to authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Tagihan hanya menghitung karyawan yang ikut absen. Salinan rpc_generate_invoice
-- dari 0013 dengan satu perubahan pada hitungan seat.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_generate_invoice(
  p_company_id uuid,
  p_period_start date,
  p_period_end date
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_sub        public.subscriptions;
  v_plan       public.plans;
  v_settings   public.platform_settings;
  v_seats      integer;
  v_billable   integer;
  v_discount   numeric(5, 2);
  v_subtotal   numeric(14, 2);
  v_disc_amt   numeric(14, 2);
  v_tax_amt    numeric(14, 2);
  v_total      numeric(14, 2);
  v_number     text;
  v_id         uuid;
begin
  if not app.is_superadmin() then
    raise exception 'Hanya superadmin platform yang boleh menerbitkan invoice.' using errcode = '42501';
  end if;

  if p_period_end < p_period_start then
    raise exception 'Periode invoice tidak valid.' using errcode = '22023';
  end if;

  select * into v_sub
  from public.subscriptions s
  where s.company_id = p_company_id and s.status in ('trial', 'active', 'past_due')
  order by s.created_at desc
  limit 1;

  if v_sub.id is null then
    raise exception 'Langganan aktif untuk perusahaan ini tidak ditemukan.' using errcode = '45011';
  end if;

  select * into v_plan from public.plans where id = v_sub.plan_id;
  select * into v_settings from public.platform_settings limit 1;

  -- snapshot jumlah karyawan yang ikut absen (admin perusahaan tidak dihitung)
  select count(*) into v_seats
  from public.employees e
  where e.company_id = p_company_id
    and e.is_active
    and e.is_attendee
    and e.employment_status <> 'resigned';

  -- minimum seat dan seat gratis
  v_billable := greatest(greatest(v_seats, coalesce(v_plan.min_seats, 0)) - coalesce(v_plan.free_seats, 0), 0);

  -- Diskon TIDAK ditumpuk: yang dipakai adalah yang terbesar antara diskon
  -- hasil negosiasi dan diskon komitmen periode. Jadi tenant dengan
  -- negosiasi 10% + tahunan 5% tetap mendapat 10%, bukan 15%.
  v_discount := greatest(
    coalesce(v_sub.discount_percent, 0),
    case v_sub.billing_cycle
      when 'annual' then 5
      when 'semiannual' then 3
      else 0
    end
  );

  v_subtotal := round(v_billable * v_sub.price_per_employee, 2);
  v_disc_amt := round(v_subtotal * v_discount / 100.0, 2);
  v_tax_amt  := round((v_subtotal - v_disc_amt) * coalesce(v_settings.tax_percent, 11) / 100.0, 2);
  v_total    := v_subtotal - v_disc_amt + v_tax_amt;

  v_number := coalesce(v_settings.invoice_prefix, 'INV')
              || '/' || to_char(p_period_end, 'YYYY')
              || '/' || lpad(nextval('public.invoice_number_seq')::text, 4, '0');

  insert into public.invoices (
    invoice_number, company_id, subscription_id,
    period_start, period_end, seats, billable_seats,
    unit_price, subtotal, discount_percent, discount_amount,
    tax_percent, tax_amount, total, currency, status, due_at, created_by
  ) values (
    v_number, p_company_id, v_sub.id,
    p_period_start, p_period_end, v_seats, v_billable,
    v_sub.price_per_employee, v_subtotal, v_discount, v_disc_amt,
    coalesce(v_settings.tax_percent, 11), v_tax_amt, v_total,
    coalesce(v_settings.default_currency, 'IDR'), 'draft',
    (current_date + coalesce(v_settings.invoice_due_days, 14)), auth.uid()
  ) returning id into v_id;

  insert into public.invoice_items (invoice_id, description, quantity, unit_price, amount, sort_order)
  values (v_id,
          format('Langganan %s - %s karyawan x %s', coalesce(v_plan.name, 'Paket'), v_billable,
                 to_char(v_sub.price_per_employee, 'FM999,999,999')),
          v_billable, v_sub.price_per_employee, v_subtotal, 1);

  if v_disc_amt > 0 then
    insert into public.invoice_items (invoice_id, description, quantity, unit_price, amount, sort_order)
    values (v_id, format('Diskon periode %s%%', v_discount), 1, -v_disc_amt, -v_disc_amt, 2);
  end if;

  update public.subscriptions
     set seats = v_seats,
         current_period_start = p_period_start,
         current_period_end = p_period_end
   where id = v_sub.id;

  return jsonb_build_object(
    'status', 'ok',
    'invoice_id', v_id,
    'invoice_number', v_number,
    'seats', v_seats,
    'billable_seats', v_billable,
    'subtotal', v_subtotal,
    'discount_amount', v_disc_amt,
    'tax_amount', v_tax_amt,
    'total', v_total
  );
end;
$$;

comment on function public.rpc_generate_invoice is
  'Menerbitkan invoice periode. Seat dihitung dari karyawan yang ikut absen; admin perusahaan tidak dihitung.';
