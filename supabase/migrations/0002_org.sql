-- ============================================================================
-- 0002 - Organisasi: perusahaan (tenant), cabang, divisi, karyawan
-- ============================================================================
-- Struktur: companies (tenant) -> branches, departments, employees
-- Divisi memotong cabang (matriks), sehingga supervisor bisa membawahi
-- karyawan di beberapa cabang sekaligus.
-- ----------------------------------------------------------------------------

create table public.companies (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  slug          text not null unique,
  legal_name    text,
  tax_id        text,                                   -- NPWP
  billing_email text,
  address       text,
  logo_path     text,
  timezone      text not null default 'Asia/Jakarta',
  currency      text not null default 'IDR',
  status        text not null default 'active'
                check (status in ('trial', 'active', 'suspended', 'closed')),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

comment on table public.companies is 'Tenant. Semua tabel domain lain wajib membawa company_id.';

create trigger trg_companies_updated
  before update on public.companies
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.branches (
  id                  uuid primary key default gen_random_uuid(),
  company_id          uuid not null references public.companies(id) on delete cascade,
  name                text not null,
  code                text,
  address             text,
  timezone            text not null default 'Asia/Jakarta',
  latitude            double precision,
  longitude           double precision,
  geofence_radius_m   integer not null default 100
                      check (geofence_radius_m between 10 and 5000),
  max_gps_accuracy_m  integer not null default 100,
  is_head_office      boolean not null default false,
  is_active           boolean not null default true,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  unique (company_id, code)
);

comment on column public.branches.geofence_radius_m is
  'Radius toleransi absen dari titik cabang. Jarak dihitung di server, bukan di HP.';

create index idx_branches_company on public.branches (company_id) where is_active;

create trigger trg_branches_updated
  before update on public.branches
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.departments (
  id               uuid primary key default gen_random_uuid(),
  company_id       uuid not null references public.companies(id) on delete cascade,
  name             text not null,
  code             text,
  head_employee_id uuid,        -- FK ditambahkan setelah tabel employees ada
  is_active        boolean not null default true,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  unique (company_id, name)
);

create index idx_departments_company on public.departments (company_id);

create trigger trg_departments_updated
  before update on public.departments
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.employees (
  id                 uuid primary key default gen_random_uuid(),
  company_id         uuid not null references public.companies(id) on delete cascade,
  user_id            uuid unique references auth.users(id) on delete set null,
  branch_id          uuid references public.branches(id) on delete set null,
  department_id      uuid references public.departments(id) on delete set null,
  supervisor_id      uuid references public.employees(id) on delete set null,
  employee_no        text,
  full_name          text not null,
  email              text,
  phone              text,
  position           text,
  role               app.member_role not null default 'employee',
  employment_status  text not null default 'permanent'
                     check (employment_status in ('permanent', 'contract', 'probation', 'intern', 'resigned')),
  schedule_type      text not null default 'regular'
                     check (schedule_type in ('regular', 'shift')),
  default_shift_id   uuid,      -- FK ditambahkan setelah tabel shifts ada
  joined_at          date not null default current_date,
  resigned_at        date,
  is_field_worker    boolean not null default false,
  is_active          boolean not null default true,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  unique (company_id, employee_no),
  check (supervisor_id is null or supervisor_id <> id)
);

comment on table public.employees is
  'Karyawan sekaligus akun pengguna. user_id = auth.users.id (satu akun satu karyawan).';
comment on column public.employees.role is
  'Peran di dalam tenant. Superadmin platform TIDAK disimpan di sini (lihat platform_admins).';
comment on column public.employees.schedule_type is
  'regular = jam kerja default perusahaan; shift = mengikuti jadwal per tanggal.';

create index idx_employees_company on public.employees (company_id) where is_active;
create index idx_employees_supervisor on public.employees (supervisor_id);
create index idx_employees_department on public.employees (department_id);

create trigger trg_employees_updated
  before update on public.employees
  for each row execute function app.set_updated_at();

alter table public.departments
  add constraint departments_head_employee_fk
  foreign key (head_employee_id) references public.employees(id) on delete set null;

-- ----------------------------------------------------------------------------
-- Kompensasi dipisah dari tabel employees karena:
--   1. RLS Postgres bersifat per baris, bukan per kolom. Gaji harus punya
--      policy sendiri agar tidak ikut terbaca halaman lain.
--   2. Butuh riwayat berlaku (effective_from/effective_to) supaya perhitungan
--      lembur dan payroll periode lama memakai angka yang benar saat itu.
-- ----------------------------------------------------------------------------

create table public.employee_compensations (
  id              uuid primary key default gen_random_uuid(),
  company_id      uuid not null references public.companies(id) on delete cascade,
  employee_id     uuid not null references public.employees(id) on delete cascade,
  base_salary     numeric(14, 2) not null default 0,
  fixed_allowance numeric(14, 2) not null default 0,
  monthly_wage    numeric(14, 2) generated always as (base_salary + fixed_allowance) stored,
  currency        text not null default 'IDR',
  effective_from  date not null,
  effective_to    date,
  note            text,
  created_by      uuid references auth.users(id),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  unique (employee_id, effective_from),
  check (effective_to is null or effective_to > effective_from),
  check (base_salary >= 0 and fixed_allowance >= 0)
);

comment on column public.employee_compensations.monthly_wage is
  'Dasar upah sejam lembur: 1/173 x (gaji pokok + tunjangan tetap). PP 35/2021.';

create index idx_compensations_employee on public.employee_compensations (employee_id, effective_from desc);

create trigger trg_compensations_updated
  before update on public.employee_compensations
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------
-- Kredensial WebAuthn per perangkat.
-- Yang disimpan hanya public key; data sidik jari tidak pernah keluar dari HP.
-- ----------------------------------------------------------------------------

create table public.webauthn_credentials (
  id            uuid primary key default gen_random_uuid(),
  company_id    uuid not null references public.companies(id) on delete cascade,
  employee_id   uuid not null references public.employees(id) on delete cascade,
  credential_id text not null unique,
  public_key    bytea not null,
  sign_count    bigint not null default 0,
  transports    text[],
  aaguid        text,
  device_label  text,
  created_at    timestamptz not null default now(),
  last_used_at  timestamptz,
  revoked_at    timestamptz
);

create index idx_webauthn_employee on public.webauthn_credentials (employee_id) where revoked_at is null;

-- ----------------------------------------------------------------------------
-- Penjagaan integritas karyawan.
--   1. Baris tidak boleh dipindah ke perusahaan lain (itu akan memindahkan
--      seluruh riwayat absensinya ke tenant lain).
--   2. Peran hanya boleh dinaikkan/diturunkan oleh admin perusahaan atau
--      superadmin. Tanpa ini, HR bisa menaikkan dirinya sendiri jadi
--      company_admin, atau membuat akun baru berperan company_admin.
--   3. Tautan akun login (user_id) hanya boleh diubah oleh mereka juga.
-- Trigger dilewati untuk akses langsung database (tanpa JWT), yaitu migrasi
-- dan service_role.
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

  return new;
end;
$$;

comment on function app.guard_employee_write is
  'Mencegah eskalasi peran dan perpindahan karyawan antar tenant lewat API.';

create trigger trg_employees_guard
  before insert or update on public.employees
  for each row execute function app.guard_employee_write();
