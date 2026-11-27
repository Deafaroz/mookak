-- ============================================================================
-- 0007 - Lembur: aturan (mengikat UU), pengajuan, dan hasil perhitungan
-- ============================================================================
-- Pembagian wewenang:
--   overtime_rules   -> tarif & batas. Mengikuti PP 35/2021, bukan kebijakan
--                       bebas perusahaan. Yang boleh disesuaikan tenant hanya
--                       pola kerja (5/6 hari) dan komponen upah.
--   overtime_requests -> perintah kerja + persetujuan karyawan (Pasal 28).
--   overtime_calculations -> hasil hitung yang dibekukan (dasar pembayaran).
-- ----------------------------------------------------------------------------

create table public.overtime_rules (
  id                     uuid primary key default gen_random_uuid(),
  company_id             uuid not null references public.companies(id) on delete cascade,
  work_pattern           text not null default 'five_day'
                         check (work_pattern in ('five_day', 'six_day')),
  effective_from         date not null,
  effective_to           date,
  hourly_divisor         numeric(6, 2) not null default 173,
  workday_multipliers    numeric[] not null default '{1.5,2}',
  rest_day_multipliers   numeric[] not null default '{2,2,2,2,2,2,2,2,3,4,4,4}',
  max_hours_per_day      integer not null default 4,
  max_hours_per_week     integer not null default 18,
  legal_reference        text not null default 'PP 35/2021 Pasal 26 dan Pasal 31',
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  unique (company_id, work_pattern, effective_from),
  check (effective_to is null or effective_to > effective_from)
);

comment on table public.overtime_rules is
  'Tarif lembur mengikat aturan ketenagakerjaan. workday_multipliers[1]=1,5x untuk jam pertama, sisanya 2x.';
comment on column public.overtime_rules.rest_day_multipliers is
  'Pengali per jam untuk hari istirahat/libur: 5 hari kerja = 8 jam x2, jam ke-9 x3, jam 10-12 x4.';

create trigger trg_overtime_rules_updated
  before update on public.overtime_rules
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.overtime_requests (
  id             uuid primary key default gen_random_uuid(),
  company_id     uuid not null references public.companies(id) on delete cascade,
  employee_id    uuid not null references public.employees(id) on delete cascade,
  approver_id    uuid references public.employees(id) on delete set null,
  work_date      date not null,
  planned_minutes integer not null check (planned_minutes between 1 and 720),
  actual_minutes  integer check (actual_minutes between 0 and 1440),
  reason         text,
  status         app.overtime_status not null default 'pending',
  consent_at     timestamptz,
  decided_at     timestamptz,
  decision_note  text,
  created_by     uuid references auth.users(id),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

comment on column public.overtime_requests.consent_at is
  'Persetujuan karyawan atas perintah lembur (PP 35/2021 Pasal 28).';

create index idx_overtime_requests_pending on public.overtime_requests (company_id, status)
  where status = 'pending';
create index idx_overtime_requests_approver on public.overtime_requests (approver_id)
  where status = 'pending';
create index idx_overtime_requests_employee on public.overtime_requests (employee_id, work_date desc);

create trigger trg_overtime_requests_updated
  before update on public.overtime_requests
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.overtime_calculations (
  id                    uuid primary key default gen_random_uuid(),
  company_id            uuid not null references public.companies(id) on delete cascade,
  employee_id           uuid not null references public.employees(id) on delete cascade,
  attendance_day_id     uuid references public.attendance_days(id) on delete cascade,
  overtime_request_id   uuid references public.overtime_requests(id) on delete set null,
  rule_id               uuid references public.overtime_rules(id) on delete set null,
  work_date             date not null,
  day_type              app.day_type not null,
  minutes               integer not null check (minutes >= 0),
  hourly_rate           numeric(14, 2) not null default 0,
  total_multiplier      numeric(8, 2) not null default 0,
  amount                numeric(14, 2) not null default 0,
  hours_detail          jsonb not null default '[]'::jsonb,
  exceeds_daily_limit   boolean not null default false,
  exceeds_weekly_limit  boolean not null default false,
  computed_at           timestamptz not null default now(),
  unique (attendance_day_id, overtime_request_id)
);

comment on column public.overtime_calculations.hours_detail is
  'Rincian per jam: [{"hour":1,"multiplier":1.5},{"hour":2,"multiplier":2}]. Pengali berjenjang, bukan rata.';
comment on column public.overtime_calculations.amount is
  'Hasil akhir yang dibekukan. Jangan dihitung ulang saat menampilkan slip lama.';

create index idx_overtime_calcs_employee on public.overtime_calculations (employee_id, work_date desc);
