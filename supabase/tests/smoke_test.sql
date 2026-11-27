-- ============================================================================
-- Uji fungsional (jalankan setelah semua migrasi, di database kosong)
-- ============================================================================
-- Yang diuji:
--   1. seed default perusahaan
--   2. absen: geofence, akurasi, biometrik, idempotensi offline
--   3. cuti: hari kerja, saldo tertahan, approval atasan
--   4. lembur: pengali berjenjang 1,5 + 2 + 2 = 5,5
--   5. invoice: snapshot seat, minimum seat, pajak
--   6. RLS: isolasi data antar pengguna
-- ----------------------------------------------------------------------------

\set ON_ERROR_STOP on

-- ---------------------------------------------------------------------------
-- Data uji
-- ---------------------------------------------------------------------------
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'owner@uji.id'),
  ('22222222-2222-2222-2222-222222222222', 'hr@uji.id'),
  ('33333333-3333-3333-3333-333333333333', 'spv@uji.id'),
  ('44444444-4444-4444-4444-444444444444', 'staf@uji.id'),
  ('55555555-5555-5555-5555-555555555555', 'platform@uji.id');

insert into public.companies (id, name, slug)
values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'PT Uji', 'pt-uji');

insert into public.platform_admins (user_id, full_name, email)
values ('11111111-1111-1111-1111-111111111111', 'Owner Platform', 'owner@uji.id'),
       ('55555555-5555-5555-5555-555555555555', 'Superadmin Murni', 'platform@uji.id');

insert into public.branches (id, company_id, name, code, latitude, longitude, geofence_radius_m, timezone)
values ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
        'Pusat', 'PST', -6.200000, 106.816666, 100, 'Asia/Jakarta');

insert into public.departments (id, company_id, name)
values ('dddddddd-dddd-dddd-dddd-dddddddddddd', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Operasional');

insert into public.employees
  (id, company_id, user_id, branch_id, department_id, supervisor_id, employee_no, full_name, role, schedule_type)
values
  ('e0000000-0000-0000-0000-000000000001', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   '11111111-1111-1111-1111-111111111111', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
   'dddddddd-dddd-dddd-dddd-dddddddddddd', null, 'EMP-001', 'Owner Uji', 'company_admin', 'regular'),
  ('e0000000-0000-0000-0000-000000000002', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   '22222222-2222-2222-2222-222222222222', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
   'dddddddd-dddd-dddd-dddd-dddddddddddd', null, 'EMP-002', 'HR Uji', 'hr_admin', 'regular'),
  ('e0000000-0000-0000-0000-000000000003', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   '33333333-3333-3333-3333-333333333333', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
   'dddddddd-dddd-dddd-dddd-dddddddddddd', null, 'EMP-003', 'Supervisor Uji', 'supervisor', 'regular'),
  ('e0000000-0000-0000-0000-000000000004', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   '44444444-4444-4444-4444-444444444444', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
   'dddddddd-dddd-dddd-dddd-dddddddddddd', 'e0000000-0000-0000-0000-000000000003',
   'EMP-004', 'Staf Uji', 'employee', 'regular');

-- karyawan uji dianggap sudah bekerja > 1 tahun agar hak cuti penuh (12 hari),
-- bukan prorata tahun berjalan.
update public.employees set joined_at = current_date - 400;

update public.departments
   set head_employee_id = 'e0000000-0000-0000-0000-000000000003'
 where id = 'dddddddd-dddd-dddd-dddd-dddddddddddd';

select app.seed_company_defaults('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');

insert into public.webauthn_credentials (id, company_id, employee_id, credential_id, public_key, device_label)
values ('cccccccc-cccc-cccc-cccc-cccccccccccc', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
        'e0000000-0000-0000-0000-000000000004', 'cred-staf', '\x01'::bytea, 'HP Staf');

insert into public.employee_compensations (company_id, employee_id, base_salary, fixed_allowance, effective_from)
values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'e0000000-0000-0000-0000-000000000004',
        5000000, 1000000, current_date - 30);

insert into public.subscriptions (company_id, plan_id, status, billing_cycle, price_per_employee, seats)
select 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', id, 'active', 'monthly', 12500, 4
from public.plans where code = 'standard';

insert into public.holidays (company_id, holiday_date, name)
values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', current_date + 3, 'Libur Uji');

-- ---------------------------------------------------------------------------
-- 1. Invoice: 4 karyawan, minimum 6 seat, gratis 5 -> 1 seat ditagih
-- ---------------------------------------------------------------------------
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);
set role authenticated;

do $$
declare
  v jsonb;
begin
  v := public.rpc_generate_invoice(
         'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
         date_trunc('month', current_date)::date,
         (date_trunc('month', current_date) + interval '1 month - 1 day')::date);

  if (v->>'billable_seats')::int <> 1 then
    raise exception 'billable_seats salah: %', v;
  end if;
  if (v->>'subtotal')::numeric <> 12500 then
    raise exception 'subtotal salah: %', v;
  end if;
  if (v->>'tax_amount')::numeric <> 1375 then
    raise exception 'pajak salah: %', v;
  end if;
  if (v->>'total')::numeric <> 13875 then
    raise exception 'total salah: %', v;
  end if;
  if (v->>'seats')::int <> 4 then
    raise exception 'snapshot seat salah: %', v;
  end if;
end $$;

-- kirim invoice -> harus masuk inbox admin perusahaan
select public.rpc_send_invoice((select id from public.invoices order by created_at desc limit 1));

do $$
begin
  if not exists (
    select 1 from public.notifications
    where type = 'invoice' and company_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
  ) then
    raise exception 'notifikasi invoice tidak terkirim';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 2. Absen: geofence, akurasi, biometrik, idempotensi
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);
set role authenticated;

do $$
declare
  v jsonb;
begin
  -- di dalam radius
  v := public.rpc_punch(
    '99999999-0000-0000-0000-000000000001'::uuid, 'check_in',
    -6.200010, 106.816670, 15, null, 'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid, now());

  if (v->>'status') <> 'ok' then
    raise exception 'check_in gagal: %', v;
  end if;
  if (v->>'is_inside_geofence')::boolean is not true then
    raise exception 'geofence salah hitung: %', v;
  end if;

  -- kirim ulang (antrian offline) -> tidak boleh dobel
  v := public.rpc_punch(
    '99999999-0000-0000-0000-000000000001'::uuid, 'check_in',
    -6.200010, 106.816670, 15, null, 'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid, now());

  if (v->>'status') <> 'duplicate' then
    raise exception 'idempotensi gagal: %', v;
  end if;
end $$;

do $$
declare
  v_rejected boolean := false;
begin
  -- 1,1 km dari kantor -> harus ditolak
  begin
    perform public.rpc_punch(
      '99999999-0000-0000-0000-000000000002'::uuid, 'check_in',
      -6.210000, 106.816666, 15, null, 'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid, now());
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'absen di luar radius tidak ditolak';
  end if;

  v_rejected := false;

  -- tanpa kredensial biometrik -> harus ditolak
  begin
    perform public.rpc_punch(
      '99999999-0000-0000-0000-000000000003'::uuid, 'check_in',
      -6.200010, 106.816670, 15, null, null, now());
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'absen tanpa biometrik tidak ditolak';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 3. Kunjungan lapangan: urutan sequence
-- ---------------------------------------------------------------------------
do $$
declare
  v1 jsonb;
  v2 jsonb;
begin
  v1 := public.rpc_start_visit('88888888-0000-0000-0000-000000000001'::uuid,
                               -6.205, 106.820, 12, 'Toko A', 'Jl. A', 'Penagihan');
  v2 := public.rpc_start_visit('88888888-0000-0000-0000-000000000002'::uuid,
                               -6.206, 106.821, 12, 'Toko B', 'Jl. B', 'Penawaran');

  if (v1->>'seq')::int <> 1 or (v2->>'seq')::int <> 2 then
    raise exception 'urutan kunjungan salah: % / %', v1, v2;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 4. Cuti: pengajuan -> approval atasan -> saldo
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);
set role authenticated;

do $$
declare
  v jsonb;
begin
  v := public.rpc_submit_leave(
         (select id from public.leave_types where code = 'annual'
           and company_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
         current_date + 7, current_date + 11, 'Keperluan keluarga');

  if (v->>'working_days')::numeric < 1 then
    raise exception 'hari kerja cuti salah: %', v;
  end if;
  if (v->>'approver_id') <> 'e0000000-0000-0000-0000-000000000003' then
    raise exception 'approver bukan atasan langsung: %', v;
  end if;
end $$;

reset role;
select set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', false);
set role authenticated;

do $$
declare
  v_req public.leave_requests;
  v jsonb;
begin
  select * into v_req from public.leave_requests where status = 'pending' limit 1;

  if v_req.id is null then
    raise exception 'atasan tidak bisa melihat pengajuan bawahannya (RLS)';
  end if;

  v := public.rpc_decide_leave(v_req.id, true, 'Disetujui atasan');

  if (v->>'approved')::boolean is not true then
    raise exception 'approval cuti gagal: %', v;
  end if;
end $$;

reset role;

do $$
declare
  v_bal public.leave_balances;
  v_req public.leave_requests;
begin
  select * into v_req from public.leave_requests where status = 'approved' limit 1;
  select * into v_bal from public.leave_balances
   where employee_id = v_req.employee_id and leave_type_id = v_req.leave_type_id
     and balance_year = v_req.balance_year;

  if v_bal.used_days <> v_req.working_days then
    raise exception 'saldo terpakai (%) tidak sama dengan hari cuti (%)',
      v_bal.used_days, v_req.working_days;
  end if;
  if v_bal.pending_days <> 0 then
    raise exception 'saldo tertahan tidak dibersihkan: %', v_bal.pending_days;
  end if;
  if v_bal.remaining_days <> (v_bal.entitled_days - v_bal.used_days) then
    raise exception 'sisa saldo tidak konsisten: %', v_bal.remaining_days;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 5. Lembur: 3 jam di hari kerja = 1,5 + 2 + 2 = 5,5 x upah sejam
-- ---------------------------------------------------------------------------
-- Pindahkan hari absensi ke hari kerja supaya uji tidak bergantung pada hari
-- saat dijalankan: akhir pekan memakai pengali hari istirahat (2x), bukan
-- pengali hari kerja (1,5 + 2 + 2). Dipilih hari ini (bila hari kerja) atau
-- Senin berikutnya, sehingga tetap >= effective_from aturan lembur.
update public.attendance_days
   set work_date = current_date
                   + case when extract(isodow from current_date) >= 6
                          then (8 - extract(isodow from current_date))::int
                          else 0 end,
       overtime_minutes = 180,
       scheduled_end = now() - interval '3 hours'
 where employee_id = 'e0000000-0000-0000-0000-000000000004';

select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);
set role authenticated;

do $$
declare
  v jsonb;
  v_expected_rate numeric;
  v_expected_amount numeric;
begin
  v := public.rpc_compute_overtime(
         (select id from public.attendance_days
           where employee_id = 'e0000000-0000-0000-0000-000000000004'
           order by work_date desc limit 1));

  if (v->>'total_multiplier')::numeric <> 5.5 then
    raise exception 'pengali lembur salah (harus 5,5): %', v;
  end if;

  -- 6.000.000 / 173 = 34.682,08
  v_expected_rate := round(6000000::numeric / 173, 2);
  v_expected_amount := round(5.5 * v_expected_rate, 2);

  if (v->>'amount')::numeric <> v_expected_amount then
    raise exception 'upah lembur salah: dapat %, harus %', v->>'amount', v_expected_amount;
  end if;

  if jsonb_array_length(v->'hours_detail') <> 3 then
    raise exception 'rincian per jam harus 3 baris: %', v;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 6. RLS: isolasi data
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);
set role authenticated;

do $$
declare
  n int;
begin
  -- karyawan biasa hanya melihat dirinya sendiri
  select count(*) into n from public.employees;
  if n <> 1 then
    raise exception 'RLS employees bocor: % baris terlihat', n;
  end if;

  -- absensi orang lain tidak terlihat
  select count(*) into n from public.attendance_days
   where employee_id <> 'e0000000-0000-0000-0000-000000000004';
  if n <> 0 then
    raise exception 'RLS attendance bocor: % baris', n;
  end if;

  -- gaji orang lain tidak terlihat
  select count(*) into n from public.employee_compensations
   where employee_id <> 'e0000000-0000-0000-0000-000000000004';
  if n <> 0 then
    raise exception 'RLS kompensasi bocor: % baris', n;
  end if;

  -- invoice bukan untuk karyawan biasa
  select count(*) into n from public.invoices;
  if n <> 0 then
    raise exception 'RLS invoice bocor: % baris', n;
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 7. Superadmin platform (tanpa baris employees): ringkasan boleh,
--    isi absensi karyawan tidak boleh.
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '55555555-5555-5555-5555-555555555555', false);
set role authenticated;

do $$
declare
  n int;
  v_row record;
begin
  select count(*) into n from public.rpc_platform_overview();
  if n <> 1 then
    raise exception 'overview tenant salah: % baris', n;
  end if;

  select * into v_row from public.rpc_platform_overview() limit 1;
  if v_row.employee_count <> 4 then
    raise exception 'jumlah karyawan salah: %', v_row.employee_count;
  end if;

  select count(*) into n from public.attendance_days;
  if n <> 0 then
    raise exception 'superadmin bisa membaca isi absensi (% baris)', n;
  end if;

  if not exists (select 1 from public.audit_log where action = 'platform.overview') then
    raise exception 'akses overview tidak tercatat di audit_log';
  end if;
end $$;

reset role;

-- ---------------------------------------------------------------------------
-- 8. Pembayaran: admin perusahaan mencatat, superadmin memverifikasi
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);
set role authenticated;

do $$
declare
  v_inv public.invoices;
  v jsonb;
begin
  select * into v_inv from public.invoices order by created_at desc limit 1;

  v := public.rpc_record_payment(v_inv.id, v_inv.total, 'bank_transfer', 'bukti/transfer.pdf', 'TRX-001');

  if (v->>'status') <> 'ok' then
    raise exception 'pencatatan pembayaran gagal: %', v;
  end if;
end $$;

reset role;
select set_config('request.jwt.claim.sub', '55555555-5555-5555-5555-555555555555', false);
set role authenticated;

do $$
declare
  v_pay public.payments;
  v_inv public.invoices;
  v jsonb;
begin
  select * into v_pay from public.payments
   where status = 'pending_verification' order by created_at desc limit 1;

  if v_pay.id is null then
    raise exception 'pembayaran tidak tercatat';
  end if;

  v := public.rpc_verify_payment(v_pay.id, true, 'Dana diterima');

  select * into v_inv from public.invoices where id = v_pay.invoice_id;
  if v_inv.status <> 'paid' then
    raise exception 'invoice tidak menjadi lunas setelah verifikasi (status %)', v_inv.status;
  end if;
end $$;

reset role;

-- ---------------------------------------------------------------------------
-- 9. Uji negatif: percobaan yang HARUS ditolak
--    Inilah yang tidak diuji versi pertama skema, sehingga lubangnya lolos.
-- ---------------------------------------------------------------------------

-- 9a. HR tidak boleh menaikkan perannya sendiri
select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);
set role authenticated;

do $$
declare
  v_rejected boolean := false;
begin
  begin
    update public.employees set role = 'company_admin'
     where id = 'e0000000-0000-0000-0000-000000000002';
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'HR berhasil menaikkan perannya sendiri menjadi company_admin';
  end if;
end $$;

-- 9b. Karyawan tidak boleh dihapus (riwayat absensi ikut hilang lewat cascade)
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);

do $$
declare
  n int;
begin
  delete from public.employees where id = 'e0000000-0000-0000-0000-000000000004';

  select count(*) into n from public.employees where id = 'e0000000-0000-0000-0000-000000000004';
  if n <> 1 then
    raise exception 'karyawan bisa dihapus lewat API (riwayat absensinya ikut terhapus)';
  end if;
end $$;

-- 9c. Karyawan biasa tidak boleh menyiapkan data awal perusahaan
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);

do $$
declare
  v_rejected boolean := false;
begin
  begin
    perform app.seed_company_defaults('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'seed_company_defaults bisa dipanggil karyawan biasa';
  end if;
end $$;

-- 9d. Absen keluar harus ditolak bila belum absen masuk, dan absen masuk
--     tidak boleh dua kali dalam satu hari.
do $$
declare
  v_rejected boolean;
  v_at       timestamptz := now() - interval '1 day';
begin
  v_rejected := false;
  begin
    perform public.rpc_punch(gen_random_uuid(), 'check_out',
      -6.200010, 106.816670, 15, null, 'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid, v_at);
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'absen keluar diterima padahal belum absen masuk';
  end if;

  perform public.rpc_punch(gen_random_uuid(), 'check_in',
    -6.200010, 106.816670, 15, null, 'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid, v_at);

  v_rejected := false;
  begin
    perform public.rpc_punch(gen_random_uuid(), 'check_in',
      -6.200010, 106.816670, 15, null, 'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid, v_at);
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'absen masuk kedua pada hari yang sama diterima';
  end if;
end $$;

-- 9e. Jejak absensi mentah tidak bisa diubah.
--     Diuji dua lapis: trigger (bahkan untuk akses langsung database) dan
--     tidak adanya policy UPDATE bagi pengguna API.
reset role;

do $$
declare
  v_rejected boolean := false;
begin
  begin
    update public.attendance_events set latitude = 0;
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'trigger jejak absensi tidak aktif: event bisa diubah';
  end if;
end $$;

select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);
set role authenticated;

do $$
declare
  n int;
begin
  update public.attendance_events set latitude = 0
   where employee_id = 'e0000000-0000-0000-0000-000000000004';

  select count(*) into n from public.attendance_events
   where employee_id = 'e0000000-0000-0000-0000-000000000004' and latitude = 0;
  if n > 0 then
    raise exception 'jejak absensi (GPS) bisa diubah';
  end if;
end $$;

-- 9f. Invoice yang sudah lunas tidak boleh dibayar lagi
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);

do $$
declare
  v_inv public.invoices;
  v_rejected boolean := false;
begin
  select * into v_inv from public.invoices where status = 'paid' limit 1;

  begin
    perform public.rpc_record_payment(v_inv.id, 1000);
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'invoice yang sudah lunas masih bisa dibayar';
  end if;
end $$;

-- 9g. Kelebihan bayar ditolak, bukan ditelan diam-diam
reset role;
select set_config('request.jwt.claim.sub', '55555555-5555-5555-5555-555555555555', false);
set role authenticated;

do $$
begin
  perform public.rpc_generate_invoice(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    (date_trunc('month', current_date) + interval '1 month')::date,
    (date_trunc('month', current_date) + interval '2 month - 1 day')::date);
end $$;

reset role;
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);
set role authenticated;

do $$
declare
  v_inv public.invoices;
  v_rejected boolean := false;
begin
  select * into v_inv from public.invoices where status = 'draft'
   order by period_start desc limit 1;

  begin
    perform public.rpc_record_payment(v_inv.id, v_inv.total + 1);
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'pembayaran melebihi total tagihan diterima';
  end if;
end $$;

-- 9h. Periode gaji bertumpang tindih ditolak
-- Penulisan periode kini lewat rpc_generate_payroll (policy INSERT dicabut).
select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);

do $$
declare
  v_rejected boolean := false;
begin
  perform public.rpc_generate_payroll(
    date_trunc('month', current_date)::date,
    (date_trunc('month', current_date) + interval '1 month - 1 day')::date);

  begin
    perform public.rpc_generate_payroll(
      date_trunc('month', current_date)::date + 14,
      date_trunc('month', current_date)::date + 45);
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'periode gaji bertumpang tindih diterima (karyawan bisa digaji dua kali)';
  end if;
end $$;

-- 9i. Pengajuan cuti bisa dibatalkan sendiri dan saldo tertahan kembali
reset role;
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);
set role authenticated;

do $$
declare
  v jsonb;
begin
  v := public.rpc_submit_leave(
         (select id from public.leave_types where code = 'annual'
           and company_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
         current_date + 14, current_date + 18, 'Uji pembatalan');

  v := public.rpc_cancel_leave((v->>'leave_request_id')::uuid);

  if (v->>'state') <> 'cancelled' then
    raise exception 'pembatalan pengajuan gagal: %', v;
  end if;
end $$;

reset role;

do $$
declare
  v_bal public.leave_balances;
begin
  select b.* into v_bal
  from public.leave_balances b
  join public.leave_requests r
    on r.employee_id = b.employee_id
   and r.leave_type_id = b.leave_type_id
   and r.balance_year = b.balance_year
  where r.status = 'cancelled'
  limit 1;

  if v_bal.pending_days <> 0 then
    raise exception 'saldo tertahan tidak kembali setelah pembatalan: %', v_bal.pending_days;
  end if;

  -- konvensi tanda buku besar: reserve/consume negatif, release positif
  if exists (select 1 from public.leave_ledger
              where entry_type = 'reserve' and days > 0) then
    raise exception 'buku besar cuti memakai tanda yang salah (reserve positif)';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 10. Payroll: dihitung lewat RPC, policy tulis sudah dicabut
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);
set role authenticated;

do $$
declare
  v_period_start date := date_trunc('month', current_date)::date;
  v_period_end   date := (date_trunc('month', current_date) + interval '1 month - 1 day')::date;
  v_res          jsonb;
  v_item         public.payroll_items;
  v_expected_ot  numeric;
  v_period_id    uuid;
  v_rejected     boolean := false;
begin
  v_res := public.rpc_generate_payroll(v_period_start, v_period_end);

  if (v_res->>'status') <> 'ok' then
    raise exception 'generate payroll gagal: %', v_res;
  end if;

  v_period_id := (v_res->>'period_id')::uuid;

  select * into v_item
  from public.payroll_items
  where period_id = v_period_id
    and employee_id = 'e0000000-0000-0000-0000-000000000004';

  if v_item.id is null then
    raise exception 'item gaji staf tidak dibuat';
  end if;

  if v_item.base_salary <> 5000000 or v_item.fixed_allowance <> 1000000 then
    raise exception 'gaji pokok/tunjangan salah: % + %', v_item.base_salary, v_item.fixed_allowance;
  end if;

  select coalesce(sum(amount), 0) into v_expected_ot
  from public.overtime_calculations
  where employee_id = 'e0000000-0000-0000-0000-000000000004'
    and work_date between v_period_start and v_period_end;

  if v_item.overtime_amount <> v_expected_ot then
    raise exception 'lembur tidak masuk slip: slip %, seharusnya %',
      v_item.overtime_amount, v_expected_ot;
  end if;

  if v_item.net_amount <> v_item.gross_amount - v_item.attendance_deduction - v_item.leave_deduction then
    raise exception 'net tidak konsisten dengan komponennya';
  end if;

  if (v_item.detail->'attendance') is null then
    raise exception 'rincian kehadiran tidak tersimpan di detail';
  end if;

  -- hitung ulang tidak menggandakan item
  perform public.rpc_generate_payroll(v_period_start, v_period_end);

  if (select count(*) from public.payroll_items
       where period_id = v_period_id
         and employee_id = 'e0000000-0000-0000-0000-000000000004') <> 1 then
    raise exception 'hitung ulang menggandakan item gaji';
  end if;

  -- policy tulis sudah dicabut: HR pun tidak bisa insert langsung
  begin
    insert into public.payroll_items (company_id, period_id, employee_id, base_salary)
    values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', v_period_id,
            'e0000000-0000-0000-0000-000000000004', 99999999);
    raise exception 'policy tulis payroll_items masih terbuka';
  exception
    when insufficient_privilege then null;
  end;

  -- periode terkunci tidak bisa dihitung ulang
  perform public.rpc_set_payroll_period_status(v_period_id, 'locked');

  begin
    perform public.rpc_generate_payroll(v_period_start, v_period_end);
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'periode yang sudah dikunci masih bisa dihitung ulang';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 11. Aktivasi akun dengan kode 6 angka (migrasi 0015)
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- karyawan baru yang belum punya akun login
insert into public.employees
  (id, company_id, branch_id, department_id, employee_no, full_name, role)
values
  ('e0000000-0000-0000-0000-000000000005', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'dddddddd-dddd-dddd-dddd-dddddddddddd',
   'EMP-005', 'Karyawan Baru', 'employee');

-- akun Auth yang akan ditautkan saat aktivasi
insert into auth.users (id, email)
values ('66666666-6666-6666-6666-666666666666', 'baru@uji.id');

-- HR membuat kode
select set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', false);
set role authenticated;

do $$
declare
  v    jsonb;
  v_ok boolean := false;
begin
  v := public.rpc_create_invite('e0000000-0000-0000-0000-000000000005');

  if (v->>'code') !~ '^[0-9]{6}$' then
    raise exception 'kode aktivasi bukan 6 angka: %', v->>'code';
  end if;

  perform set_config('uji.invite_code', v->>'code', false);

  -- HR boleh membaca status undangan (kolom id), tanpa code_hash
  perform id from public.employee_invites
   where employee_id = 'e0000000-0000-0000-0000-000000000005';

  begin
    execute 'select code_hash from public.employee_invites limit 1';
  exception
    when insufficient_privilege then v_ok := true;
  end;

  if not v_ok then
    raise exception 'HR bisa membaca code_hash undangan lewat API';
  end if;

  -- karyawan yang sudah punya akun tidak boleh dibuatkan kode lagi
  begin
    perform public.rpc_create_invite('e0000000-0000-0000-0000-000000000004');
    raise exception 'kode dibuat untuk karyawan yang sudah punya akun';
  exception
    when sqlstate '45009' then null;
  end;
end $$;

-- karyawan biasa tidak boleh membuat kode untuk dirinya/orang lain
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);

do $$
declare
  v_rejected boolean := false;
begin
  begin
    perform public.rpc_create_invite('e0000000-0000-0000-0000-000000000005');
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'karyawan biasa bisa membuat kode aktivasi';
  end if;
end $$;

-- server (service_role) memeriksa lalu memakai kode
reset role;
select set_config('request.jwt.claim.sub', '', false);
set role service_role;

do $$
declare
  v_code  text := current_setting('uji.invite_code', true);
  v       jsonb;
  v_emp   public.employees%rowtype;
begin
  -- 8 tebakan salah harus memicu pembatas percobaan
  for i in 1..8 loop
    v := public.rpc_verify_invite('000000', 'tebak@uji.id', 'ip-tebak');
    if (v->>'status') <> 'rejected' or (v->>'code')::int <> 45006 then
      raise exception 'kode salah tidak ditolak dengan benar: %', v;
    end if;
  end loop;

  v := public.rpc_verify_invite('000000', 'tebak@uji.id', 'ip-tebak');
  if (v->>'status') <> 'rejected' or (v->>'code')::int <> 45009 then
    raise exception 'pembatas percobaan kode tidak bekerja: %', v;
  end if;

  -- kode yang benar lolos pemeriksaan dan belum terpakai
  v := public.rpc_verify_invite(v_code, 'baru@uji.id', 'ip-uji');
  if (v->>'employee_id') <> 'e0000000-0000-0000-0000-000000000005' then
    raise exception 'verify mengembalikan karyawan yang salah: %', v;
  end if;

  v := public.rpc_activate_invite(v_code, '66666666-6666-6666-6666-666666666666', 'baru@uji.id');
  if (v->>'status') <> 'ok' then
    raise exception 'aktivasi gagal: %', v;
  end if;

  select * into v_emp from public.employees
   where id = 'e0000000-0000-0000-0000-000000000005';

  if v_emp.user_id <> '66666666-6666-6666-6666-666666666666' then
    raise exception 'akun tidak tertaut ke karyawan setelah aktivasi';
  end if;

  if not exists (select 1 from public.employee_invites
                  where employee_id = v_emp.id and used_at is not null) then
    raise exception 'undangan tidak ditandai terpakai';
  end if;

  -- kode yang sama tidak bisa dipakai dua kali
  begin
    perform public.rpc_activate_invite(v_code, '66666666-6666-6666-6666-666666666666', 'baru@uji.id');
    raise exception 'kode aktivasi bisa dipakai dua kali';
  exception
    when sqlstate '45006' then null;
  end;
end $$;

-- ---------------------------------------------------------------------------
-- 12. Pendaftaran perusahaan + tambah karyawan oleh HR (migrasi 0016)
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '', false);

insert into auth.users (id, email)
values ('77777777-7777-7777-7777-777777777777', 'admin@contoh.id');

-- server mendaftarkan perusahaan baru (Edge Function memakai service_role)
set role service_role;

do $$
declare
  v          jsonb;
  v_company  uuid;
  v_rejected boolean := false;
begin
  v := public.rpc_register_company(
    jsonb_build_object('name', 'PT Contoh Baru', 'industry', 'jasa', 'headcount', 12,
                       'city', 'Bandung'),
    jsonb_build_object('name', 'Admin Contoh', 'email', 'admin@contoh.id',
                       'phone', '081234567890'),
    '77777777-7777-7777-7777-777777777777'
  );

  if (v->>'status') <> 'ok' then
    raise exception 'pendaftaran perusahaan gagal: %', v;
  end if;

  v_company := (v->>'company_id')::uuid;

  -- perusahaan percobaan + admin pertama + langganan trial
  if not exists (select 1 from public.companies
                  where id = v_company and status = 'trial' and name = 'PT Contoh Baru') then
    raise exception 'perusahaan tidak dibuat dengan status trial';
  end if;

  if not exists (select 1 from public.employees
                  where company_id = v_company
                    and user_id = '77777777-7777-7777-7777-777777777777'
                    and role = 'company_admin') then
    raise exception 'admin pertama tidak dibuat atau perannya salah';
  end if;

  if not exists (select 1 from public.subscriptions
                  where company_id = v_company and status = 'trial' and seats = 12) then
    raise exception 'langganan percobaan tidak dibuat';
  end if;

  -- tanpa pilihan eksplisit, paket tetap Standard bulanan
  if not exists (select 1 from public.subscriptions s
                  join public.plans p on p.id = s.plan_id
                  where s.company_id = v_company
                    and p.code = 'standard' and s.billing_cycle = 'monthly'
                    and s.discount_percent = 0) then
    raise exception 'paket default bukan Standard bulanan';
  end if;

  -- data awal ikut disiapkan
  if (select count(*) from public.shifts where company_id = v_company) <> 1 then
    raise exception 'shift default tidak disiapkan untuk perusahaan baru';
  end if;

  if (select count(*) from public.leave_types where company_id = v_company) <> 3 then
    raise exception 'jenis cuti default tidak disiapkan untuk perusahaan baru';
  end if;

  if (select count(*) from public.overtime_rules where company_id = v_company) <> 2 then
    raise exception 'aturan lembur default tidak disiapkan untuk perusahaan baru';
  end if;

  -- satu akun tidak boleh mendaftarkan dua perusahaan
  begin
    perform public.rpc_register_company(
      jsonb_build_object('name', 'PT Kedua', 'headcount', 5),
      jsonb_build_object('name', 'Admin Contoh', 'email', 'admin@contoh.id'),
      '77777777-7777-7777-7777-777777777777'
    );
  exception
    when sqlstate '45009' then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'akun yang sama bisa mendaftarkan perusahaan dua kali';
  end if;
end $$;

-- admin perusahaan baru menambah karyawan
reset role;
select set_config('request.jwt.claim.sub', '77777777-7777-7777-7777-777777777777', false);
set role authenticated;

do $$
declare
  v      jsonb;
  v_emp  public.employees%rowtype;
begin
  v := public.rpc_create_employee(jsonb_build_object(
    'full_name', 'Karyawan Contoh', 'email', 'karyawan@contoh.id',
    'phone', '081298765432', 'position', 'Staf gudang', 'role', 'employee'
  ));

  if (v->>'status') <> 'ok' then
    raise exception 'tambah karyawan gagal: %', v;
  end if;

  select * into v_emp from public.employees where id = (v->>'employee_id')::uuid;

  if v_emp.company_id <> app.current_company_id() then
    raise exception 'karyawan masuk ke perusahaan yang salah';
  end if;

  if v_emp.user_id is not null then
    raise exception 'karyawan baru seharusnya belum punya akun login';
  end if;

  if v_emp.employee_no <> 'KAR-0002' then
    raise exception 'nomor karyawan tidak berurutan: %', v_emp.employee_no;
  end if;

  -- admin perusahaan boleh membuat HR, tapi tidak boleh peran asing
  perform public.rpc_create_employee(jsonb_build_object(
    'full_name', 'HR Contoh', 'role', 'hr_admin'
  ));

  begin
    perform public.rpc_create_employee(jsonb_build_object(
      'full_name', 'Peran Aneh', 'role', 'company_admin'
    ));
    raise exception 'peran company_admin bisa dibuat lewat rpc_create_employee';
  exception
    when sqlstate '22023' then null;
  end;
end $$;

-- karyawan biasa di perusahaan lain tidak boleh menambah karyawan
reset role;
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);
set role authenticated;

do $$
declare
  v_rejected boolean := false;
begin
  begin
    perform public.rpc_create_employee(jsonb_build_object('full_name', 'Penyusup'));
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'karyawan biasa bisa menambah karyawan';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 13. Cabang / lokasi kantor (migrasi 0017)
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '77777777-7777-7777-7777-777777777777', false);
set role authenticated;

do $$
declare
  v_head     jsonb;
  v_second   jsonb;
  v_head_id  uuid;
  v_second_id uuid;
  v_company  uuid := app.current_company_id();
  v_emp      public.employees%rowtype;
  v_rejected boolean;
begin
  -- cabang pertama otomatis menjadi kantor pusat
  v_head := public.rpc_save_branch(jsonb_build_object(
    'name', 'Kantor Pusat', 'address', 'Jl. Uji 1',
    'latitude', -6.2088, 'longitude', 106.8456, 'geofence_radius_m', 120
  ));

  v_head_id := (v_head->>'branch_id')::uuid;

  if (v_head->>'is_head_office')::boolean is not true then
    raise exception 'cabang pertama tidak otomatis jadi kantor pusat';
  end if;

  -- karyawan lama yang belum punya cabang ikut ditempatkan
  if exists (select 1 from public.employees
              where company_id = v_company and branch_id is null) then
    raise exception 'karyawan lama tidak ditempatkan ke cabang pertama';
  end if;

  -- cabang kedua tidak boleh menggeser kantor pusat
  v_second := public.rpc_save_branch(jsonb_build_object(
    'name', 'Cabang Bandung', 'latitude', -6.9175, 'longitude', 107.6191,
    'geofence_radius_m', 200
  ));

  v_second_id := (v_second->>'branch_id')::uuid;

  if (select count(*) from public.branches
       where company_id = v_company and is_head_office) <> 1 then
    raise exception 'kantor pusat harus tepat satu';
  end if;

  -- radius di luar batas ditolak
  begin
    perform public.rpc_save_branch(jsonb_build_object(
      'name', 'Cabang Salah', 'geofence_radius_m', 9000
    ));
  exception
    when sqlstate '22023' then null;
  end;

  -- titik hanya berisi lintang ditolak
  v_rejected := false;
  begin
    perform public.rpc_save_branch(jsonb_build_object('name', 'Cabang Separo', 'latitude', -6.2));
  exception
    when sqlstate '22023' then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'titik lokasi setengah terisi diterima';
  end if;

  -- karyawan baru mengikuti cabang yang dipilih
  perform public.rpc_create_employee(jsonb_build_object(
    'full_name', 'Staf Bandung', 'role', 'employee', 'branch_id', v_second_id
  ));

  select * into v_emp from public.employees
   where company_id = v_company and full_name = 'Staf Bandung';

  if v_emp.branch_id <> v_second_id then
    raise exception 'karyawan tidak masuk ke cabang yang dipilih';
  end if;

  -- tanpa pilihan cabang, karyawan masuk kantor pusat
  perform public.rpc_create_employee(jsonb_build_object(
    'full_name', 'Staf Pusat', 'role', 'employee'
  ));

  select * into v_emp from public.employees
   where company_id = v_company and full_name = 'Staf Pusat';

  if v_emp.branch_id <> v_head_id then
    raise exception 'karyawan tanpa pilihan cabang tidak masuk kantor pusat';
  end if;

  -- cabang berisi karyawan aktif tidak boleh dinonaktifkan
  v_rejected := false;
  begin
    perform public.rpc_save_branch(jsonb_build_object(
      'id', v_second_id, 'name', 'Cabang Bandung',
      'latitude', -6.9175, 'longitude', 107.6191, 'is_active', false
    ));
  exception
    when sqlstate '45009' then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'cabang berisi karyawan aktif bisa dinonaktifkan';
  end if;

  -- memindahkan kantor pusat: yang lama otomatis turun
  perform public.rpc_save_branch(jsonb_build_object(
    'id', v_second_id, 'name', 'Cabang Bandung',
    'latitude', -6.9175, 'longitude', 107.6191, 'is_head_office', true
  ));

  if (select count(*) from public.branches
       where company_id = v_company and is_head_office) <> 1 then
    raise exception 'perpindahan kantor pusat meninggalkan lebih dari satu';
  end if;

  if not exists (select 1 from public.branches
                  where id = v_second_id and is_head_office) then
    raise exception 'kantor pusat baru tidak tersimpan';
  end if;
end $$;

-- karyawan biasa tidak boleh mengatur cabang
reset role;
select set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', false);
set role authenticated;

do $$
declare
  v_rejected boolean := false;
begin
  begin
    perform public.rpc_save_branch(jsonb_build_object('name', 'Cabang Liar'));
  exception
    when others then v_rejected := true;
  end;

  if not v_rejected then
    raise exception 'karyawan biasa bisa membuat cabang';
  end if;
end $$;

reset role;

-- ---------------------------------------------------------------------------
-- 14. Pilihan paket & siklus penagihan (migrasi 0018)
-- ---------------------------------------------------------------------------
reset role;
select set_config('request.jwt.claim.sub', '', false);

insert into auth.users (id, email) values
  ('88888888-8888-8888-8888-888888888888', 'pro@uji.id'),
  ('99999999-9999-9999-9999-999999999999', 'salah@uji.id');

set role service_role;

-- paket / siklus asing ditolak sebelum perusahaan dibuat
DO $$
DECLARE
  v_rejected boolean;
BEGIN
  v_rejected := false;
  BEGIN
    PERFORM public.rpc_register_company(
      jsonb_build_object('name', 'PT Paket Salah', 'headcount', 10, 'city', 'Medan'),
      jsonb_build_object('name', 'Admin Salah', 'email', 'salah@uji.id'),
      '99999999-9999-9999-9999-999999999999', 'gold', 'monthly');
  EXCEPTION
    WHEN sqlstate '22023' THEN v_rejected := true;
  END;

  IF NOT v_rejected THEN
    RAISE EXCEPTION 'paket asing diterima';
  END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.rpc_register_company(
      jsonb_build_object('name', 'PT Siklus Salah', 'headcount', 10, 'city', 'Medan'),
      jsonb_build_object('name', 'Admin Salah', 'email', 'salah@uji.id'),
      '99999999-9999-9999-9999-999999999999', 'standard', 'weekly');
  EXCEPTION
    WHEN sqlstate '22023' THEN v_rejected := true;
  END;

  IF NOT v_rejected THEN
    RAISE EXCEPTION 'siklus penagihan asing diterima';
  END IF;
END $$;

-- paket Pro + siklus tahunan tersimpan di langganan
DO $$
DECLARE
  v         jsonb;
  v_company uuid;
  v_sub     public.subscriptions;
BEGIN
  v := public.rpc_register_company(
    jsonb_build_object('name', 'PT Pro Tahunan', 'industry', 'jasa', 'headcount', 20,
                       'city', 'Surabaya'),
    jsonb_build_object('name', 'Admin Pro', 'email', 'pro@uji.id', 'phone', '081234567891'),
    '88888888-8888-8888-8888-888888888888', 'pro', 'annual');

  v_company := (v->>'company_id')::uuid;

  IF (v->>'plan') <> 'pro' OR (v->>'billing_cycle') <> 'annual' THEN
    RAISE EXCEPTION 'paket/siklus tidak dikembalikan: %', v;
  END IF;

  SELECT * INTO v_sub FROM public.subscriptions WHERE company_id = v_company;

  IF v_sub.plan_id <> (SELECT id FROM public.plans WHERE code = 'pro') THEN
    RAISE EXCEPTION 'langganan tidak memakai paket Pro';
  END IF;

  IF v_sub.billing_cycle <> 'annual' OR v_sub.discount_percent <> 5 THEN
    RAISE EXCEPTION 'siklus/diskon langganan salah: % / %',
      v_sub.billing_cycle, v_sub.discount_percent;
  END IF;

  IF v_sub.price_per_employee <> 20000 THEN
    RAISE EXCEPTION 'harga paket Pro salah: %', v_sub.price_per_employee;
  END IF;
END $$;

-- invoice memakai harga Pro + diskon tahunan 5%
reset role;
select set_config('request.jwt.claim.sub', '55555555-5555-5555-5555-555555555555', false);
set role authenticated;

DO $$
DECLARE
  v_company uuid := (SELECT id FROM public.companies WHERE name = 'PT Pro Tahunan');
  v         jsonb;
BEGIN
  v := public.rpc_generate_invoice(
    v_company,
    date_trunc('month', current_date)::date,
    (date_trunc('month', current_date) + interval '1 month - 1 day')::date);

  -- 1 karyawan aktif: minimum 6 seat, gratis 5 -> 1 seat x Rp20.000
  IF (v->>'subtotal')::numeric <> 20000 THEN
    RAISE EXCEPTION 'subtotal paket Pro salah: %', v;
  END IF;
  IF (v->>'discount_amount')::numeric <> 1000 THEN
    RAISE EXCEPTION 'diskon tahunan tidak dipakai: %', v;
  END IF;
  IF (v->>'tax_amount')::numeric <> 2090 THEN
    RAISE EXCEPTION 'PPN paket Pro salah: %', v;
  END IF;
  IF (v->>'total')::numeric <> 21090 THEN
    RAISE EXCEPTION 'total paket Pro salah: %', v;
  END IF;
END $$;

reset role;

select 'SEMUA UJI LULUS' as hasil;
