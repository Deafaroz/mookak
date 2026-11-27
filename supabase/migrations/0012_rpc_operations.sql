-- ============================================================================
-- 0012 - Fungsi RPC (satu-satunya jalan menulis data operasional)
-- ============================================================================
-- Alasan semua penulisan lewat RPC:
--   - validasi GPS, geofence, akurasi, waktu, dan biometrik dihitung server;
--   - idempotensi untuk antrian offline;
--   - angka uang (lembur, tagihan) tidak pernah dipercayakan ke browser.
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- Bantu: kirim notifikasi ke inbox
-- ----------------------------------------------------------------------------
create or replace function app.notify(
  p_company_id uuid,
  p_audience   text,
  p_user_id    uuid,
  p_type       text,
  p_title      text,
  p_body       text,
  p_ref_table  text default null,
  p_ref_id     uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_id uuid;
begin
  insert into public.notifications (company_id, audience, user_id, type, title, body, ref_table, ref_id, created_by)
  values (p_company_id, p_audience, p_user_id, p_type, p_title, p_body, p_ref_table, p_ref_id, auth.uid())
  returning id into v_id;
  return v_id;
end;
$$;

-- ----------------------------------------------------------------------------
-- Bantu: pastikan baris saldo cuti ada, hitung hak cuti bila baru dibuat.
-- ----------------------------------------------------------------------------
create or replace function app.ensure_leave_balance(
  p_company_id    uuid,
  p_employee_id   uuid,
  p_leave_type_id uuid,
  p_year          integer
)
returns public.leave_balances
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row        public.leave_balances;
  v_policy     public.leave_policies;
  v_joined     date;
  v_months     integer;
  v_entitled   numeric(6, 2);
begin
  select * into v_row
  from public.leave_balances
  where employee_id = p_employee_id and leave_type_id = p_leave_type_id and balance_year = p_year;

  if found then
    return v_row;
  end if;

  select * into v_policy
  from public.leave_policies
  where leave_type_id = p_leave_type_id
    and effective_from <= make_date(p_year, 12, 31)
    and (effective_to is null or effective_to >= make_date(p_year, 1, 1))
  order by effective_from desc
  limit 1;

  select joined_at into v_joined from public.employees where id = p_employee_id;

  if v_joined is null or v_joined > make_date(p_year, 12, 31) then
    v_entitled := 0;
  elsif coalesce(v_policy.accrual_method, 'annual_grant') = 'monthly_prorate'
        and v_joined > make_date(p_year, 1, 1) then
    v_months := 12 - (extract(month from v_joined)::int - 1);
    v_entitled := round(coalesce(v_policy.entitlement_days, 12) * v_months / 12.0, 2);
  else
    v_entitled := coalesce(v_policy.entitlement_days, 12);
  end if;

  insert into public.leave_balances (company_id, employee_id, leave_type_id, balance_year, entitled_days)
  values (p_company_id, p_employee_id, p_leave_type_id, p_year, v_entitled)
  on conflict (employee_id, leave_type_id, balance_year) do nothing
  returning * into v_row;

  if v_row.id is null then
    select * into v_row
    from public.leave_balances
    where employee_id = p_employee_id and leave_type_id = p_leave_type_id and balance_year = p_year;
  end if;

  return v_row;
end;
$$;

-- ----------------------------------------------------------------------------
-- ABSEN: check-in / check-out / break
-- ----------------------------------------------------------------------------
create or replace function public.rpc_punch(
  p_client_event_id   uuid,
  p_event_type        app.event_type,
  p_latitude          double precision default null,
  p_longitude         double precision default null,
  p_accuracy_m        double precision default null,
  p_branch_id         uuid default null,
  p_credential_id     uuid default null,
  p_client_occurred_at timestamptz default null,
  p_source            app.event_source default 'mobile',
  p_device_label      text default null,
  p_photo_path        text default null,
  p_notes             text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp_id      uuid;
  v_company_id  uuid;
  v_branch      public.branches%rowtype;
  v_shift       public.shifts%rowtype;
  v_shift_id    uuid;
  v_policy      public.attendance_policies%rowtype;
  v_tz          text;
  v_occurred    timestamptz := coalesce(p_client_occurred_at, now());
  v_local       timestamp;
  v_work_date   date;
  v_sched_start timestamptz;
  v_sched_end   timestamptz;
  v_distance    double precision;
  v_inside      boolean;
  v_late        integer := 0;
  v_early       integer := 0;
  v_ot          integer := 0;
  v_biometric   boolean := false;
  v_day         public.attendance_days;
  v_day_id      uuid;
  v_event_id    uuid;
  v_drift       integer;
begin
  v_emp_id := app.current_employee_id();
  if v_emp_id is null then
    raise exception 'Akun ini tidak terhubung ke data karyawan aktif.' using errcode = '42501';
  end if;

  select company_id into v_company_id from public.employees where id = v_emp_id;

  -- Kiriman ulang dari antrian offline: jangan divalidasi dua kali. Dicek
  -- sebelum geofence dan biometrik, karena HP bisa sudah berpindah lokasi
  -- saat antrian baru terkirim.
  select ae.id into v_event_id
  from public.attendance_events ae
  where ae.employee_id = v_emp_id and ae.client_event_id = p_client_event_id;

  if v_event_id is not null then
    return jsonb_build_object('status', 'duplicate', 'event_id', v_event_id);
  end if;

  -- Jam kejadian memakai waktu perangkat (agen offline harus tercatat pada
  -- jam sebenarnya), tetapi dibatasi: tidak boleh dari masa depan, tidak boleh
  -- lebih dari 72 jam ke belakang. Selisih > 15 menit dengan jam server
  -- ditandai sebagai is_offline_sync agar bisa diperiksa HR.
  v_drift := abs(extract(epoch from (now() - v_occurred)))::int;

  if v_occurred > now() + interval '10 minutes' then
    raise exception 'Jam perangkat lebih maju dari server (%). Perbaiki jam HP lalu coba lagi.',
      to_char(v_occurred, 'YYYY-MM-DD HH24:MI') using errcode = '22023';
  end if;

  if v_occurred < now() - interval '72 hours' then
    raise exception 'Absen untuk kejadian lebih dari 72 jam lalu tidak bisa dicatat.' using errcode = '22023';
  end if;

  if p_branch_id is not null then
    select * into v_branch from public.branches b
    where b.id = p_branch_id and b.company_id = v_company_id and b.is_active;
    if not found then
      raise exception 'Cabang tidak ditemukan untuk perusahaan ini.' using errcode = '22023';
    end if;
  else
    select b.* into v_branch
    from public.employees e
    join public.branches b on b.id = e.branch_id
    where e.id = v_emp_id;
  end if;

  v_tz := coalesce(v_branch.timezone, 'Asia/Jakarta');
  v_local := v_occurred at time zone v_tz;
  v_work_date := v_local::date;

  -- shift yang berlaku pada tanggal tersebut
  select coalesce(sa.shift_id, e.default_shift_id) into v_shift_id
  from public.employees e
  left join public.shift_assignments sa
    on sa.employee_id = e.id and sa.work_date = v_work_date
  where e.id = v_emp_id;

  if v_shift_id is not null then
    select * into v_shift from public.shifts where id = v_shift_id;

    -- shift malam: punch setelah tengah malam tetap milik tanggal mulai
    if coalesce(v_shift.crosses_midnight, false) and v_local::time < v_shift.end_time then
      v_work_date := v_work_date - 1;
      v_shift_id := null;
      select coalesce(sa.shift_id, e.default_shift_id) into v_shift_id
      from public.employees e
      left join public.shift_assignments sa
        on sa.employee_id = e.id and sa.work_date = v_work_date
      where e.id = v_emp_id;
      if v_shift_id is not null then
        select * into v_shift from public.shifts where id = v_shift_id;
      end if;
    end if;
  end if;

  select * into v_policy
  from public.attendance_policies ap
  where ap.company_id = v_company_id
    and ap.effective_from <= v_work_date
    and (ap.effective_to is null or ap.effective_to >= v_work_date)
  order by ap.effective_from desc
  limit 1;

  if v_shift.id is not null then
    v_sched_start := (v_work_date + v_shift.start_time) at time zone v_tz;
    v_sched_end := (v_work_date + v_shift.end_time
                    + case when v_shift.crosses_midnight then interval '1 day' else interval '0 day' end)
                   at time zone v_tz;
  end if;

  -- ---- geofence: dihitung di server, bukan dari klien ----
  if v_branch.id is not null and p_latitude is not null and p_longitude is not null
     and v_branch.latitude is not null and v_branch.longitude is not null then
    v_distance := app.haversine_m(p_latitude, p_longitude, v_branch.latitude, v_branch.longitude);
    v_inside := v_distance <= v_branch.geofence_radius_m;
  end if;

  if v_branch.id is not null and p_accuracy_m is not null
     and p_accuracy_m > coalesce(v_branch.max_gps_accuracy_m, 100) then
    raise exception 'Akurasi GPS terlalu rendah (%.0f m). Pindah ke area terbuka lalu coba lagi.', p_accuracy_m
      using errcode = '45003';
  end if;

  -- Tanpa cabang, geofence tidak bisa dihitung. Dulu kondisi ini lolos diam-diam
  -- sehingga absen dari mana saja diterima. Sekarang ditolak dengan pesan jelas.
  if coalesce(v_policy.require_geofence, true) and v_branch.id is null then
    raise exception 'Titik cabang kerja Anda belum diatur. Hubungi HR untuk melengkapi lokasi kantor.'
      using errcode = '45002';
  end if;

  if coalesce(v_policy.require_geofence, true) and v_branch.id is not null
     and not coalesce(v_inside, false) then
    raise exception 'Absen ditolak: Anda berada %.0f meter dari titik cabang (maksimal % meter).',
      round(coalesce(v_distance, 0)), v_branch.geofence_radius_m
      using errcode = '45002';
  end if;

  -- ---- biometrik perangkat ----
  if p_credential_id is not null then
    v_biometric := exists (
      select 1 from public.webauthn_credentials w
      where w.id = p_credential_id and w.employee_id = v_emp_id and w.revoked_at is null
    );
    if v_biometric then
      update public.webauthn_credentials set last_used_at = now() where id = p_credential_id;
    end if;
  end if;

  if coalesce(v_policy.require_biometric, true) and not v_biometric then
    raise exception 'Verifikasi sidik jari/Face ID tidak valid. Daftarkan perangkat ini lebih dulu.'
      using errcode = '45004';
  end if;

  -- ---- rekap hari (upsert dulu, baru dikunci) ----
  -- Baris hari ini dibuat/diperbarui lebih dulu supaya baris untuk tanggal
  -- yang belum ada pun ikut terkunci. Kalau SELECT ... FOR UPDATE dijalankan
  -- sebelum upsert, dua HP yang absen pada detik yang sama sama-sama tidak
  -- menemukan baris (tidak ada yang dikunci) lalu dua-duanya lolos pemeriksaan
  -- status dan mencatat absen masuk ganda.
  insert into public.attendance_days (
    company_id, employee_id, branch_id, work_date, shift_id,
    scheduled_start, scheduled_end, policy_id
  ) values (
    v_company_id, v_emp_id, v_branch.id, v_work_date, v_shift_id,
    v_sched_start, v_sched_end, v_policy.id
  )
  on conflict (employee_id, work_date) do update
    set branch_id       = coalesce(public.attendance_days.branch_id, excluded.branch_id),
        scheduled_start = coalesce(public.attendance_days.scheduled_start, excluded.scheduled_start),
        scheduled_end   = coalesce(public.attendance_days.scheduled_end, excluded.scheduled_end),
        policy_id       = coalesce(public.attendance_days.policy_id, excluded.policy_id)
  returning id into v_day_id;

  -- Kunci baris hari ini sampai transaksi selesai: punch kedua yang menunggu
  -- akan membaca status yang sudah diperbarui punch pertama.
  select * into v_day
  from public.attendance_days d
  where d.id = v_day_id
  for update;

  -- ---- mesin status: masuk dulu, keluar sekali ----
  if p_event_type = 'check_in' and v_day.first_check_in_at is not null then
    raise exception 'Anda sudah absen masuk hari ini pukul %.',
      to_char(v_day.first_check_in_at at time zone v_tz, 'HH24:MI') using errcode = '45009';
  end if;

  if p_event_type = 'check_out' then
    if v_day.first_check_in_at is null then
      raise exception 'Belum ada absen masuk hari ini. Absen masuk lebih dulu.' using errcode = '45009';
    end if;
    if v_day.last_check_out_at is not null then
      raise exception 'Anda sudah absen keluar hari ini pukul %.',
        to_char(v_day.last_check_out_at at time zone v_tz, 'HH24:MI') using errcode = '45009';
    end if;
  end if;

  -- ---- event (idempoten terhadap pengiriman ulang antrian offline) ----
  insert into public.attendance_events (
    client_event_id, company_id, employee_id, attendance_day_id, branch_id,
    event_type, source, occurred_at, client_occurred_at,
    latitude, longitude, accuracy_m, distance_m, is_inside_geofence,
    is_offline_sync, webauthn_credential_id, webauthn_verified,
    device_label, photo_path, notes, created_by
  ) values (
    p_client_event_id, v_company_id, v_emp_id, v_day_id, v_branch.id,
    p_event_type, p_source, v_occurred, p_client_occurred_at,
    p_latitude, p_longitude, p_accuracy_m, v_distance, v_inside,
    (p_source = 'offline_sync' or v_drift > 900), p_credential_id, v_biometric,
    p_device_label, p_photo_path, p_notes, auth.uid()
  )
  on conflict (employee_id, client_event_id) do nothing
  returning id into v_event_id;

  if v_event_id is null then
    select id into v_event_id
    from public.attendance_events
    where employee_id = v_emp_id and client_event_id = p_client_event_id;

    return jsonb_build_object(
      'status', 'duplicate',
      'event_id', v_event_id,
      'attendance_day_id', v_day_id
    );
  end if;

  if p_event_type = 'check_in' then
    if v_sched_start is not null then
      v_late := greatest(0,
        ceil(extract(epoch from (v_occurred - v_sched_start)) / 60)::int
        - coalesce(v_shift.late_tolerance_minutes, v_policy.late_grace_minutes, 0));
    end if;

    update public.attendance_days
       set first_check_in_at = coalesce(first_check_in_at, v_occurred),
           late_minutes = greatest(late_minutes, v_late),
           day_status = case when v_late > 0 then 'late'::app.day_status
                             else 'present'::app.day_status end
     where id = v_day_id;

  elsif p_event_type = 'check_out' then
    if v_sched_end is not null then
      if v_occurred > v_sched_end then
        v_ot := ceil(extract(epoch from (v_occurred - v_sched_end)) / 60)::int;
      elsif v_occurred < v_sched_end then
        v_early := ceil(extract(epoch from (v_sched_end - v_occurred)) / 60)::int;
      end if;
    end if;

    -- Istirahat TIDAK dikurangkan dari lembur: istirahat terjadi di tengah
    -- jam kerja, bukan setelah jam pulang. Kalau dikurangkan, lembur 2 jam
    -- hanya tercatat 1 jam dan karyawan dirugikan. Istirahat hanya
    -- mengurangi worked_minutes.
    update public.attendance_days
       set last_check_out_at = v_occurred,
           early_leave_minutes = greatest(early_leave_minutes, v_early),
           overtime_minutes = greatest(overtime_minutes, greatest(coalesce(v_ot, 0), 0)),
           worked_minutes = greatest(0,
             (extract(epoch from (v_occurred - coalesce(first_check_in_at, v_occurred))) / 60)::int
             - coalesce(v_shift.break_minutes, 0))
     where id = v_day_id;
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'event_id', v_event_id,
    'attendance_day_id', v_day_id,
    'work_date', v_work_date,
    'day_status', (select day_status from public.attendance_days where id = v_day_id),
    'distance_m', v_distance,
    'is_inside_geofence', v_inside,
    'late_minutes', v_late,
    'overtime_minutes', v_ot
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- KUNJUNGAN LAPANGAN
-- ----------------------------------------------------------------------------
create or replace function public.rpc_start_visit(
  p_client_event_id uuid,
  p_latitude        double precision,
  p_longitude       double precision,
  p_accuracy_m      double precision default null,
  p_client_name     text default null,
  p_client_address  text default null,
  p_purpose         text default null,
  p_photo_path      text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp_id     uuid;
  v_company_id uuid;
  v_day        public.attendance_days;
  v_seq        integer;
  v_visit_id   uuid;
  v_event_id   uuid;
  v_tz         text;
begin
  v_emp_id := app.current_employee_id();
  if v_emp_id is null then
    raise exception 'Akun ini tidak terhubung ke data karyawan aktif.' using errcode = '42501';
  end if;

  select company_id into v_company_id from public.employees where id = v_emp_id;

  select * into v_day
  from public.attendance_days
  where employee_id = v_emp_id
  order by work_date desc
  limit 1;

  if v_day.id is null then
    raise exception 'Lakukan absen masuk kantor terlebih dahulu.' using errcode = '45005';
  end if;

  select coalesce(c.timezone, 'Asia/Jakarta') into v_tz from public.companies c where c.id = v_company_id;
  if v_day.work_date <> (now() at time zone coalesce(v_tz, 'Asia/Jakarta'))::date then
    raise exception 'Belum ada absensi untuk hari ini.' using errcode = '45005';
  end if;

  if v_day.first_check_in_at is null then
    raise exception 'Absen masuk belum tercatat.' using errcode = '45005';
  end if;

  select coalesce(max(seq), 0) + 1 into v_seq
  from public.visits where attendance_day_id = v_day.id;

  insert into public.visits (
    company_id, employee_id, attendance_day_id, seq,
    client_name, client_address, purpose,
    latitude, longitude, accuracy_m, status, photo_path
  ) values (
    v_company_id, v_emp_id, v_day.id, v_seq,
    p_client_name, p_client_address, p_purpose,
    p_latitude, p_longitude, p_accuracy_m, 'ongoing', p_photo_path
  ) returning id into v_visit_id;

  insert into public.attendance_events (
    client_event_id, company_id, employee_id, attendance_day_id, branch_id,
    event_type, source, latitude, longitude, accuracy_m,
    photo_path, created_by
  ) values (
    p_client_event_id, v_company_id, v_emp_id, v_day.id, v_day.branch_id,
    'visit_in', 'mobile', p_latitude, p_longitude, p_accuracy_m,
    p_photo_path, auth.uid()
  )
  on conflict (employee_id, client_event_id) do nothing
  returning id into v_event_id;

  return jsonb_build_object(
    'status', 'ok',
    'visit_id', v_visit_id,
    'seq', v_seq,
    'event_id', v_event_id,
    'client_name', p_client_name
  );
end;
$$;

create or replace function public.rpc_end_visit(
  p_client_event_id uuid,
  p_visit_id        uuid,
  p_latitude        double precision default null,
  p_longitude       double precision default null,
  p_accuracy_m      double precision default null,
  p_notes           text default null,
  p_photo_path      text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp_id   uuid;
  v_visit    public.visits;
  v_event_id uuid;
begin
  v_emp_id := app.current_employee_id();
  if v_emp_id is null then
    raise exception 'Akun ini tidak terhubung ke data karyawan aktif.' using errcode = '42501';
  end if;

  select * into v_visit from public.visits where id = p_visit_id for update;

  if v_visit.id is null or v_visit.employee_id <> v_emp_id then
    raise exception 'Kunjungan tidak ditemukan.' using errcode = '45006';
  end if;
  if v_visit.status <> 'ongoing' then
    raise exception 'Kunjungan ini sudah selesai.' using errcode = '45006';
  end if;

  update public.visits
     set ended_at = now(),
         duration_minutes = ceil(extract(epoch from (now() - started_at)) / 60)::int,
         status = 'completed',
         notes = coalesce(p_notes, notes),
         check_out_photo_path = p_photo_path,
         latitude = coalesce(latitude, p_latitude),
         longitude = coalesce(longitude, p_longitude)
   where id = p_visit_id;

  insert into public.attendance_events (
    client_event_id, company_id, employee_id, attendance_day_id, branch_id,
    event_type, source, latitude, longitude, accuracy_m, photo_path, created_by
  ) values (
    p_client_event_id, v_visit.company_id, v_emp_id, v_visit.attendance_day_id, null,
    'visit_out', 'mobile', p_latitude, p_longitude, p_accuracy_m, p_photo_path, auth.uid()
  )
  on conflict (employee_id, client_event_id) do nothing
  returning id into v_event_id;

  return jsonb_build_object(
    'status', 'ok',
    'visit_id', p_visit_id,
    'duration_minutes', (select duration_minutes from public.visits where id = p_visit_id),
    'event_id', v_event_id
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- TIMELINE HARI INI (visualisasi Kantor -> Kunjungan 1 -> 2 -> ...)
-- ----------------------------------------------------------------------------
create or replace function public.rpc_day_timeline(
  p_employee_id uuid,
  p_work_date   date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_day jsonb;
  v_events jsonb;
  v_visits jsonb;
begin
  if not app.can_view_employee(p_employee_id) then
    raise exception 'Tidak berhak melihat data karyawan ini.' using errcode = '42501';
  end if;

  select to_jsonb(d) into v_day
  from public.attendance_days d
  where d.employee_id = p_employee_id and d.work_date = p_work_date;

  select coalesce(jsonb_agg(to_jsonb(e) order by e.occurred_at), '[]'::jsonb) into v_events
  from public.attendance_events e
  join public.attendance_days d on d.id = e.attendance_day_id
  where d.employee_id = p_employee_id and d.work_date = p_work_date;

  select coalesce(jsonb_agg(to_jsonb(v) order by v.seq), '[]'::jsonb) into v_visits
  from public.visits v
  join public.attendance_days d on d.id = v.attendance_day_id
  where d.employee_id = p_employee_id and d.work_date = p_work_date;

  return jsonb_build_object('day', v_day, 'events', v_events, 'visits', v_visits);
end;
$$;

-- ----------------------------------------------------------------------------
-- CUTI: pengajuan
-- ----------------------------------------------------------------------------
create or replace function public.rpc_submit_leave(
  p_leave_type_id uuid,
  p_start_date    date,
  p_end_date      date,
  p_reason        text default null,
  p_attachment_path text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp_id      uuid;
  v_company_id  uuid;
  v_approver    uuid;
  v_days        numeric(6, 2) := 0;
  v_cursor      date;
  v_year        integer := extract(year from p_start_date)::int;
  v_balance     public.leave_balances;
  v_request_id  uuid;
  v_emp_name    text;
begin
  v_emp_id := app.current_employee_id();
  if v_emp_id is null then
    raise exception 'Akun ini tidak terhubung ke data karyawan aktif.' using errcode = '42501';
  end if;

  if p_end_date < p_start_date then
    raise exception 'Tanggal selesai tidak boleh sebelum tanggal mulai.' using errcode = '22023';
  end if;

  select company_id, full_name into v_company_id, v_emp_name
  from public.employees where id = v_emp_id;

  -- hanya hari kerja yang dihitung
  v_cursor := p_start_date;
  while v_cursor <= p_end_date loop
    if app.is_working_day(v_company_id, v_emp_id, v_cursor) then
      v_days := v_days + 1;
    end if;
    v_cursor := v_cursor + 1;
  end loop;

  if v_days <= 0 then
    raise exception 'Rentang tanggal yang dipilih tidak mengandung hari kerja.' using errcode = '22023';
  end if;

  v_balance := app.ensure_leave_balance(v_company_id, v_emp_id, p_leave_type_id, v_year);

  -- Kunci baris saldo. Tanpa ini, dua pengajuan yang dikirim hampir bersamaan
  -- sama-sama membaca saldo lama dan sama-sama lolos pemeriksaan, sehingga
  -- saldo bisa menjadi minus.
  select * into v_balance
  from public.leave_balances
  where id = v_balance.id
  for update;

  if v_balance.remaining_days < v_days then
    raise exception 'Sisa cuti tidak mencukupi: tersedia % hari, dibutuhkan % hari.',
      v_balance.remaining_days, v_days using errcode = '45007';
  end if;

  -- snapshot atasan: atasan langsung, lalu kepala divisi, lalu HR
  select coalesce(e.supervisor_id, d.head_employee_id) into v_approver
  from public.employees e
  left join public.departments d on d.id = e.department_id
  where e.id = v_emp_id;

  if v_approver is null or v_approver = v_emp_id then
    select e2.id into v_approver
    from public.employees e2
    where e2.company_id = v_company_id
      and e2.is_active
      and e2.role in ('hr_admin', 'company_admin')
    order by (e2.role = 'company_admin') desc
    limit 1;
  end if;

  if v_approver is null then
    raise exception 'Belum ada atasan atau HR yang bisa menyetujui. Hubungi HR.' using errcode = '45008';
  end if;

  insert into public.leave_requests (
    company_id, employee_id, leave_type_id, approver_id,
    start_date, end_date, working_days, balance_year,
    reason, status, submitted_at, attachment_path
  ) values (
    v_company_id, v_emp_id, p_leave_type_id, v_approver,
    p_start_date, p_end_date, v_days, v_year,
    p_reason, 'pending', now(), p_attachment_path
  ) returning id into v_request_id;

  update public.leave_balances
     set pending_days = pending_days + v_days
   where id = v_balance.id;

  insert into public.leave_ledger (
    company_id, employee_id, leave_type_id, leave_request_id,
    balance_year, entry_type, days, note, created_by
  ) values (
    v_company_id, v_emp_id, p_leave_type_id, v_request_id,
    v_year, 'reserve', -v_days, 'Saldo ditahan saat pengajuan', auth.uid()
  );

  perform app.notify(
    v_company_id, 'user',
    (select user_id from public.employees where id = v_approver),
    'approval', 'Pengajuan cuti menunggu persetujuan',
    format('%s mengajukan cuti %s s.d. %s (%s hari kerja).', v_emp_name, p_start_date, p_end_date, v_days),
    'leave_requests', v_request_id
  );

  return jsonb_build_object(
    'status', 'ok',
    'leave_request_id', v_request_id,
    'working_days', v_days,
    'approver_id', v_approver,
    'remaining_days', v_balance.remaining_days - v_days
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- CUTI: keputusan atasan
-- ----------------------------------------------------------------------------
create or replace function public.rpc_decide_leave(
  p_request_id uuid,
  p_approve    boolean,
  p_note       text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_req     public.leave_requests;
  v_me      uuid := app.current_employee_id();
  v_balance public.leave_balances;
begin
  select * into v_req from public.leave_requests where id = p_request_id for update;

  if v_req.id is null then
    raise exception 'Pengajuan tidak ditemukan.' using errcode = '45006';
  end if;

  if v_req.status <> 'pending' then
    raise exception 'Pengajuan ini sudah diputuskan (status: %).', v_req.status using errcode = '45009';
  end if;

  if not (v_req.approver_id = v_me or app.can_manage_hr()) then
    raise exception 'Hanya atasan terkait atau HR yang boleh memutuskan pengajuan ini.'
      using errcode = '42501';
  end if;

  update public.leave_requests
     set status = case when p_approve then 'approved'::app.leave_status
                       else 'rejected'::app.leave_status end,
         decided_at = now(),
         decision_note = p_note
   where id = p_request_id;

  select * into v_balance
  from public.leave_balances
  where employee_id = v_req.employee_id
    and leave_type_id = v_req.leave_type_id
    and balance_year = v_req.balance_year
  for update;

  if p_approve then
    update public.leave_balances
       set pending_days = greatest(pending_days - v_req.working_days, 0),
           used_days = used_days + v_req.working_days
     where id = v_balance.id;

    insert into public.leave_ledger (
      company_id, employee_id, leave_type_id, leave_request_id,
      balance_year, entry_type, days, note, created_by
    ) values
      (v_req.company_id, v_req.employee_id, v_req.leave_type_id, v_req.id,
       v_req.balance_year, 'consume', -v_req.working_days, 'Cuti terpakai', auth.uid()),
      (v_req.company_id, v_req.employee_id, v_req.leave_type_id, v_req.id,
       v_req.balance_year, 'release', v_req.working_days, 'Saldo tertahan dibebaskan', auth.uid());

    -- tandai hari-hari cuti pada rekap absensi
    update public.attendance_days d
       set day_status = 'on_leave',
           leave_request_id = v_req.id
     where d.employee_id = v_req.employee_id
       and d.work_date between v_req.start_date and v_req.end_date
       and d.day_status not in ('present', 'late');

    perform app.notify(
      v_req.company_id, 'user',
      (select user_id from public.employees where id = v_req.employee_id),
      'approval', 'Pengajuan cuti disetujui',
      format('Cuti %s s.d. %s disetujui.%s', v_req.start_date, v_req.end_date,
             coalesce(' Catatan: ' || p_note, '')),
      'leave_requests', v_req.id
    );
  else
    update public.leave_balances
       set pending_days = greatest(pending_days - v_req.working_days, 0)
     where id = v_balance.id;

    insert into public.leave_ledger (
      company_id, employee_id, leave_type_id, leave_request_id,
      balance_year, entry_type, days, note, created_by
    ) values (
      v_req.company_id, v_req.employee_id, v_req.leave_type_id, v_req.id,
      v_req.balance_year, 'release', v_req.working_days, 'Pengajuan ditolak', auth.uid()
    );

    perform app.notify(
      v_req.company_id, 'user',
      (select user_id from public.employees where id = v_req.employee_id),
      'approval', 'Pengajuan cuti ditolak',
      format('Cuti %s s.d. %s ditolak.%s', v_req.start_date, v_req.end_date,
             coalesce(' Catatan: ' || p_note, '')),
      'leave_requests', v_req.id
    );
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'leave_request_id', p_request_id,
    'approved', p_approve,
    'remaining_days', (select remaining_days from public.leave_balances where id = v_balance.id)
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- LEMBUR: pengajuan (perintah kerja + persetujuan karyawan)
-- ----------------------------------------------------------------------------
create or replace function public.rpc_request_overtime(
  p_work_date       date,
  p_planned_minutes integer,
  p_reason          text default null,
  p_consent         boolean default true
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp_id     uuid := app.current_employee_id();
  v_company_id uuid;
  v_approver   uuid;
  v_id         uuid;
  v_name       text;
begin
  if v_emp_id is null then
    raise exception 'Akun ini tidak terhubung ke data karyawan aktif.' using errcode = '42501';
  end if;

  if p_planned_minutes < 1 or p_planned_minutes > 720 then
    raise exception 'Durasi lembur tidak wajar.' using errcode = '22023';
  end if;

  select company_id, full_name into v_company_id, v_name
  from public.employees where id = v_emp_id;

  select coalesce(e.supervisor_id, d.head_employee_id) into v_approver
  from public.employees e
  left join public.departments d on d.id = e.department_id
  where e.id = v_emp_id;

  if v_approver is null then
    raise exception 'Belum ada atasan yang bisa menyetujui lembur.' using errcode = '45008';
  end if;

  insert into public.overtime_requests (
    company_id, employee_id, approver_id, work_date,
    planned_minutes, reason, status, consent_at, created_by
  ) values (
    v_company_id, v_emp_id, v_approver, p_work_date,
    p_planned_minutes, p_reason, 'pending',
    case when p_consent then now() else null end, auth.uid()
  ) returning id into v_id;

  perform app.notify(
    v_company_id, 'user',
    (select user_id from public.employees where id = v_approver),
    'approval', 'Pengajuan lembur menunggu persetujuan',
    format('%s mengajukan lembur %s menit pada %s.', v_name, p_planned_minutes, p_work_date),
    'overtime_requests', v_id
  );

  return jsonb_build_object('status', 'ok', 'overtime_request_id', v_id, 'approver_id', v_approver);
end;
$$;

create or replace function public.rpc_decide_overtime(
  p_request_id uuid,
  p_approve    boolean,
  p_note       text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_req public.overtime_requests;
  v_me  uuid := app.current_employee_id();
begin
  select * into v_req from public.overtime_requests where id = p_request_id for update;

  if v_req.id is null then
    raise exception 'Pengajuan lembur tidak ditemukan.' using errcode = '45006';
  end if;
  if v_req.status <> 'pending' then
    raise exception 'Pengajuan lembur ini sudah diputuskan.' using errcode = '45009';
  end if;
  if not (v_req.approver_id = v_me or app.can_manage_hr()) then
    raise exception 'Hanya atasan terkait atau HR yang boleh memutuskan.' using errcode = '42501';
  end if;

  update public.overtime_requests
     set status = case when p_approve then 'approved'::app.overtime_status
                       else 'rejected'::app.overtime_status end,
         decided_at = now(),
         decision_note = p_note
   where id = p_request_id;

  return jsonb_build_object('status', 'ok', 'overtime_request_id', p_request_id, 'approved', p_approve);
end;
$$;

-- ----------------------------------------------------------------------------
-- LEMBUR: perhitungan upah (PP 35/2021)
-- Pengali berjenjang per jam, bukan rata.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_compute_overtime(p_attendance_day_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_day        public.attendance_days;
  v_rule       public.overtime_rules;
  v_pattern    text;
  v_day_type   app.day_type;
  v_minutes    integer;
  v_cap        integer;
  v_weekly     integer;
  v_hourly     numeric;
  v_multipliers numeric[];
  v_left       integer;
  v_hour_min   integer;
  v_mult       numeric;
  v_i          integer := 1;
  v_total_mult numeric := 0;
  v_amount     numeric := 0;
  v_detail     jsonb := '[]'::jsonb;
  v_calc_id    uuid;
  v_exceeds_weekly boolean := false;
begin
  select * into v_day from public.attendance_days where id = p_attendance_day_id;

  if v_day.id is null then
    raise exception 'Data absensi tidak ditemukan.' using errcode = '45006';
  end if;

  if not (app.can_view_employee(v_day.employee_id)) then
    raise exception 'Tidak berhak menghitung lembur karyawan ini.' using errcode = '42501';
  end if;

  v_minutes := greatest(coalesce(v_day.overtime_minutes, 0), 0);
  if v_minutes = 0 then
    return jsonb_build_object('status', 'ok', 'minutes', 0, 'amount', 0);
  end if;

  -- jenis hari
  if exists (select 1 from public.holidays h
             where h.company_id = v_day.company_id and h.holiday_date = v_day.work_date) then
    v_day_type := 'holiday';
  elsif not app.is_working_day(v_day.company_id, v_day.employee_id, v_day.work_date) then
    v_day_type := 'rest_day';
  else
    v_day_type := 'workday';
  end if;

  -- pola kerja 5 atau 6 hari
  select case when coalesce(array_length(s.work_days, 1), 5) >= 6 then 'six_day' else 'five_day' end
    into v_pattern
  from public.employees e
  left join public.shifts s on s.id = coalesce(v_day.shift_id, e.default_shift_id)
  where e.id = v_day.employee_id;
  v_pattern := coalesce(v_pattern, 'five_day');

  select * into v_rule
  from public.overtime_rules r
  where r.company_id = v_day.company_id
    and r.work_pattern = v_pattern
    and r.effective_from <= v_day.work_date
    and (r.effective_to is null or r.effective_to >= v_day.work_date)
  order by r.effective_from desc
  limit 1;

  if v_rule.id is null then
    raise exception 'Aturan lembur untuk perusahaan ini belum diatur.' using errcode = '45010';
  end if;

  v_hourly := app.hourly_wage(v_day.employee_id, v_day.work_date);

  v_cap := v_minutes;

  if v_day_type = 'workday' then
    -- batas 4 jam sehari
    v_cap := least(v_cap, v_rule.max_hours_per_day * 60);

    -- batas 18 jam seminggu (tidak termasuk lembur hari libur)
    select coalesce(sum(oc.minutes), 0) into v_weekly
    from public.overtime_calculations oc
    where oc.employee_id = v_day.employee_id
      and oc.day_type = 'workday'
      and oc.attendance_day_id is distinct from v_day.id
      and date_trunc('week', oc.work_date)::date = date_trunc('week', v_day.work_date)::date;

    v_cap := least(v_cap, greatest(v_rule.max_hours_per_week * 60 - v_weekly, 0));

    -- Batas 18 jam seminggu (Pasal 26 PP 35/2021) dihitung sungguhan, bukan
    -- ditulis false: kalau total lembur pekan ini melewati batas, ini yang
    -- dipakai HR untuk menegur atau menggeser jadwal.
    v_exceeds_weekly := v_minutes + v_weekly > v_rule.max_hours_per_week * 60;
  end if;

  v_multipliers := case when v_day_type = 'workday'
                        then v_rule.workday_multipliers
                        else v_rule.rest_day_multipliers end;

  if v_multipliers is null or array_length(v_multipliers, 1) is null then
    v_multipliers := array[1.5, 2]::numeric[];
  end if;

  v_left := v_cap;

  while v_left > 0 and v_i <= 24 loop
    v_hour_min := least(60, v_left);
    v_mult := coalesce(
      v_multipliers[least(v_i, array_length(v_multipliers, 1))],
      v_multipliers[array_length(v_multipliers, 1)]
    );

    v_total_mult := v_total_mult + (v_hour_min / 60.0) * v_mult;
    v_detail := v_detail || jsonb_build_object(
      'hour', v_i,
      'minutes', v_hour_min,
      'multiplier', v_mult
    );

    v_left := v_left - v_hour_min;
    v_i := v_i + 1;
  end loop;

  v_amount := round(v_total_mult * v_hourly, 2);

  delete from public.overtime_calculations
  where attendance_day_id = v_day.id and overtime_request_id is null;

  insert into public.overtime_calculations (
    company_id, employee_id, attendance_day_id, rule_id, work_date,
    day_type, minutes, hourly_rate, total_multiplier, amount, hours_detail,
    exceeds_daily_limit, exceeds_weekly_limit
  ) values (
    v_day.company_id, v_day.employee_id, v_day.id, v_rule.id, v_day.work_date,
    v_day_type, v_cap, v_hourly, round(v_total_mult, 2), v_amount, v_detail,
    (v_minutes > v_rule.max_hours_per_day * 60 and v_day_type = 'workday'),
    v_exceeds_weekly
  ) returning id into v_calc_id;

  -- Sengaja TIDAK menimpa attendance_days.overtime_minutes dengan v_cap.
  -- Kolom itu menyimpan menit lembur AKTUAL (dasar perhitungan); v_cap hanya
  -- hasil pemotongan batas 4 jam/hari dan 18 jam/pekan untuk perhitungan
  -- rupiah. Kalau ditimpa, pemanggilan ulang membaca angka yang sudah terpotong
  -- sebagai angka mentah lalu memotongnya lagi bertingkat.

  return jsonb_build_object(
    'status', 'ok',
    'calculation_id', v_calc_id,
    'day_type', v_day_type,
    'minutes', v_cap,
    'hourly_rate', v_hourly,
    'total_multiplier', round(v_total_mult, 2),
    'amount', v_amount,
    'hours_detail', v_detail,
    'capped_from_minutes', v_minutes,
    'exceeds_daily_limit', v_minutes > v_rule.max_hours_per_day * 60 and v_day_type = 'workday',
    'exceeds_weekly_limit', v_exceeds_weekly
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- CUTI: pembatalan oleh pemohon
-- Status 'cancelled' ada di enum sejak awal, tetapi tanpa fungsi ini pengajuan
-- yang masih pending tidak bisa dibatalkan sendiri oleh karyawan.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_cancel_leave(p_request_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_req     public.leave_requests;
  v_me      uuid := app.current_employee_id();
  v_balance public.leave_balances;
begin
  select * into v_req from public.leave_requests where id = p_request_id for update;

  if v_req.id is null then
    raise exception 'Pengajuan tidak ditemukan.' using errcode = '45006';
  end if;

  if v_req.employee_id <> v_me then
    raise exception 'Hanya pemohon yang boleh membatalkan pengajuannya.' using errcode = '42501';
  end if;

  if v_req.status <> 'pending' then
    raise exception 'Pengajuan berstatus % tidak bisa dibatalkan.', v_req.status using errcode = '45009';
  end if;

  update public.leave_requests
     set status = 'cancelled',
         decided_at = now(),
         decision_note = coalesce(decision_note, 'Dibatalkan pemohon')
   where id = p_request_id;

  select * into v_balance
  from public.leave_balances
  where employee_id = v_req.employee_id
    and leave_type_id = v_req.leave_type_id
    and balance_year = v_req.balance_year
  for update;

  if v_balance.id is not null then
    update public.leave_balances
       set pending_days = greatest(pending_days - v_req.working_days, 0)
     where id = v_balance.id;

    insert into public.leave_ledger (
      company_id, employee_id, leave_type_id, leave_request_id,
      balance_year, entry_type, days, note, created_by
    ) values (
      v_req.company_id, v_req.employee_id, v_req.leave_type_id, v_req.id,
      v_req.balance_year, 'release', v_req.working_days, 'Dibatalkan pemohon', auth.uid()
    );
  end if;

  perform app.notify(
    v_req.company_id, 'user',
    (select user_id from public.employees where id = v_req.approver_id),
    'approval', 'Pengajuan cuti dibatalkan',
    format('Pengajuan cuti %s s.d. %s dibatalkan oleh pemohon.', v_req.start_date, v_req.end_date),
    'leave_requests', v_req.id
  );

  return jsonb_build_object(
    'status', 'ok',
    'leave_request_id', p_request_id,
    'state', 'cancelled',
    'remaining_days', (select remaining_days from public.leave_balances where id = v_balance.id)
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- KOREKSI ABSENSI oleh HR.
-- Pengganti policy UPDATE yang dihapus di 0011: koreksi tetap boleh, tetapi
-- lewat satu pintu yang mencatat siapa mengubah apa.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_correct_attendance_day(
  p_attendance_day_id   uuid,
  p_day_status          app.day_status default null,
  p_late_minutes        integer default null,
  p_early_leave_minutes integer default null,
  p_overtime_minutes    integer default null,
  p_note                text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_day public.attendance_days;
begin
  select * into v_day from public.attendance_days where id = p_attendance_day_id;

  if v_day.id is null then
    raise exception 'Data absensi tidak ditemukan.' using errcode = '45006';
  end if;

  if not (v_day.company_id = app.current_company_id() and app.can_manage_hr()) then
    raise exception 'Hanya HR perusahaan ini yang boleh mengoreksi absensi.' using errcode = '42501';
  end if;

  if v_day.is_closed then
    raise exception 'Absensi tanggal % sudah ditutup dan tidak boleh dikoreksi.', v_day.work_date
      using errcode = '45009';
  end if;

  update public.attendance_days
     set day_status = coalesce(p_day_status, day_status),
         late_minutes = coalesce(p_late_minutes, late_minutes),
         early_leave_minutes = coalesce(p_early_leave_minutes, early_leave_minutes),
         overtime_minutes = coalesce(p_overtime_minutes, overtime_minutes)
   where id = p_attendance_day_id;

  insert into public.audit_log (actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata)
  values (auth.uid(), app.is_superadmin(), v_day.company_id, 'attendance.correct', 'attendance_days',
          p_attendance_day_id::text,
          jsonb_build_object(
            'note', p_note,
            'before', jsonb_build_object(
              'day_status', v_day.day_status,
              'late_minutes', v_day.late_minutes,
              'early_leave_minutes', v_day.early_leave_minutes,
              'overtime_minutes', v_day.overtime_minutes),
            'after', jsonb_build_object(
              'day_status', p_day_status,
              'late_minutes', p_late_minutes,
              'early_leave_minutes', p_early_leave_minutes,
              'overtime_minutes', p_overtime_minutes)));

  return jsonb_build_object('status', 'ok', 'attendance_day_id', p_attendance_day_id);
end;
$$;

-- ----------------------------------------------------------------------------
-- KOREKSI SALDO CUTI oleh HR.
-- Dipakai untuk cuti bersama, penyesuaian masa kerja, atau koreksi salah input.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_adjust_leave_balance(
  p_employee_id   uuid,
  p_leave_type_id uuid,
  p_year          integer,
  p_delta_days    numeric,
  p_note          text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company uuid;
  v_balance public.leave_balances;
begin
  select company_id into v_company from public.employees where id = p_employee_id;

  if v_company is null then
    raise exception 'Karyawan tidak ditemukan.' using errcode = '45006';
  end if;

  if not (v_company = app.current_company_id() and app.can_manage_hr()) then
    raise exception 'Hanya HR perusahaan ini yang boleh menyesuaikan saldo cuti.' using errcode = '42501';
  end if;

  perform app.ensure_leave_balance(v_company, p_employee_id, p_leave_type_id, p_year);

  select * into v_balance
  from public.leave_balances
  where employee_id = p_employee_id and leave_type_id = p_leave_type_id and balance_year = p_year
  for update;

  if v_balance.remaining_days + p_delta_days < 0 then
    raise exception 'Penyesuaian akan membuat sisa cuti negatif (sisa saat ini % hari).',
      v_balance.remaining_days using errcode = '45007';
  end if;

  update public.leave_balances
     set adjustment_days = adjustment_days + p_delta_days
   where id = v_balance.id;

  insert into public.leave_ledger (
    company_id, employee_id, leave_type_id, balance_year, entry_type, days, note, created_by
  ) values (
    v_company, p_employee_id, p_leave_type_id, p_year, 'adjustment', p_delta_days,
    coalesce(p_note, 'Penyesuaian oleh HR'), auth.uid()
  );

  insert into public.audit_log (actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata)
  values (auth.uid(), app.is_superadmin(), v_company, 'leave.adjust', 'leave_balances', v_balance.id::text,
          jsonb_build_object('delta_days', p_delta_days, 'note', p_note));

  return jsonb_build_object(
    'status', 'ok',
    'leave_balance_id', v_balance.id,
    'remaining_days', (select remaining_days from public.leave_balances where id = v_balance.id)
  );
end;
$$;
