-- ============================================================================
-- 0001 - Extension, schema bantu, dan tipe enum
-- Aplikasi absensi multi-tenant (Supabase / PostgreSQL 15+)
-- ============================================================================
-- Semua tabel domain ada di schema public agar otomatis terekspos PostgREST.
-- Semua fungsi bantu RLS ada di schema app agar tidak ikut terekspos sebagai API.
-- ----------------------------------------------------------------------------

-- pgcrypto tidak wajib lagi sejak PostgreSQL 13 (gen_random_uuid built-in),
-- tetapi tetap dipasang di Supabase untuk fungsi hash/random lain.
do $$
begin
  create extension if not exists pgcrypto;
exception
  when others then
    raise notice 'pgcrypto dilewati: %', sqlerrm;
end $$;

create schema if not exists app;

comment on schema app is 'Fungsi bantu internal (RLS, perhitungan). Tidak diekspos sebagai API.';

-- ----------------------------------------------------------------------------
-- Enum domain
-- Catatan: nilai enum bisa ditambah dengan ALTER TYPE ... ADD VALUE.
-- ----------------------------------------------------------------------------

-- Peran karyawan di dalam satu tenant (bukan peran platform).
create type app.member_role as enum (
  'employee',      -- karyawan biasa
  'supervisor',    -- atasan divisi, boleh approve cuti/lembur bawahannya
  'hr_admin',      -- admin HR, boleh kelola data & penggajian
  'company_admin'  -- pemilik/admin perusahaan, boleh lihat tagihan
);

-- Status satu hari kerja karyawan.
create type app.day_status as enum (
  'scheduled',
  'present',
  'late',
  'absent',
  'on_leave',
  'sick',
  'permit',
  'day_off',
  'holiday'
);

-- Jenis event absensi. Urutan inilah yang divisualisasikan sebagai timeline
-- "Kantor -> Kunjungan 1 -> Kunjungan 2 -> ... -> Kantor".
create type app.event_type as enum (
  'check_in',
  'check_out',
  'break_start',
  'break_end',
  'visit_in',
  'visit_out'
);

create type app.event_source as enum ('mobile', 'web', 'kiosk', 'manual', 'offline_sync');

create type app.leave_status as enum ('draft', 'pending', 'approved', 'rejected', 'cancelled');

-- Jenis mutasi saldo cuti (buku besar, bukan angka yang ditimpa).
create type app.leave_ledger_type as enum (
  'accrual',     -- hak cuti bertambah
  'carry_over',  -- sisa tahun lalu dibawa
  'reserve',     -- ditahan saat pengajuan
  'consume',     -- terpakai setelah disetujui
  'release',     -- pembebasan saldo tertahan (tolak/batal)
  'expire',      -- hangus
  'adjustment'   -- koreksi manual HR
);

create type app.overtime_status as enum ('pending', 'approved', 'rejected', 'cancelled', 'completed');

-- Jenis hari untuk perhitungan upah lembur (PP 35/2021 Pasal 31).
create type app.day_type as enum ('workday', 'rest_day', 'holiday');

create type app.invoice_status as enum ('draft', 'sent', 'paid', 'overdue', 'void');

create type app.payment_status as enum ('pending_verification', 'verified', 'rejected');

-- ----------------------------------------------------------------------------
-- Trigger bantu updated_at
-- ----------------------------------------------------------------------------
create or replace function app.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;
