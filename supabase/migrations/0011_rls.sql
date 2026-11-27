-- ============================================================================
-- 0011 - Row Level Security untuk seluruh tabel
-- ============================================================================
-- Prinsip:
--   1. RLS aktif di SEMUA tabel domain. Tidak ada tabel yang "lupa diaktifkan".
--   2. Penyaringan tenant dilakukan database, bukan JavaScript.
--   3. Membaca lewat PostgREST (SELECT) boleh. Menulis data yang menentukan
--      uang, hukum, atau bukti (absensi, cuti, lembur, penggajian, tagihan)
--      HANYA lewat fungsi RPC SECURITY DEFINER yang memvalidasi dan mencatat
--      audit_log.
--   4. Izin menghapus dipisahkan dari izin mengubah. "FOR ALL" tidak dipakai
--      lagi, karena di dalamnya termasuk DELETE, dan hampir semua tabel di
--      sini memakai ON DELETE CASCADE: satu baris terhapus bisa melenyapkan
--      riwayat absensi, cuti, dan kunjungan sekaligus.
--   5. Superadmin platform TIDAK otomatis bisa membaca absensi karyawan.
-- ----------------------------------------------------------------------------

alter table public.companies              enable row level security;
alter table public.branches               enable row level security;
alter table public.departments            enable row level security;
alter table public.employees              enable row level security;
alter table public.employee_compensations enable row level security;
alter table public.webauthn_credentials   enable row level security;
alter table public.shifts                 enable row level security;
alter table public.shift_assignments      enable row level security;
alter table public.holidays               enable row level security;
alter table public.attendance_policies    enable row level security;
alter table public.attendance_days        enable row level security;
alter table public.attendance_events      enable row level security;
alter table public.visits                 enable row level security;
alter table public.leave_types            enable row level security;
alter table public.leave_policies         enable row level security;
alter table public.leave_balances         enable row level security;
alter table public.leave_requests         enable row level security;
alter table public.leave_ledger           enable row level security;
alter table public.overtime_rules         enable row level security;
alter table public.overtime_requests      enable row level security;
alter table public.overtime_calculations  enable row level security;
alter table public.payroll_periods        enable row level security;
alter table public.payroll_items          enable row level security;
alter table public.platform_settings      enable row level security;
alter table public.plans                  enable row level security;
alter table public.subscriptions          enable row level security;
alter table public.invoices               enable row level security;
alter table public.invoice_items          enable row level security;
alter table public.payments               enable row level security;
alter table public.platform_admins        enable row level security;
alter table public.audit_log              enable row level security;
alter table public.notifications          enable row level security;
alter table public.notification_reads     enable row level security;

-- ----------------------------------------------------------------------------
-- Tenant: perusahaan
-- ----------------------------------------------------------------------------
create policy companies_select on public.companies
  for select to authenticated
  using (id = app.current_company_id() or app.is_superadmin());

create policy companies_update on public.companies
  for update to authenticated
  using (id = app.current_company_id() and app.is_company_admin())
  with check (id = app.current_company_id() and app.is_company_admin());

create policy companies_insert on public.companies
  for insert to authenticated
  with check (app.is_superadmin());

-- ----------------------------------------------------------------------------
-- Cabang & divisi: semua karyawan boleh melihat, HR boleh menambah/mengubah.
-- Menghapus cabang hanya admin perusahaan, karena cascade-nya memutus
-- karyawan dari titik absennya.
-- ----------------------------------------------------------------------------
create policy branches_select on public.branches
  for select to authenticated
  using (company_id = app.current_company_id() or app.is_superadmin());

create policy branches_insert on public.branches
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy branches_update on public.branches
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy branches_delete on public.branches
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

create policy departments_select on public.departments
  for select to authenticated
  using (company_id = app.current_company_id());

create policy departments_insert on public.departments
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy departments_update on public.departments
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy departments_delete on public.departments
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

-- ----------------------------------------------------------------------------
-- Karyawan: baca sesuai cakupan, tulis oleh HR, TIDAK BOLEH dihapus.
-- Karyawan yang keluar dinonaktifkan (is_active = false / resigned), supaya
-- riwayat absensi dan penggajiannya tetap utuh.
-- Perubahan peran dijaga trigger app.guard_employee_write (lihat 0002).
-- ----------------------------------------------------------------------------
create policy employees_select on public.employees
  for select to authenticated
  using (app.can_view_employee(id));

create policy employees_insert on public.employees
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy employees_update on public.employees
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

-- ----------------------------------------------------------------------------
-- Kompensasi: paling sensitif. Hanya HR dan pemilik datanya.
-- Riwayat gaji tidak dihapus: diakhiri dengan effective_to.
-- ----------------------------------------------------------------------------
create policy compensations_select on public.employee_compensations
  for select to authenticated
  using (employee_id = app.current_employee_id() or app.can_manage_hr());

create policy compensations_insert on public.employee_compensations
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy compensations_update on public.employee_compensations
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

-- ----------------------------------------------------------------------------
-- Kredensial WebAuthn: karyawan mendaftarkan perangkatnya sendiri
-- ----------------------------------------------------------------------------
create policy webauthn_select on public.webauthn_credentials
  for select to authenticated
  using (employee_id = app.current_employee_id() or app.can_manage_hr());

create policy webauthn_insert on public.webauthn_credentials
  for insert to authenticated
  with check (employee_id = app.current_employee_id());

create policy webauthn_update on public.webauthn_credentials
  for update to authenticated
  using (employee_id = app.current_employee_id() or app.can_manage_hr())
  with check (employee_id = app.current_employee_id() or app.can_manage_hr());

create policy webauthn_delete on public.webauthn_credentials
  for delete to authenticated
  using (app.can_manage_hr());

-- ----------------------------------------------------------------------------
-- Jadwal, hari libur, kebijakan, aturan lembur, jenis cuti
-- Dibaca seluruh karyawan (mereka perlu tahu jadwalnya), diubah HR/supervisor.
-- Penghapusan dibatasi admin perusahaan.
-- ----------------------------------------------------------------------------
create policy shifts_select on public.shifts
  for select to authenticated
  using (company_id = app.current_company_id());

create policy shifts_insert on public.shifts
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy shifts_update on public.shifts
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy shifts_delete on public.shifts
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

create policy shift_assignments_select on public.shift_assignments
  for select to authenticated
  using (company_id = app.current_company_id());

create policy shift_assignments_insert on public.shift_assignments
  for insert to authenticated
  with check (company_id = app.current_company_id()
              and app.current_role() in ('supervisor', 'hr_admin', 'company_admin'));

create policy shift_assignments_update on public.shift_assignments
  for update to authenticated
  using (company_id = app.current_company_id()
         and app.current_role() in ('supervisor', 'hr_admin', 'company_admin'))
  with check (company_id = app.current_company_id()
              and app.current_role() in ('supervisor', 'hr_admin', 'company_admin'));

create policy shift_assignments_delete on public.shift_assignments
  for delete to authenticated
  using (company_id = app.current_company_id()
         and app.current_role() in ('supervisor', 'hr_admin', 'company_admin'));

create policy holidays_select on public.holidays
  for select to authenticated
  using (company_id = app.current_company_id());

create policy holidays_insert on public.holidays
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy holidays_update on public.holidays
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy holidays_delete on public.holidays
  for delete to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr());

create policy attendance_policies_select on public.attendance_policies
  for select to authenticated
  using (company_id = app.current_company_id());

create policy attendance_policies_insert on public.attendance_policies
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy attendance_policies_update on public.attendance_policies
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy attendance_policies_delete on public.attendance_policies
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

create policy overtime_rules_select on public.overtime_rules
  for select to authenticated
  using (company_id = app.current_company_id());

create policy overtime_rules_insert on public.overtime_rules
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy overtime_rules_update on public.overtime_rules
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy overtime_rules_delete on public.overtime_rules
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

create policy leave_types_select on public.leave_types
  for select to authenticated
  using (company_id = app.current_company_id());

create policy leave_types_insert on public.leave_types
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy leave_types_update on public.leave_types
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy leave_types_delete on public.leave_types
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

create policy leave_policies_select on public.leave_policies
  for select to authenticated
  using (company_id = app.current_company_id());

create policy leave_policies_insert on public.leave_policies
  for insert to authenticated
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy leave_policies_update on public.leave_policies
  for update to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr())
  with check (company_id = app.current_company_id() and app.can_manage_hr());

create policy leave_policies_delete on public.leave_policies
  for delete to authenticated
  using (company_id = app.current_company_id() and app.is_company_admin());

-- ----------------------------------------------------------------------------
-- Absensi: baca sesuai cakupan, tulis HANYA lewat RPC.
-- Tidak ada policy INSERT/UPDATE/DELETE sama sekali. Koreksi oleh HR dilakukan
-- lewat rpc_correct_attendance_day (tercatat di audit_log), bukan lewat
-- PostgREST, supaya late_minutes/overtime_minutes tidak bisa diubah tanpa
-- jejak. attendance_events bahkan tidak bisa diubah oleh fungsi mana pun
-- (lihat trigger di 0005).
-- ----------------------------------------------------------------------------
create policy attendance_days_select on public.attendance_days
  for select to authenticated
  using (app.can_view_employee(employee_id));

create policy attendance_events_select on public.attendance_events
  for select to authenticated
  using (app.can_view_employee(employee_id));

create policy visits_select on public.visits
  for select to authenticated
  using (app.can_view_employee(employee_id));

-- ----------------------------------------------------------------------------
-- Cuti: saldo dan pengajuan hanya berubah lewat RPC
-- ----------------------------------------------------------------------------
create policy leave_balances_select on public.leave_balances
  for select to authenticated
  using (employee_id = app.current_employee_id() or app.can_manage_hr());

create policy leave_requests_select on public.leave_requests
  for select to authenticated
  using (employee_id = app.current_employee_id()
         or approver_id = app.current_employee_id()
         or app.can_view_employee(employee_id));

create policy leave_ledger_select on public.leave_ledger
  for select to authenticated
  using (employee_id = app.current_employee_id() or app.can_manage_hr());

-- ----------------------------------------------------------------------------
-- Lembur: pengajuan dan hasil hitung hanya lewat RPC
-- ----------------------------------------------------------------------------
create policy overtime_requests_select on public.overtime_requests
  for select to authenticated
  using (employee_id = app.current_employee_id()
         or approver_id = app.current_employee_id()
         or app.can_view_employee(employee_id));

create policy overtime_calculations_select on public.overtime_calculations
  for select to authenticated
  using (employee_id = app.current_employee_id() or app.can_view_employee(employee_id));

-- ----------------------------------------------------------------------------
-- Payroll: HANYA SELECT. Policy tulis sengaja tidak ada, sama seperti
-- absensi dan pembayaran.
-- Alasan: payroll adalah uang. Kalau HR bisa INSERT/UPDATE/DELETE langsung,
-- gaji bisa ditulis tanpa lewat perhitungan, tanpa audit, dan tanpa memeriksa
-- status periode (periode terkunci bisa ditembus dengan mengubah item).
-- Semua penulisan lewat RPC SECURITY DEFINER di 0008:
--   rpc_generate_payroll        -> membuat periode + menghitung item
--   rpc_set_payroll_period_status -> draft -> locked -> paid
--   rpc_delete_payroll_period   -> membatalkan draf
-- Karyawan hanya melihat slip miliknya sendiri; HR melihat seluruh perusahaan.
-- ----------------------------------------------------------------------------
create policy payroll_periods_select on public.payroll_periods
  for select to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr());

create policy payroll_items_select on public.payroll_items
  for select to authenticated
  using (employee_id = app.current_employee_id()
         or (company_id = app.current_company_id() and app.can_manage_hr()));

-- ----------------------------------------------------------------------------
-- Penagihan. Pembayaran TIDAK punya policy INSERT: hanya lewat
-- rpc_record_payment / rpc_verify_payment, supaya status invoice ikut berubah
-- dan owner mendapat notifikasi.
-- ----------------------------------------------------------------------------
create policy plans_select on public.plans
  for select to anon, authenticated
  using (is_active or app.is_superadmin());

create policy plans_insert on public.plans
  for insert to authenticated
  with check (app.is_superadmin());

create policy plans_update on public.plans
  for update to authenticated
  using (app.is_superadmin())
  with check (app.is_superadmin());

create policy plans_delete on public.plans
  for delete to authenticated
  using (app.is_superadmin());

create policy subscriptions_select on public.subscriptions
  for select to authenticated
  using ((company_id = app.current_company_id() and app.is_company_admin()) or app.is_superadmin());

create policy subscriptions_insert on public.subscriptions
  for insert to authenticated
  with check (app.is_superadmin());

create policy subscriptions_update on public.subscriptions
  for update to authenticated
  using (app.is_superadmin())
  with check (app.is_superadmin());

create policy subscriptions_delete on public.subscriptions
  for delete to authenticated
  using (app.is_superadmin());

create policy invoices_select on public.invoices
  for select to authenticated
  using ((company_id = app.current_company_id() and app.is_company_admin()) or app.is_superadmin());

create policy invoices_insert on public.invoices
  for insert to authenticated
  with check (app.is_superadmin());

create policy invoices_update on public.invoices
  for update to authenticated
  using (app.is_superadmin())
  with check (app.is_superadmin());

create policy invoices_delete on public.invoices
  for delete to authenticated
  using (app.is_superadmin());

create policy invoice_items_select on public.invoice_items
  for select to authenticated
  using (exists (
    select 1 from public.invoices i
    where i.id = invoice_items.invoice_id
      and ((i.company_id = app.current_company_id() and app.is_company_admin()) or app.is_superadmin())
  ));

create policy invoice_items_insert on public.invoice_items
  for insert to authenticated
  with check (app.is_superadmin());

create policy invoice_items_update on public.invoice_items
  for update to authenticated
  using (app.is_superadmin())
  with check (app.is_superadmin());

create policy invoice_items_delete on public.invoice_items
  for delete to authenticated
  using (app.is_superadmin());

create policy payments_select on public.payments
  for select to authenticated
  using ((company_id = app.current_company_id() and app.is_company_admin()) or app.is_superadmin());

-- ----------------------------------------------------------------------------
-- Platform & inbox
-- ----------------------------------------------------------------------------
create policy platform_admins_select on public.platform_admins
  for select to authenticated
  using (app.is_superadmin() or user_id = auth.uid());

create policy platform_admins_insert on public.platform_admins
  for insert to authenticated
  with check (app.is_superadmin());

create policy platform_admins_update on public.platform_admins
  for update to authenticated
  using (app.is_superadmin())
  with check (app.is_superadmin());

create policy platform_admins_delete on public.platform_admins
  for delete to authenticated
  using (app.is_superadmin());

-- audit_log sengaja tanpa policy INSERT/UPDATE/DELETE: hanya ditulis oleh
-- fungsi SECURITY DEFINER, dan hanya superadmin yang boleh membacanya.
create policy audit_log_select on public.audit_log
  for select to authenticated
  using (app.is_superadmin());

create policy platform_settings_select on public.platform_settings
  for select to authenticated
  using (app.is_superadmin());

create policy platform_settings_insert on public.platform_settings
  for insert to authenticated
  with check (app.is_superadmin());

create policy platform_settings_update on public.platform_settings
  for update to authenticated
  using (app.is_superadmin())
  with check (app.is_superadmin());

create policy notifications_select on public.notifications
  for select to authenticated
  using (
    app.is_superadmin()
    or (company_id = app.current_company_id() and (
         audience = 'all'
         or (audience = 'company_admin' and app.can_manage_hr())
         or (audience = 'user' and user_id = auth.uid())
       ))
    or (company_id is null and audience = 'all')
  );

create policy notifications_insert on public.notifications
  for insert to authenticated
  with check (
    app.is_superadmin()
    or (company_id = app.current_company_id() and app.can_manage_hr())
  );

create policy notifications_delete on public.notifications
  for delete to authenticated
  using (
    app.is_superadmin()
    or (company_id = app.current_company_id() and app.is_company_admin())
  );

create policy notification_reads_select on public.notification_reads
  for select to authenticated
  using (user_id = auth.uid());

create policy notification_reads_insert on public.notification_reads
  for insert to authenticated
  with check (user_id = auth.uid());

create policy notification_reads_delete on public.notification_reads
  for delete to authenticated
  using (user_id = auth.uid());

-- ----------------------------------------------------------------------------
-- Hak akses dasar (RLS tetap yang menentukan baris mana yang terlihat)
-- ----------------------------------------------------------------------------
grant usage on schema public to anon, authenticated, service_role;
grant usage on schema app to anon, authenticated, service_role;

grant select, insert, update, delete on all tables in schema public to authenticated;
grant select on public.plans to anon;

-- Policy plans_select juga berlaku untuk anon dan memakai app.is_superadmin().
-- Tanpa grant ini, permintaan tanpa login gagal 401 "permission denied for
-- function is_superadmin" sebelum baris sempat disaring RLS.
grant execute on function app.is_superadmin() to anon;
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to authenticated, service_role;
