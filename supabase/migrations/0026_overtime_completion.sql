-- ----------------------------------------------------------------------------
-- 0026_overtime_completion.sql
--
-- Menyelesaikan pengajuan lembur yang sudah disetujui.
--
-- Latar belakang: rpc_decide_overtime (0012) hanya mengubah status pengajuan.
-- Menit lembur yang benar-benar terjadi baru tercatat di attendance_days saat
-- karyawan absen pulang, dan upahnya baru dihitung oleh rpc_compute_overtime.
-- Tanpa langkah penghubung, pengajuan yang disetujui tidak pernah menjadi
-- menit di rekap maupun rupiah di laporan gaji.
--
-- Fungsi ini:
--   * memastikan pengajuan sudah disetujui (dan tanggalnya sudah lewat),
--   * mencatat menit lembur aktual di attendance_days (membuat baris harinya
--     bila karyawan belum punya catatan pada tanggal itu),
--   * menandai pengajuan selesai beserta actual_minutes,
--   * memanggil rpc_compute_overtime supaya upahnya dibekukan di
--     overtime_calculations dan ikut terjumlah di payroll,
--   * menautkan hasil hitung ke pengajuan (overtime_request_id).
-- ----------------------------------------------------------------------------

create or replace function public.rpc_complete_overtime(
  p_request_id     uuid,
  p_actual_minutes integer
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_req      public.overtime_requests;
  v_emp      public.employees;
  v_day      public.attendance_days;
  v_me       uuid := app.current_employee_id();
  v_shift_id uuid;
  v_calc     jsonb;
begin
  if p_actual_minutes is null or p_actual_minutes < 1 or p_actual_minutes > 1440 then
    raise exception 'Menit lembur tidak wajar.' using errcode = '22023';
  end if;

  select * into v_req from public.overtime_requests where id = p_request_id for update;

  if v_req.id is null then
    raise exception 'Pengajuan lembur tidak ditemukan.' using errcode = '45006';
  end if;

  if v_req.status <> 'approved' then
    raise exception 'Hanya pengajuan lembur yang sudah disetujui yang bisa diselesaikan.' using errcode = '45009';
  end if;

  if not (v_req.approver_id = v_me
          or (v_req.company_id = app.current_company_id() and app.can_manage_hr())) then
    raise exception 'Hanya atasan terkait atau HR yang boleh menyelesaikan lembur.' using errcode = '42501';
  end if;

  if v_req.work_date > current_date then
    raise exception 'Lembur tanggal % belum terjadi.', v_req.work_date using errcode = '22023';
  end if;

  select * into v_emp from public.employees where id = v_req.employee_id;

  select * into v_day
  from public.attendance_days
  where employee_id = v_req.employee_id and work_date = v_req.work_date;

  if v_day.id is not null and v_day.is_closed then
    raise exception 'Absensi tanggal % sudah ditutup dan tidak boleh diubah.', v_req.work_date
      using errcode = '45009';
  end if;

  if v_day.id is null then
    -- Karyawan belum punya catatan hari itu (misalnya lupa absen pulang).
    select s.id into v_shift_id
    from public.shifts s
    where s.company_id = v_emp.company_id
      and s.id = v_emp.default_shift_id
      and s.is_active;

    insert into public.attendance_days
      (company_id, employee_id, branch_id, work_date, shift_id, day_status, overtime_minutes)
    values
      (v_emp.company_id, v_emp.id, v_emp.branch_id, v_req.work_date, v_shift_id, 'present', p_actual_minutes)
    returning * into v_day;
  else
    -- Menit dari punch pulang tidak dikurangi; yang lebih besar yang dipakai.
    update public.attendance_days
       set overtime_minutes = greatest(coalesce(overtime_minutes, 0), p_actual_minutes)
     where id = v_day.id
    returning * into v_day;
  end if;

  update public.overtime_requests
     set status = 'completed',
         actual_minutes = p_actual_minutes
   where id = p_request_id;

  v_calc := public.rpc_compute_overtime(v_day.id);

  -- rpc_compute_overtime menyimpan hasil tanpa tautan pengajuan; tautkan
  -- supaya slip dan laporan bisa menunjukkan pengajuan mana yang dibayar.
  update public.overtime_calculations
     set overtime_request_id = p_request_id
   where attendance_day_id = v_day.id and overtime_request_id is null;

  insert into public.audit_log
    (actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata)
  values
    (auth.uid(), app.is_superadmin(), v_req.company_id, 'overtime.complete',
     'overtime_requests', p_request_id::text,
     jsonb_build_object(
       'work_date', v_req.work_date,
       'employee_id', v_req.employee_id,
       'planned_minutes', v_req.planned_minutes,
       'actual_minutes', p_actual_minutes,
       'attendance_day_id', v_day.id,
       'amount', v_calc -> 'amount'));

  return jsonb_build_object(
    'status', 'ok',
    'overtime_request_id', p_request_id,
    'attendance_day_id', v_day.id,
    'minutes', v_day.overtime_minutes,
    'calculation', v_calc
  );
end;
$$;

comment on function public.rpc_complete_overtime(uuid, integer) is
  'Menyelesaikan lembur yang disetujui: catat menit aktual di attendance_days lalu hitung upahnya di overtime_calculations.';

revoke execute on function public.rpc_complete_overtime(uuid, integer) from public, anon;
grant execute on function public.rpc_complete_overtime(uuid, integer) to authenticated, service_role;
