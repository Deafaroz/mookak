-- ============================================================================
-- 0005 - Absensi: kebijakan, hari absensi, event, kunjungan lapangan
-- ============================================================================
-- attendance_days  = satu baris per karyawan per tanggal kerja (rekap hari).
-- attendance_events = jejak mentah setiap punch beserta bukti GPS & biometrik.
-- visits            = segmen kunjungan lapangan, urut setelah check_in kantor.
-- ----------------------------------------------------------------------------

create table public.attendance_policies (
  id                             uuid primary key default gen_random_uuid(),
  company_id                     uuid not null references public.companies(id) on delete cascade,
  name                           text not null default 'Kebijakan Default',
  effective_from                 date not null,
  effective_to                   date,
  late_grace_minutes             integer not null default 10 check (late_grace_minutes >= 0),
  late_penalty_per_minute        numeric(14, 4) not null default 0,
  late_penalty_cap_percent       numeric(5, 2) not null default 100,
  early_leave_penalty_per_minute numeric(14, 4) not null default 0,
  absent_penalty_daily_multiplier numeric(5, 2) not null default 1,
  missing_punch_counts_as_absent boolean not null default true,
  require_geofence               boolean not null default true,
  allow_outside_geofence_with_approval boolean not null default true,
  require_biometric              boolean not null default true,
  extra_rules                    jsonb not null default '{}'::jsonb,
  created_at                     timestamptz not null default now(),
  updated_at                     timestamptz not null default now(),
  unique (company_id, effective_from),
  check (effective_to is null or effective_to > effective_from)
);

comment on table public.attendance_policies is
  'Rate potongan kehadiran yang bisa diatur perusahaan. Berversi (effective_from) supaya payroll periode lama tetap akurat.';

create trigger trg_attendance_policies_updated
  before update on public.attendance_policies
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.attendance_days (
  id                  uuid primary key default gen_random_uuid(),
  company_id          uuid not null references public.companies(id) on delete cascade,
  employee_id         uuid not null references public.employees(id) on delete cascade,
  branch_id           uuid references public.branches(id) on delete set null,
  work_date           date not null,
  shift_id            uuid references public.shifts(id) on delete set null,
  scheduled_start     timestamptz,
  scheduled_end       timestamptz,
  day_status          app.day_status not null default 'scheduled',
  first_check_in_at   timestamptz,
  last_check_out_at   timestamptz,
  worked_minutes      integer not null default 0,
  late_minutes        integer not null default 0,
  early_leave_minutes integer not null default 0,
  overtime_minutes    integer not null default 0,
  leave_request_id    uuid,     -- FK ditambahkan di 0006 setelah leave_requests ada
  policy_id           uuid references public.attendance_policies(id) on delete set null,
  is_closed           boolean not null default false,
  closed_at           timestamptz,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  unique (employee_id, work_date)
);

comment on column public.attendance_days.overtime_minutes is
  'Menit lembur aktual di luar jadwal. Nilai rupiahnya dihitung di overtime_calculations.';

create index idx_attendance_days_company_date on public.attendance_days (company_id, work_date);
create index idx_attendance_days_employee on public.attendance_days (employee_id, work_date desc);

create trigger trg_attendance_days_updated
  before update on public.attendance_days
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.attendance_events (
  id                     uuid primary key default gen_random_uuid(),
  client_event_id        uuid not null,
  company_id             uuid not null references public.companies(id) on delete cascade,
  employee_id            uuid not null references public.employees(id) on delete cascade,
  attendance_day_id      uuid references public.attendance_days(id) on delete cascade,
  branch_id              uuid references public.branches(id) on delete set null,
  event_type             app.event_type not null,
  source                 app.event_source not null default 'mobile',
  occurred_at            timestamptz not null default now(),
  client_occurred_at     timestamptz,
  latitude               double precision,
  longitude              double precision,
  accuracy_m             double precision,
  distance_m             double precision,
  is_inside_geofence     boolean,
  is_offline_sync        boolean not null default false,
  webauthn_credential_id uuid references public.webauthn_credentials(id) on delete set null,
  webauthn_verified      boolean not null default false,
  device_label           text,
  photo_path             text,
  notes                  text,
  created_by             uuid references auth.users(id),
  created_at             timestamptz not null default now(),
  unique (employee_id, client_event_id)
);

comment on column public.attendance_events.client_event_id is
  'UUID buatan klien. Menjamin idempotensi saat antrian offline dikirim ulang.';
comment on column public.attendance_events.distance_m is
  'Jarak ke titik cabang yang dihitung server, bukan dari klien.';

create index idx_attendance_events_day on public.attendance_events (attendance_day_id, occurred_at);
create index idx_attendance_events_employee on public.attendance_events (employee_id, occurred_at desc);

-- ----------------------------------------------------------------------------

create table public.visits (
  id                    uuid primary key default gen_random_uuid(),
  company_id            uuid not null references public.companies(id) on delete cascade,
  employee_id           uuid not null references public.employees(id) on delete cascade,
  attendance_day_id     uuid not null references public.attendance_days(id) on delete cascade,
  seq                   integer not null check (seq > 0),
  client_name           text,
  client_address        text,
  purpose               text,
  latitude              double precision,
  longitude             double precision,
  accuracy_m            double precision,
  distance_m            double precision,
  started_at            timestamptz not null default now(),
  ended_at              timestamptz,
  duration_minutes      integer,
  status                text not null default 'ongoing'
                        check (status in ('ongoing', 'completed', 'cancelled')),
  notes                 text,
  photo_path            text,
  check_out_photo_path  text,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now(),
  unique (attendance_day_id, seq)
);

comment on table public.visits is
  'Kunjungan lapangan. Urutan seq dipakai untuk timeline Kantor -> Kunjungan 1 -> 2 -> ... -> Kantor.';

create index idx_visits_employee on public.visits (employee_id, started_at desc);

create trigger trg_visits_updated
  before update on public.visits
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------
-- Penjagaan bukti absensi.
--   1. attendance_events adalah jejak mentah (jam, GPS, biometrik). Sekali
--      ditulis tidak boleh diubah atau dihapus, karena itu yang menjadi bukti
--      bila terjadi sengketa. Trigger ini menutup jalur service_role dan
--      fungsi SECURITY DEFINER sekalipun. Perbaikan data dilakukan dengan
--      menambah event baru, bukan menimpa yang lama.
--   2. Hari absensi yang sudah ditutup (is_closed) tidak boleh diubah lagi,
--      termasuk oleh HR atau oleh payroll yang berjalan ulang.
-- ----------------------------------------------------------------------------
create or replace function app.guard_attendance_event()
returns trigger
language plpgsql
as $$
begin
  -- Penghapusan berantai terjadi hanya ketika perusahaan/ karyawan dihapus
  -- secara sengaja oleh pemilik data (pg_trigger_depth > 1). Penghapusan
  -- langsung satu event tetap ditolak.
  if tg_op = 'DELETE' and pg_trigger_depth() > 1 then
    return old;
  end if;

  raise exception 'Catatan event absensi bersifat permanen: % tidak diizinkan.', tg_op
    using errcode = '45009';
end;
$$;

comment on function app.guard_attendance_event is
  'Jejak absensi mentah tidak boleh diubah/dihapus. Koreksi dilakukan dengan event baru.';

create trigger trg_attendance_events_immutable
  before update or delete on public.attendance_events
  for each row execute function app.guard_attendance_event();

create or replace function app.guard_closed_attendance_day()
returns trigger
language plpgsql
as $$
begin
  if old.is_closed then
    raise exception 'Absensi tanggal % sudah ditutup dan tidak boleh diubah.', old.work_date
      using errcode = '45009';
  end if;
  return new;
end;
$$;

comment on function app.guard_closed_attendance_day is
  'Mencegah perubahan pada hari absensi yang sudah dikunci untuk penggajian.';

create trigger trg_attendance_days_closed
  before update on public.attendance_days
  for each row execute function app.guard_closed_attendance_day();
