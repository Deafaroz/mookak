-- ============================================================================
-- 0006 - Cuti: jenis, kebijakan, saldo, pengajuan, dan buku besar saldo
-- ============================================================================
-- Saldo tidak disimpan sebagai satu angka yang ditimpa, tetapi:
--   leave_balances = rekap berjalan per tahun (cepat dibaca)
--   leave_ledger   = catatan setiap mutasi (bisa diaudit)
-- Alur saldo: reserve (saat diajukan) -> consume (saat disetujui)
--            atau release (saat ditolak/dibatalkan).
-- ----------------------------------------------------------------------------

create table public.leave_types (
  id                   uuid primary key default gen_random_uuid(),
  company_id           uuid not null references public.companies(id) on delete cascade,
  code                 text not null,
  name                 text not null,
  is_paid              boolean not null default true,
  deducts_balance      boolean not null default true,
  requires_document    boolean not null default false,
  max_days_per_request integer,
  is_active            boolean not null default true,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  unique (company_id, code)
);

create trigger trg_leave_types_updated
  before update on public.leave_types
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.leave_policies (
  id                      uuid primary key default gen_random_uuid(),
  company_id              uuid not null references public.companies(id) on delete cascade,
  leave_type_id           uuid not null references public.leave_types(id) on delete cascade,
  effective_from          date not null,
  effective_to            date,
  entitlement_days        numeric(5, 2) not null default 12,
  accrual_method          text not null default 'monthly_prorate'
                          check (accrual_method in ('annual_grant', 'monthly_prorate')),
  min_service_months      integer not null default 12,
  max_carry_over_days     numeric(5, 2) not null default 0,
  carry_over_expiry_months integer not null default 3,
  allow_negative_balance  boolean not null default false,
  legal_reference         text,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now(),
  unique (leave_type_id, effective_from),
  check (effective_to is null or effective_to > effective_from)
);

comment on table public.leave_policies is
  'Kebijakan cuti berversi. Default 12 hari kerja mengikuti Pasal 79 UU 13/2003 dan Pasal 118 ayat (5) UU 27/2026.';

create trigger trg_leave_policies_updated
  before update on public.leave_policies
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.leave_balances (
  id                uuid primary key default gen_random_uuid(),
  company_id        uuid not null references public.companies(id) on delete cascade,
  employee_id       uuid not null references public.employees(id) on delete cascade,
  leave_type_id     uuid not null references public.leave_types(id) on delete cascade,
  balance_year      integer not null check (balance_year between 2000 and 2100),
  entitled_days     numeric(6, 2) not null default 0,
  carried_over_days numeric(6, 2) not null default 0,
  used_days         numeric(6, 2) not null default 0,
  pending_days      numeric(6, 2) not null default 0,
  expired_days      numeric(6, 2) not null default 0,
  adjustment_days   numeric(6, 2) not null default 0,
  remaining_days    numeric(6, 2) generated always as
                    (entitled_days + carried_over_days + adjustment_days
                     - used_days - pending_days - expired_days) stored,
  updated_at        timestamptz not null default now(),
  unique (employee_id, leave_type_id, balance_year)
);

comment on column public.leave_balances.pending_days is
  'Saldo yang ditahan pengajuan berstatus pending, supaya tidak bisa diajukan dua kali.';

create index idx_leave_balances_employee on public.leave_balances (employee_id, balance_year);

create trigger trg_leave_balances_updated
  before update on public.leave_balances
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.leave_requests (
  id                  uuid primary key default gen_random_uuid(),
  company_id          uuid not null references public.companies(id) on delete cascade,
  employee_id         uuid not null references public.employees(id) on delete cascade,
  leave_type_id       uuid not null references public.leave_types(id) on delete restrict,
  approver_id         uuid references public.employees(id) on delete set null,
  start_date          date not null,
  end_date            date not null,
  working_days        numeric(6, 2) not null check (working_days > 0),
  balance_year        integer not null,
  reason              text,
  status              app.leave_status not null default 'pending',
  submitted_at        timestamptz,
  decided_at          timestamptz,
  decision_note       text,
  attachment_path     text,
  replaces_request_id uuid references public.leave_requests(id) on delete set null,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  check (end_date >= start_date)
);

comment on column public.leave_requests.approver_id is
  'Snapshot atasan saat pengajuan dibuat. Jangan di-join langsung ke employees, karena mutasi atasan akan mengubah riwayat.';
comment on column public.leave_requests.working_days is
  'Dihitung server: hanya hari kerja, tidak termasuk akhir pekan dan hari libur perusahaan.';

create index idx_leave_requests_pending on public.leave_requests (company_id, status)
  where status = 'pending';
create index idx_leave_requests_approver on public.leave_requests (approver_id)
  where status = 'pending';
create index idx_leave_requests_employee on public.leave_requests (employee_id, start_date desc);

create trigger trg_leave_requests_updated
  before update on public.leave_requests
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.leave_ledger (
  id               uuid primary key default gen_random_uuid(),
  company_id       uuid not null references public.companies(id) on delete cascade,
  employee_id      uuid not null references public.employees(id) on delete cascade,
  leave_type_id    uuid not null references public.leave_types(id) on delete cascade,
  leave_request_id uuid references public.leave_requests(id) on delete set null,
  balance_year     integer not null,
  entry_type       app.leave_ledger_type not null,
  days             numeric(6, 2) not null,
  note             text,
  created_by       uuid references auth.users(id),
  created_at       timestamptz not null default now()
);

comment on column public.leave_ledger.days is
  'Perubahan sisa saldo. Negatif = saldo berkurang, positif = bertambah. Reserve -5 saat diajukan; saat disetujui consume -5 dan release +5 (totalnya tetap -5); saat ditolak/dibatalkan release +5.';

create index idx_leave_ledger_employee on public.leave_ledger (employee_id, created_at desc);

-- ----------------------------------------------------------------------------
-- Sambungkan absensi ke cuti (satu hari bisa ditandai on_leave).
-- ----------------------------------------------------------------------------
alter table public.attendance_days
  add constraint attendance_days_leave_request_fk
  foreign key (leave_request_id) references public.leave_requests(id) on delete set null;
