-- ============================================================================
-- 0014 - Data awal: pengaturan platform, paket, dan default per perusahaan
-- ============================================================================
-- Jalankan sekali setelah migrasi struktur. Fungsi app.seed_company_defaults
-- dipanggil saat perusahaan baru dibuat (dari panel superadmin / SQL editor).
-- ----------------------------------------------------------------------------

-- Identitas penerbit invoice
insert into public.platform_settings (id, company_name, tax_percent, invoice_due_days)
values (true, 'Nama Perusahaan Anda', 11, 14)
on conflict (id) do nothing;

-- Paket langganan (contoh; sesuaikan harga Anda sendiri)
insert into public.plans (code, name, price_per_employee, min_seats, free_seats, sort_order, features)
values
  ('standard', 'Standard',  12500, 6, 5, 1, '{"absensi":"gps_biometrik","shift":true,"kunjungan":false}'::jsonb),
  ('pro',      'Pro',       20000, 6, 5, 2, '{"absensi":"gps_biometrik","shift":true,"kunjungan":true,"lembur":true}'::jsonb),
  ('enterprise','Enterprise', 30000, 10, 0, 3, '{"absensi":"gps_biometrik","shift":true,"kunjungan":true,"lembur":true,"dukungan":"prioritas"}'::jsonb)
on conflict (code) do nothing;

-- ----------------------------------------------------------------------------
-- Default satu perusahaan baru:
--   - shift reguler 08:00-17:00 (Senin-Jumat)
--   - kebijakan kehadiran
--   - jenis cuti tahunan/sakit/izin + kebijakannya
--   - aturan lembur 5 hari dan 6 hari sesuai PP 35/2021
-- ----------------------------------------------------------------------------
create or replace function app.seed_company_defaults(p_company_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_shift        uuid;
  v_annual       uuid;
  v_sick         uuid;
begin
  -- Fungsi ini SECURITY DEFINER, jadi WAJIB memeriksa pemanggilnya. Tanpa cek
  -- ini, pengguna login mana pun bisa menyiapkan (dan menimpa) data awal
  -- perusahaan lain hanya dengan menebak/menyebut company_id-nya.
  if auth.uid() is not null
     and not (app.is_superadmin()
              or (p_company_id = app.current_company_id() and app.is_company_admin())) then
    raise exception 'Hanya superadmin atau admin perusahaan ini yang boleh menyiapkan data awal.'
      using errcode = '42501';
  end if;

  if not exists (select 1 from public.companies where id = p_company_id) then
    raise exception 'Perusahaan tidak ditemukan.' using errcode = '45006';
  end if;

  if not exists (select 1 from public.shifts where company_id = p_company_id) then
    insert into public.shifts (
      company_id, name, code, start_time, end_time,
      break_minutes, late_tolerance_minutes, work_days, is_default
    ) values (
      p_company_id, 'Reguler', 'REG', '08:00', '17:00',
      60, 10, '{1,2,3,4,5}'::smallint[], true
    ) returning id into v_shift;
  end if;

  if not exists (select 1 from public.attendance_policies where company_id = p_company_id) then
    insert into public.attendance_policies (
      company_id, name, effective_from,
      late_grace_minutes, require_geofence, require_biometric
    ) values (
      p_company_id, 'Kebijakan Default', current_date, 10, true, true
    );
  end if;

  if not exists (select 1 from public.leave_types where company_id = p_company_id) then
    insert into public.leave_types (company_id, code, name, is_paid, deducts_balance, requires_document)
    values (p_company_id, 'annual', 'Cuti Tahunan', true, true, false)
    returning id into v_annual;

    insert into public.leave_types (company_id, code, name, is_paid, deducts_balance, requires_document)
    values (p_company_id, 'sick', 'Cuti Sakit', true, false, true)
    returning id into v_sick;

    insert into public.leave_types (company_id, code, name, is_paid, deducts_balance, requires_document)
    values (p_company_id, 'permit', 'Izin', true, false, false);

    insert into public.leave_policies (
      company_id, leave_type_id, effective_from, entitlement_days, accrual_method,
      min_service_months, max_carry_over_days, carry_over_expiry_months, legal_reference
    ) values
      (p_company_id, v_annual, current_date, 12, 'monthly_prorate', 12, 0, 3,
       'Pasal 79 UU 13/2003; Pasal 118 ayat (5) UU 27/2026'),
      (p_company_id, v_sick, current_date, 12, 'annual_grant', 0, 0, 0,
       'Kebijakan perusahaan');
  end if;

  if not exists (select 1 from public.overtime_rules where company_id = p_company_id) then
    insert into public.overtime_rules (
      company_id, work_pattern, effective_from, workday_multipliers, rest_day_multipliers
    ) values
      (p_company_id, 'five_day', current_date, '{1.5,2}',
       '{2,2,2,2,2,2,2,2,3,4,4,4}'),
      (p_company_id, 'six_day', current_date, '{1.5,2}',
       '{2,2,2,2,2,2,2,3,4,4,4}');
  end if;

  update public.employees
     set default_shift_id = (select s.id from public.shifts s
                             where s.company_id = p_company_id and s.is_default limit 1)
   where company_id = p_company_id
     and default_shift_id is null
     and schedule_type = 'regular';
end;
$$;

comment on function app.seed_company_defaults is
  'Menyiapkan shift, kebijakan kehadiran, jenis cuti, dan aturan lembur untuk perusahaan baru.';
