-- ============================================================================
-- 0020 - Jadwal shift per tanggal (penugasan karyawan)
-- ============================================================================
-- Sampai 0019, seorang karyawan hanya punya SATU jam kerja tetap
-- (employees.default_shift_id). Itu cukup untuk pola reguler, tetapi supervisor
-- perlu mengecualikan hari tertentu: pindah shift, libur, atau masuk di hari
-- yang biasanya libur.
--
-- Tabel public.shift_assignments sudah ada sejak 0004. Migration ini hanya
-- menambah jalan masuknya:
--   rpc_save_shift_assignment  -> isi / ubah shift satu karyawan pada satu tanggal
--   rpc_clear_shift_assignment -> hapus pengecualian, kembali ke jam kerja tetap
--
-- app.is_working_day (0003) sudah membaca tabel ini lebih dulu daripada pola
-- hari kerja shift, jadi absensi otomatis menghormati jadwal per tanggal.
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- rpc_save_shift_assignment
-- p_assignment: { employee_id, work_date (YYYY-MM-DD), shift_id?, is_day_off?, note? }
-- ----------------------------------------------------------------------------
create or replace function public.rpc_save_shift_assignment(p_assignment jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company     uuid := app.current_company_id();
  v_role        app.member_role := app.current_role();
  v_emp_text    text := btrim(coalesce(p_assignment ->> 'employee_id', ''));
  v_emp         public.employees%rowtype;
  v_date_text   text := btrim(coalesce(p_assignment ->> 'work_date', ''));
  v_date        date;
  v_off         boolean := coalesce(
                   nullif(btrim(coalesce(p_assignment ->> 'is_day_off', '')), '')::boolean, false);
  v_shift_text  text := btrim(coalesce(p_assignment ->> 'shift_id', ''));
  v_shift       public.shifts%rowtype;
  v_note        text := btrim(coalesce(p_assignment ->> 'note', ''));
  v_default     public.shifts%rowtype;
  v_row         public.shift_assignments%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or v_role not in ('supervisor', 'hr_admin', 'company_admin') then
    raise exception 'Hanya atasan, HR, atau admin yang boleh mengatur jadwal shift.'
      using errcode = '42501';
  end if;

  if v_emp_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'Karyawan tidak dikenal.' using errcode = '22023';
  end if;

  select * into v_emp
  from public.employees e
  where e.id = v_emp_text::uuid
    and e.company_id = v_company
    and e.is_active;

  if v_emp.id is null then
    raise exception 'Karyawan tidak ditemukan atau sudah tidak aktif.' using errcode = '45006';
  end if;

  if v_date_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise exception 'Tanggal belum benar.' using errcode = '22023';
  end if;

  v_date := v_date_text::date;

  -- Jendela penyuntingan: koreksi beberapa hari ke belakang, rencana setahun ke depan.
  if v_date < current_date - 30 or v_date > current_date + 366 then
    raise exception 'Tanggal di luar rentang yang bisa diatur.' using errcode = '22023';
  end if;

  if char_length(v_note) > 200 then
    raise exception 'Catatan terlalu panjang (maksimal 200 huruf).' using errcode = '22023';
  end if;

  if v_off then
    v_shift_text := '';
  end if;

  if v_shift_text <> '' then
    if v_shift_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'Jam kerja tidak dikenal.' using errcode = '22023';
    end if;

    select * into v_shift
    from public.shifts s
    where s.id = v_shift_text::uuid
      and s.company_id = v_company;

    if v_shift.id is null then
      raise exception 'Jam kerja tidak ditemukan di perusahaan ini.' using errcode = '45006';
    end if;

    if not v_shift.is_active then
      raise exception 'Jam kerja ini sudah nonaktif. Pilih yang masih aktif.'
        using errcode = '45009';
    end if;

    -- Cabang shift tidak boleh bertabrakan dengan cabang karyawan.
    if v_shift.branch_id is not null
       and v_emp.branch_id is not null
       and v_shift.branch_id <> v_emp.branch_id then
      raise exception 'Jam kerja ini hanya berlaku di cabang lain.' using errcode = '45009';
    end if;
  elsif not v_off then
    raise exception 'Pilih jam kerja atau tandai libur.' using errcode = '22023';
  end if;

  insert into public.shift_assignments (
    company_id, employee_id, work_date, shift_id, is_day_off, note, created_by
  ) values (
    v_company, v_emp.id, v_date, nullif(v_shift_text, '')::uuid, v_off,
    nullif(v_note, ''), auth.uid()
  )
  on conflict (employee_id, work_date) do update
    set shift_id   = excluded.shift_id,
        is_day_off = excluded.is_day_off,
        note       = excluded.note,
        created_by = excluded.created_by
  returning * into v_row;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), false, v_company, 'shift_assignment.save', 'shift_assignments',
    v_row.id::text,
    jsonb_build_object(
      'employee_id', v_emp.id,
      'work_date', v_date,
      'shift_id', v_row.shift_id,
      'is_day_off', v_row.is_day_off
    )
  );

  select * into v_default from public.shifts s where s.id = v_emp.default_shift_id;

  return jsonb_build_object(
    'status', 'ok',
    'reset', false,
    'assignment_id', v_row.id,
    'employee_id', v_emp.id,
    'employee_name', v_emp.full_name,
    'work_date', v_date,
    'shift_id', v_row.shift_id,
    'shift_name', v_shift.name,
    'is_day_off', v_row.is_day_off,
    'default_shift_id', v_emp.default_shift_id,
    'default_shift_name', v_default.name
  );
end;
$$;

comment on function public.rpc_save_shift_assignment(jsonb) is
  'Mengatur shift atau libur seorang karyawan pada satu tanggal. Bisa dipakai supervisor, HR, dan admin.';

-- ----------------------------------------------------------------------------
-- rpc_clear_shift_assignment
-- Menghapus pengecualian: karyawan kembali mengikuti jam kerja tetapnya.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_clear_shift_assignment(
  p_employee_id uuid,
  p_work_date   date
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company  uuid := app.current_company_id();
  v_role     app.member_role := app.current_role();
  v_emp      public.employees%rowtype;
  v_deleted  integer := 0;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if v_company is null or v_role not in ('supervisor', 'hr_admin', 'company_admin') then
    raise exception 'Hanya atasan, HR, atau admin yang boleh mengatur jadwal shift.'
      using errcode = '42501';
  end if;

  select * into v_emp
  from public.employees e
  where e.id = p_employee_id and e.company_id = v_company and e.is_active;

  if v_emp.id is null then
    raise exception 'Karyawan tidak ditemukan atau sudah tidak aktif.' using errcode = '45006';
  end if;

  delete from public.shift_assignments sa
   where sa.employee_id = v_emp.id
     and sa.work_date = p_work_date;
  get diagnostics v_deleted = row_count;

  if v_deleted > 0 then
    insert into public.audit_log (
      actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
    ) values (
      auth.uid(), false, v_company, 'shift_assignment.clear', 'shift_assignments',
      v_emp.id::text,
      jsonb_build_object('employee_id', v_emp.id, 'work_date', p_work_date)
    );
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'reset', true,
    'employee_id', v_emp.id,
    'employee_name', v_emp.full_name,
    'work_date', p_work_date,
    'deleted', v_deleted
  );
end;
$$;

comment on function public.rpc_clear_shift_assignment(uuid, date) is
  'Menghapus jadwal khusus satu tanggal; karyawan kembali memakai jam kerja tetapnya.';

-- ----------------------------------------------------------------------------
-- Batasi eksekusi
-- ----------------------------------------------------------------------------
revoke execute on function public.rpc_save_shift_assignment(jsonb) from public, anon;
revoke execute on function public.rpc_clear_shift_assignment(uuid, date) from public, anon;

grant execute on function public.rpc_save_shift_assignment(jsonb) to authenticated, service_role;
grant execute on function public.rpc_clear_shift_assignment(uuid, date) to authenticated, service_role;
