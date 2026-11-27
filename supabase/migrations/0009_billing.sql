-- ============================================================================
-- 0009 - Penagihan (billing) ke tenant
-- ============================================================================
-- Model mengikuti pasar aplikasi HR/absensi Indonesia: harga per karyawan per
-- bulan (PEPM), dengan minimum seat, sejumlah seat gratis, dan diskon untuk
-- komitmen 6/12 bulan. Invoice diterbitkan di muka untuk satu periode.
--
-- Kolom invoice bersifat SNAPSHOT: jumlah karyawan, harga satuan, dan pajak
-- dibekukan saat invoice dibuat, sehingga invoice lama tidak berubah ketika
-- jumlah karyawan atau harga berubah.
-- ----------------------------------------------------------------------------

create table public.platform_settings (
  id              boolean primary key default true check (id),
  company_name    text,
  company_address text,
  tax_id          text,
  bank_account    text,
  tax_percent     numeric(5, 2) not null default 11,
  invoice_due_days integer not null default 14,
  invoice_prefix  text not null default 'INV',
  default_currency text not null default 'IDR',
  updated_at      timestamptz not null default now()
);

comment on table public.platform_settings is 'Pengaturan milik owner platform (identitas penerbit invoice), hanya satu baris.';

-- ----------------------------------------------------------------------------

create table public.plans (
  id                 uuid primary key default gen_random_uuid(),
  code               text not null unique,
  name               text not null,
  price_per_employee numeric(14, 2) not null check (price_per_employee >= 0),
  currency           text not null default 'IDR',
  min_seats          integer not null default 6,
  free_seats         integer not null default 5,
  features           jsonb not null default '{}'::jsonb,
  is_active          boolean not null default true,
  sort_order         integer not null default 0,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  check (free_seats >= 0 and min_seats >= 0)
);

comment on column public.plans.free_seats is
  'Jumlah karyawan pertama yang tidak ditagih, mengikuti pola pasar (mis. gratis 5 karyawan pertama).';
comment on column public.plans.min_seats is
  'Minimum karyawan yang dihitung dalam tagihan, supaya tenant sangat kecil tetap menutup biaya layanan.';

create trigger trg_plans_updated
  before update on public.plans
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.subscriptions (
  id                   uuid primary key default gen_random_uuid(),
  company_id           uuid not null references public.companies(id) on delete cascade,
  plan_id              uuid not null references public.plans(id) on delete restrict,
  status               text not null default 'trial'
                       check (status in ('trial', 'active', 'past_due', 'suspended', 'cancelled')),
  billing_cycle        text not null default 'monthly'
                       check (billing_cycle in ('monthly', 'semiannual', 'annual')),
  price_per_employee   numeric(14, 2) not null,
  seats                integer not null default 0,
  discount_percent     numeric(5, 2) not null default 0,
  trial_ends_at        timestamptz,
  current_period_start date,
  current_period_end   date,
  cancelled_at         timestamptz,
  notes                text,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  check (discount_percent between 0 and 100)
);

comment on column public.subscriptions.price_per_employee is
  'Harga per karyawan khusus tenant ini. Disalin ke invoice saat diterbitkan, jadi perubahan harga tidak mengubah invoice lama.';

create unique index uq_subscriptions_one_active
  on public.subscriptions (company_id)
  where status in ('trial', 'active', 'past_due');

create trigger trg_subscriptions_updated
  before update on public.subscriptions
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create sequence public.invoice_number_seq;

create table public.invoices (
  id              uuid primary key default gen_random_uuid(),
  invoice_number  text not null unique,
  company_id      uuid not null references public.companies(id) on delete cascade,
  subscription_id uuid references public.subscriptions(id) on delete set null,
  period_start    date not null,
  period_end      date not null,
  seats           integer not null default 0,
  billable_seats  integer not null default 0,
  unit_price      numeric(14, 2) not null default 0,
  subtotal        numeric(14, 2) not null default 0,
  discount_percent numeric(5, 2) not null default 0,
  discount_amount numeric(14, 2) not null default 0,
  tax_percent     numeric(5, 2) not null default 0,
  tax_amount      numeric(14, 2) not null default 0,
  total           numeric(14, 2) not null default 0,
  currency        text not null default 'IDR',
  status          app.invoice_status not null default 'draft',
  issued_at       timestamptz,
  due_at          date,
  sent_at         timestamptz,
  paid_at         timestamptz,
  notes           text,
  created_by      uuid references auth.users(id),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (company_id, period_start, period_end),
  check (period_end >= period_start)
);

comment on column public.invoices.seats is
  'Jumlah karyawan aktif pada saat invoice dibuat (snapshot).';
comment on column public.invoices.billable_seats is
  'Seat yang benar-benar ditagih setelah memperhitungkan minimum seat dan seat gratis.';

create index idx_invoices_company on public.invoices (company_id, period_start desc);
create index idx_invoices_status on public.invoices (status);

-- Dua invoice untuk periode yang tumpang tindih akan menagih karyawan yang sama
-- dua kali. Invoice berstatus void dikecualikan supaya periode bisa diterbitkan
-- ulang setelah pembatalan.
create or replace function app.guard_invoice_overlap()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_number text;
  v_start  date;
  v_end    date;
begin
  if new.status = 'void' then
    return new;
  end if;

  perform pg_advisory_xact_lock(hashtext(new.company_id::text));

  select i.invoice_number, i.period_start, i.period_end into v_number, v_start, v_end
  from public.invoices i
  where i.company_id = new.company_id
    and i.id is distinct from new.id
    and i.status <> 'void'
    and daterange(i.period_start, i.period_end, '[]')
        && daterange(new.period_start, new.period_end, '[]')
  limit 1;

  if found then
    raise exception 'Periode % s.d. % tumpang tindih dengan invoice % (% s.d. %).',
      new.period_start, new.period_end, v_number, v_start, v_end using errcode = '45009';
  end if;

  return new;
end;
$$;

comment on function app.guard_invoice_overlap is
  'Menolak invoice yang periodenya bertumpang tindih dengan invoice lain yang masih berlaku.';

create trigger trg_invoices_overlap
  before insert or update of period_start, period_end, status on public.invoices
  for each row execute function app.guard_invoice_overlap();

create trigger trg_invoices_updated
  before update on public.invoices
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.invoice_items (
  id          uuid primary key default gen_random_uuid(),
  invoice_id  uuid not null references public.invoices(id) on delete cascade,
  description text not null,
  quantity    numeric(12, 2) not null default 1,
  unit_price  numeric(14, 2) not null default 0,
  amount      numeric(14, 2) not null default 0,
  sort_order  integer not null default 0
);

create index idx_invoice_items_invoice on public.invoice_items (invoice_id);

-- ----------------------------------------------------------------------------

create table public.payments (
  id            uuid primary key default gen_random_uuid(),
  invoice_id    uuid not null references public.invoices(id) on delete cascade,
  company_id    uuid not null references public.companies(id) on delete cascade,
  amount        numeric(14, 2) not null check (amount > 0),
  method        text not null default 'bank_transfer'
                check (method in ('bank_transfer', 'cash', 'gateway')),
  reference_no  text,
  proof_path    text,
  status        app.payment_status not null default 'pending_verification',
  note          text,
  verified_by   uuid references auth.users(id),
  verified_at   timestamptz,
  paid_at       timestamptz,
  created_by    uuid references auth.users(id),
  created_at    timestamptz not null default now()
);

comment on table public.payments is
  'Pembayaran manual (transfer bank + bukti) atau via gateway. Verifikasi dilakukan owner.';

create index idx_payments_invoice on public.payments (invoice_id);
create index idx_payments_pending on public.payments (status) where status = 'pending_verification';
