-- ----------------------------------------------------------------------------
-- 0025_record_attendance_day.sql
--
-- Koreksi absensi oleh HR untuk satu karyawan pada satu tanggal.
--
-- Latar belakang: rpc_correct_attendance_day (0012) hanya bisa MENGUBAH baris
-- attendance_days yang sudah ada. Baris itu baru dibuat saat karyawan absen,
-- sehingga hari di mana karyawan sama sekali tidak absen (lupa, HP mati,
-- cuti yang belum diajukan) tidak punya baris dan tidak bisa dikoreksi.
--
-- Fungsi ini menutup celah tersebut:
--   * baris sudah ada  -> diubah (status + hitungan menit)
--   * baris belum ada  -> dibuat baru
-- Keduanya mencatat audit_log, sehingga koreksi tetap bisa ditelusuri.
--
-- Yang TIDAK diubah: attendance_events (bukti punch mentah) dan jam masuk/
-- pulang asli. Jejak bukti absensi tetap permanen sesuai keputusan desain;
-- yang dikoreksi adalah status hari dan hitungan menitnya.
-- ----------------------------------------------------------------------------

create or replace function public.rpc_record_attendance_day(
  p_employee_id         uuid,
  p_work_date           date,
  p_day_status          app.day_status,
  p_late_minutes        integer default 0,
  p_early_leave_minutes integer default 0,
  p_overtime_minutes    integer default 0,
  p_note                text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp      public.employees;
  v_day      public.attendance_days;
  v_shift_id uuid;
  v_created  boolean := false;
begin
  if p_employee_id is null or p_work_date is null or p_day_status is null then
    raise exception 'Karyawan, tanggal, dan status wajib diisi.' using errcode = '22023';
  end if;

  select * into v_emp from public.employees where id = p_employee_id;

  if v_emp.id is null then
    raise exception 'Karyawan tidak ditemukan.' using errcode = '45006';
  end if;

  if not (v_emp.company_id = app.current_company_id() and app.can_manage_hr()) then
    raise exception 'Hanya HR perusahaan ini yang boleh mengoreksi absensi.' using errcode = '42501';
  end if;

  if p_work_date > current_date then
    raise exception 'Tanggal absensi tidak boleh di masa depan.' using errcode = '22023';
  end if;

  if coalesce(p_late_minutes, 0) < 0
     or coalesce(p_early_leave_minutes, 0) < 0
     or coalesce(p_overtime_minutes, 0) < 0 then
    raise exception 'Hitungan menit tidak boleh negatif.' using errcode = '22023';
  end if;

  select * into v_day
  from public.attendance_days
  where employee_id = p_employee_id and work_date = p_work_date;

  if v_day.id is not null then
    if v_day.is_closed then
      raise exception 'Absensi tanggal % sudah ditutup dan tidak boleh dikoreksi.', v_day.work_date
        using errcode = '45009';
    end if;

    update public.attendance_days
       set day_status = p_day_status,
           late_minutes = coalesce(p_late_minutes, 0),
           early_leave_minutes = coalesce(p_early_leave_minutes, 0),
           overtime_minutes = coalesce(p_overtime_minutes, 0)
     where id = v_day.id;

    insert into public.audit_log
      (actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata)
    values
      (auth.uid(), app.is_superadmin(), v_emp.company_id, 'attendance.correct',
       'attendance_days', v_day.id::text,
       jsonb_build_object(
         'note', p_note,
         'work_date', p_work_date,
         'employee_id', p_employee_id,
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
  else
    -- Jam kerja karyawan dipakai sebagai rujukan, bila masih aktif.
    select s.id into v_shift_id
    from public.shifts s
    where s.company_id = v_emp.company_id
      and s.id = v_emp.default_shift_id
      and s.is_active;

    insert into public.attendance_days
      (company_id, employee_id, branch_id, work_date, shift_id, day_status,
       late_minutes, early_leave_minutes, overtime_minutes)
    values
      (v_emp.company_id, v_emp.id, v_emp.branch_id, p_work_date, v_shift_id, p_day_status,
       coalesce(p_late_minutes, 0), coalesce(p_early_leave_minutes, 0), coalesce(p_overtime_minutes, 0))
    returning * into v_day;

    v_created := true;

    insert into public.audit_log
      (actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata)
    values
      (auth.uid(), app.is_superadmin(), v_emp.company_id, 'attendance.create',
       'attendance_days', v_day.id::text,
       jsonb_build_object(
         'note', p_note,
         'work_date', p_work_date,
         'employee_id', p_employee_id,
         'after', jsonb_build_object(
           'day_status', p_day_status,
           'late_minutes', p_late_minutes,
           'early_leave_minutes', p_early_leave_minutes,
           'overtime_minutes', p_overtime_minutes)));
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'attendance_day_id', v_day.id,
    'work_date', p_work_date,
    'created', v_created,
    'day_status', (select day_status from public.attendance_days where id = v_day.id)
  );
end;
$$;

grant execute on function public.rpc_record_attendance_day(
  uuid, date, app.day_status, integer, integer, integer, text
) to authenticated, service_role;
