-- ============================================================================
-- 0004 - Jadwal kerja: shift, penugasan per tanggal, hari libur
-- ============================================================================
-- Sistem reguler = perusahaan punya satu shift default dan karyawan memakai
-- schedule_type 'regular'. Sistem shift = penugasan per tanggal di
-- shift_assignments. Keduanya bermuara ke struktur yang sama.
-- ----------------------------------------------------------------------------

create table public.shifts (
  id                     uuid primary key default gen_random_uuid(),
  company_id             uuid not null references public.companies(id) on delete cascade,
  branch_id              uuid references public.branches(id) on delete cascade,
  name                   text not null,
  code                   text,
  start_time             time not null,
  end_time               time not null,
  crosses_midnight       boolean generated always as (end_time <= start_time) stored,
  break_minutes          integer not null default 60 check (break_minutes between 0 and 240),
  late_tolerance_minutes integer not null default 10 check (late_tolerance_minutes between 0 and 120),
  work_days              smallint[] not null default '{1,2,3,4,5}'
                         check (work_days <@ '{1,2,3,4,5,6,7}'::smallint[]),
  is_default             boolean not null default false,
  is_active              boolean not null default true,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  unique (company_id, name)
);

comment on column public.shifts.work_days is
  'Pola hari kerja ISO: 1=Senin ... 7=Minggu. 5 hari = {1,2,3,4,5}, 6 hari = {1,2,3,4,5,6}.';
comment on column public.shifts.branch_id is
  'NULL = berlaku untuk semua cabang dalam perusahaan.';

create index idx_shifts_company on public.shifts (company_id) where is_active;
create unique index uq_shifts_one_default
  on public.shifts (company_id) where is_default and is_active;

create trigger trg_shifts_updated
  before update on public.shifts
  for each row execute function app.set_updated_at();

alter table public.employees
  add constraint employees_default_shift_fk
  foreign key (default_shift_id) references public.shifts(id) on delete set null;

-- ----------------------------------------------------------------------------

create table public.shift_assignments (
  id          uuid primary key default gen_random_uuid(),
  company_id  uuid not null references public.companies(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  work_date   date not null,
  shift_id    uuid references public.shifts(id) on delete set null,
  is_day_off  boolean not null default false,
  note        text,
  created_by  uuid references auth.users(id),
  created_at  timestamptz not null default now(),
  unique (employee_id, work_date),
  check (is_day_off or shift_id is not null)
);

create index idx_shift_assignments_date on public.shift_assignments (company_id, work_date);

-- ----------------------------------------------------------------------------

create table public.holidays (
  id                    uuid primary key default gen_random_uuid(),
  company_id            uuid not null references public.companies(id) on delete cascade,
  holiday_date          date not null,
  name                  text not null,
  is_joint_leave        boolean not null default false,
  reduces_annual_leave  boolean not null default false,
  created_at            timestamptz not null default now(),
  unique (company_id, holiday_date)
);

comment on column public.holidays.reduces_annual_leave is
  'Cuti bersama. Default false mengikuti UU 27/2026 Pasal 118 ayat (6): cuti bersama tidak mengurangi cuti tahunan. Konfirmasikan ke konsultan HR sebelum diubah.';

create index idx_holidays_company_date on public.holidays (company_id, holiday_date);
