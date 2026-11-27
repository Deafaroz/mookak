-- ============================================================================
-- 0008 - Payroll: periode dan item yang dibekukan
-- ============================================================================
-- payroll_items menyimpan angka hasil akhir. Setelah periode dikunci (locked),
-- tidak boleh dihitung ulang, supaya slip gaji lama tidak berubah saat
-- kebijakan kehadiran diperbarui.
-- ----------------------------------------------------------------------------

create table public.payroll_periods (
  id           uuid primary key default gen_random_uuid(),
  company_id   uuid not null references public.companies(id) on delete cascade,
  period_start date not null,
  period_end   date not null,
  status       text not null default 'draft'
               check (status in ('draft', 'locked', 'paid')),
  locked_at    timestamptz,
  locked_by    uuid references auth.users(id),
  created_by   uuid references auth.users(id),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (period_end >= period_start)
);

create trigger trg_payroll_periods_updated
  before update on public.payroll_periods
  for each row execute function app.set_updated_at();

-- ----------------------------------------------------------------------------

create table public.payroll_items (
  id                    uuid primary key default gen_random_uuid(),
  company_id            uuid not null references public.companies(id) on delete cascade,
  period_id             uuid not null references public.payroll_periods(id) on delete cascade,
  employee_id           uuid not null references public.employees(id) on delete cascade,
  compensation_id       uuid references public.employee_compensations(id) on delete set null,
  base_salary           numeric(14, 2) not null default 0,
  fixed_allowance       numeric(14, 2) not null default 0,
  overtime_amount       numeric(14, 2) not null default 0,
  attendance_deduction  numeric(14, 2) not null default 0,
  leave_deduction       numeric(14, 2) not null default 0,
  other_earnings        numeric(14, 2) not null default 0,
  other_deductions      numeric(14, 2) not null default 0,
  -- gross dan net dihitung database, bukan diisi manual, supaya tidak pernah
  -- berbeda dari komponennya.
  gross_amount          numeric(14, 2) generated always as (
                          base_salary + fixed_allowance + overtime_amount + other_earnings
                        ) stored,
  net_amount            numeric(14, 2) generated always as (
                          base_salary + fixed_allowance + overtime_amount + other_earnings
                          - attendance_deduction - leave_deduction - other_deductions
                        ) stored,
  currency              text not null default 'IDR',
  detail                jsonb not null default '{}'::jsonb,
  created_at            timestamptz not null default now(),
  unique (period_id, employee_id)
);

comment on column public.payroll_items.detail is
  'Rincian per hari: menit telat, potongan, dasar perhitungan, dan versi kebijakan yang dipakai.';

create index idx_payroll_items_employee on public.payroll_items (employee_id);

-- ----------------------------------------------------------------------------
-- Periode gaji tidak boleh tumpang tindih. Dengan unique (period_start,
-- period_end) saja, "1-31 Nov" dan "15 Nov-15 Des" sama-sama sah, sehingga
-- karyawan bisa digaji dua kali untuk 15-30 November.
-- ----------------------------------------------------------------------------
create or replace function app.guard_payroll_period_overlap()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_start date;
  v_end   date;
begin
  -- Kunci per perusahaan supaya dua permintaan bersamaan tidak lolos bersama.
  perform pg_advisory_xact_lock(hashtext(new.company_id::text));

  select p.period_start, p.period_end into v_start, v_end
  from public.payroll_periods p
  where p.company_id = new.company_id
    and p.id is distinct from new.id
    and daterange(p.period_start, p.period_end, '[]')
        && daterange(new.period_start, new.period_end, '[]')
  limit 1;

  if found then
    raise exception 'Periode gaji % s.d. % tumpang tindih dengan periode % s.d. % yang sudah ada.',
      new.period_start, new.period_end, v_start, v_end using errcode = '45009';
  end if;

  return new;
end;
$$;

comment on function app.guard_payroll_period_overlap is
  'Menolak periode gaji yang bertumpang tindih, sehingga karyawan tidak digaji dua kali untuk tanggal yang sama.';

create trigger trg_payroll_periods_overlap
  before insert or update of period_start, period_end on public.payroll_periods
  for each row execute function app.guard_payroll_period_overlap();

-- ----------------------------------------------------------------------------
-- Periode yang sudah dikunci tidak boleh diubah, dan item gaji di dalamnya
-- tidak boleh ditambah/diubah/dihapus. Ini yang melindungi slip gaji lama.
-- ----------------------------------------------------------------------------
create or replace function app.guard_locked_payroll_period()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'DELETE' then
    if old.status in ('locked', 'paid') then
      raise exception 'Periode gaji % sudah dikunci dan tidak boleh dihapus.', old.period_start
        using errcode = '45009';
    end if;
    return old;
  end if;

  -- Tanggal periode yang sudah dikunci/dibayar tidak boleh bergeser.
  if old.status in ('locked', 'paid')
     and (new.period_start <> old.period_start or new.period_end <> old.period_end) then
    raise exception 'Tanggal periode gaji % sudah dikunci.', old.period_start using errcode = '45009';
  end if;

  -- locked -> paid adalah satu-satunya perubahan status yang diizinkan.
  -- locked -> draft berarti membuka kembali slip yang sudah dibagikan.
  if old.status = 'locked' and new.status not in ('locked', 'paid') then
    raise exception 'Periode gaji % sudah dikunci dan tidak bisa dibuka kembali.', old.period_start
      using errcode = '45009';
  end if;

  if old.status = 'paid' and new.status <> 'paid' then
    raise exception 'Periode gaji % sudah dibayar dan tidak bisa diubah.', old.period_start
      using errcode = '45009';
  end if;

  return new;
end;
$$;

create trigger trg_payroll_periods_guard
  before update or delete on public.payroll_periods
  for each row execute function app.guard_locked_payroll_period();

create or replace function app.guard_locked_payroll_item()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_status text;
begin
  select p.status into v_status
  from public.payroll_periods p
  where p.id = coalesce(new.period_id, old.period_id);

  if v_status in ('locked', 'paid') then
    raise exception 'Item gaji pada periode yang sudah dikunci tidak boleh diubah.'
      using errcode = '45009';
  end if;

  return coalesce(new, old);
end;
$$;

create trigger trg_payroll_items_guard
  before insert or update or delete on public.payroll_items
  for each row execute function app.guard_locked_payroll_item();

-- ============================================================================
-- RPC penggajian
-- ============================================================================
-- Sejak 0011 mencabut policy tulis payroll_periods/payroll_items, angka gaji
-- HANYA bisa lahir dari fungsi di bawah ini. Alasannya: payroll adalah uang.
-- Kalau HR bisa INSERT/UPDATE langsung, siapa pun yang memegang token HR bisa
-- menulis gaji tanpa lewat perhitungan, tanpa audit, dan tanpa memeriksa status
-- periode. SELECT tetap dibuka (HR melihat semua, karyawan hanya miliknya).
-- ----------------------------------------------------------------------------

-- Hitung gaji satu periode. Fungsi ini sekaligus membuat periodenya bila belum
-- ada, karena policy INSERT sudah dicabut.
--
-- Komponen:
--   gaji pokok + tunjangan tetap  <- employee_compensations yang berlaku
--   lembur                       <- overtime_calculations (sudah dibatasi UU)
--   potongan kehadiran           <- attendance_policies per tanggal kerja
--   potongan cuti tidak berbayar <- leave_types.is_paid = false
-- Gross/net TIDAK diisi: keduanya kolom generated (lihat definisi tabel).
create or replace function public.rpc_generate_payroll(
  p_period_start date,
  p_period_end   date
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_company     uuid := app.current_company_id();
  v_period      public.payroll_periods%rowtype;
  v_emp         record;
  v_currency    text;
  v_base        numeric(14, 2);
  v_allowance   numeric(14, 2);
  v_monthly     numeric(14, 2);
  v_daily       numeric(14, 2);
  v_overtime    numeric(14, 2);
  v_ot_count    integer;
  v_att_ded     numeric(14, 2);
  v_late_min   integer;
  v_absent_days integer;
  v_days        integer;
  v_leave_ded   numeric(14, 2);
  v_leave_days  numeric(12, 2);
  v_items       integer := 0;
  v_no_comp     integer := 0;
  v_gross       numeric(14, 2) := 0;
  v_net         numeric(14, 2) := 0;
begin
  if v_company is null or not app.can_manage_hr() then
    raise exception 'Hanya HR perusahaan ini yang boleh menghitung gaji.' using errcode = '42501';
  end if;

  if p_period_start is null or p_period_end is null or p_period_end < p_period_start then
    raise exception 'Rentang periode gaji tidak valid.' using errcode = '22023';
  end if;

  -- Kunci per perusahaan supaya dua HR yang menekan "Hitung" bersamaan tidak
  -- membuat dua periode yang tumpang tindih.
  perform pg_advisory_xact_lock(hashtext(v_company::text));

  select * into v_period
  from public.payroll_periods p
  where p.company_id = v_company
    and p.period_start = p_period_start
    and p.period_end = p_period_end;

  if found then
    if v_period.status in ('locked', 'paid') then
      raise exception 'Periode % s.d. % sudah dikunci. Slip yang sudah dibagikan tidak dihitung ulang.',
        v_period.period_start, v_period.period_end using errcode = '45009';
    end if;

    -- Tunggu HR lain yang sedang menghitung periode yang sama.
    select * into v_period from public.payroll_periods p where p.id = v_period.id for update;
  else
    insert into public.payroll_periods (company_id, period_start, period_end, status, created_by)
    values (v_company, p_period_start, p_period_end, 'draft', auth.uid())
    returning * into v_period;
  end if;

  -- Hitung ulang draf: buang hasil sebelumnya supaya tidak berganda.
  delete from public.payroll_items where period_id = v_period.id;

  select c.currency into v_currency from public.companies c where c.id = v_company;

  for v_emp in
    select e.id as employee_id,
           ec.id as compensation_id,
           coalesce(ec.base_salary, 0)     as base_salary,
           coalesce(ec.fixed_allowance, 0) as fixed_allowance,
           coalesce(ec.monthly_wage, 0)    as monthly_wage
    from public.employees e
    left join lateral (
      select c.* from public.employee_compensations c
      where c.employee_id = e.id
        and c.effective_from <= v_period.period_end
        and (c.effective_to is null or c.effective_to >= v_period.period_start)
      order by c.effective_from desc
      limit 1
    ) ec on true
    where e.company_id = v_company
      and e.is_active
      and e.joined_at <= v_period.period_end
      and (e.resigned_at is null or e.resigned_at >= v_period.period_start)
    order by e.employee_no nulls last, e.id
  loop
    v_base      := round(coalesce(v_emp.base_salary, 0), 2);
    v_allowance := round(coalesce(v_emp.fixed_allowance, 0), 2);
    v_monthly   := round(coalesce(v_emp.monthly_wage, 0), 2);
    v_daily     := round(v_monthly / 30.0, 2);

    if v_emp.compensation_id is null then
      v_no_comp := v_no_comp + 1;
    end if;

    -- ---- lembur: hanya hasil hitung yang sudah dibekukan ----
    select coalesce(sum(oc.amount), 0), count(*)
      into v_overtime, v_ot_count
    from public.overtime_calculations oc
    where oc.employee_id = v_emp.employee_id
      and oc.work_date between v_period.period_start and v_period.period_end;

    -- ---- potongan kehadiran ----
    -- Dasar: kebijakan yang berlaku pada tiap tanggal (berversi), bukan
    -- kebijakan terbaru, supaya periode lama tetap konsisten.
    -- Telat/izin pulang lebih awal dipotong per menit, tetapi dibatasi
    -- late_penalty_cap_percent dari upah sehari. Hari absen dipotong penuh
    -- sesuai absent_penalty_daily_multiplier.
    select coalesce(sum(y.ded), 0), coalesce(sum(y.late_minutes), 0)::int,
           count(*) filter (where y.is_absent),
           count(*)
      into v_att_ded, v_late_min, v_absent_days, v_days
    from (
      select x.late_minutes, x.is_absent,
             round(
               least(
                 coalesce(x.late_minutes, 0) * coalesce(x.late_penalty_per_minute, 0)
                 + coalesce(x.early_leave_minutes, 0) * coalesce(x.early_leave_penalty_per_minute, 0),
                 v_daily * coalesce(x.late_penalty_cap_percent, 100) / 100.0
               )
               + case when x.is_absent
                      then coalesce(x.absent_penalty_daily_multiplier, 1) * v_daily
                      else 0 end,
             2) as ded
      from (
        select ad.late_minutes,
               ad.early_leave_minutes,
               ap.late_penalty_per_minute,
               ap.early_leave_penalty_per_minute,
               ap.late_penalty_cap_percent,
               ap.absent_penalty_daily_multiplier,
               (ad.day_status = 'absent'
                or (ad.day_status not in ('on_leave', 'sick', 'permit', 'holiday', 'day_off')
                    and ad.first_check_in_at is null
                    and ad.leave_request_id is null
                    and coalesce(ap.missing_punch_counts_as_absent, true)
                    and app.is_working_day(ad.company_id, ad.employee_id, ad.work_date))) as is_absent
        from public.attendance_days ad
        left join lateral (
          select p.* from public.attendance_policies p
          where p.company_id = ad.company_id
            and p.effective_from <= ad.work_date
            and (p.effective_to is null or p.effective_to >= ad.work_date)
          order by p.effective_from desc
          limit 1
        ) ap on true
        where ad.employee_id = v_emp.employee_id
          and ad.work_date between v_period.period_start and v_period.period_end
      ) x
    ) y;

    -- ---- potongan cuti tidak berbayar ----
    -- Dihitung per hari kalender yang beririsan dengan periode, sebesar upah
    -- sehari. Cuti berbayar tidak memotong apa pun.
    select coalesce(sum(round(overlap_days * v_daily, 2)), 0),
           coalesce(sum(overlap_days), 0)
      into v_leave_ded, v_leave_days
    from (
      select (least(lr.end_date, v_period.period_end)
              - greatest(lr.start_date, v_period.period_start) + 1) as overlap_days
      from public.leave_requests lr
      join public.leave_types lt on lt.id = lr.leave_type_id
      where lr.employee_id = v_emp.employee_id
        and lr.status = 'approved'
        and not lt.is_paid
        and lr.start_date <= v_period.period_end
        and lr.end_date >= v_period.period_start
    ) lv;

    insert into public.payroll_items (
      company_id, period_id, employee_id, compensation_id,
      base_salary, fixed_allowance, overtime_amount,
      attendance_deduction, leave_deduction, currency, detail
    ) values (
      v_company, v_period.id, v_emp.employee_id, v_emp.compensation_id,
      v_base, v_allowance, round(coalesce(v_overtime, 0), 2),
      v_att_ded, v_leave_ded, coalesce(v_currency, 'IDR'),
      jsonb_build_object(
        'period_start', v_period.period_start,
        'period_end', v_period.period_end,
        'monthly_wage', v_monthly,
        'daily_wage', v_daily,
        'attendance', jsonb_build_object(
          'days_recorded', v_days,
          'late_minutes', v_late_min,
          'absent_days', v_absent_days,
          'deduction', v_att_ded
        ),
        'overtime', jsonb_build_object(
          'calculations', v_ot_count,
          'amount', round(coalesce(v_overtime, 0), 2)
        ),
        'unpaid_leave', jsonb_build_object(
          'days', v_leave_days,
          'deduction', v_leave_ded
        ),
        'note', case when v_emp.compensation_id is null
                     then 'Kompensasi belum diisi; gaji pokok 0.' end
      )
    );

    v_items := v_items + 1;
    v_gross := v_gross + v_base + v_allowance + round(coalesce(v_overtime, 0), 2);
    v_net   := v_net + v_base + v_allowance + round(coalesce(v_overtime, 0), 2)
                      - v_att_ded - v_leave_ded;
  end loop;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), app.is_superadmin(), v_company, 'payroll.generate', 'payroll_periods',
    v_period.id::text,
    jsonb_build_object('items', v_items, 'period_start', v_period.period_start,
                       'period_end', v_period.period_end)
  );

  return jsonb_build_object(
    'status', 'ok',
    'period_id', v_period.id,
    'period_start', v_period.period_start,
    'period_end', v_period.period_end,
    'items', v_items,
    'employees_without_compensation', v_no_comp,
    'total_gross', round(v_gross, 2),
    'total_net', round(v_net, 2)
  );
end;
$$;

comment on function public.rpc_generate_payroll is
  'Menghitung gaji satu periode (pokok, tunjangan, lembur, potongan kehadiran & cuti tak berbayar) dan menulis payroll_items. Satu-satunya jalan menulis payroll.';

-- ----------------------------------------------------------------------------
-- Kunci / tandai lunas. Dulu ini dilakukan lewat policy UPDATE; sekarang
-- policy itu dicabut, jadi perubahan status harus lewat sini agar tanggal
-- kunci dan jejak audit selalu tercatat.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_set_payroll_period_status(
  p_period_id uuid,
  p_status    text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_period public.payroll_periods%rowtype;
begin
  select * into v_period
  from public.payroll_periods p
  where p.id = p_period_id
  for update;

  if not found then
    raise exception 'Periode gaji tidak ditemukan.' using errcode = '45006';
  end if;

  if not (v_period.company_id = app.current_company_id() and app.can_manage_hr()) then
    raise exception 'Hanya HR perusahaan ini yang boleh mengubah status periode gaji.'
      using errcode = '42501';
  end if;

  if p_status not in ('locked', 'paid') then
    raise exception 'Status periode hanya bisa diubah ke locked atau paid.' using errcode = '22023';
  end if;

  if p_status = 'locked' and v_period.status <> 'draft' then
    raise exception 'Periode % s.d. % berstatus %, bukan draft.',
      v_period.period_start, v_period.period_end, v_period.status using errcode = '45009';
  end if;

  if p_status = 'paid' and v_period.status <> 'locked' then
    raise exception 'Kunci periode dulu sebelum menandainya sudah dibayar.' using errcode = '45009';
  end if;

  if p_status = 'locked'
     and not exists (select 1 from public.payroll_items where period_id = p_period_id) then
    raise exception 'Periode belum dihitung. Jalankan rpc_generate_payroll lebih dulu.'
      using errcode = '45009';
  end if;

  update public.payroll_periods
     set status    = p_status,
         locked_at = case when p_status = 'locked' then now() else locked_at end,
         locked_by = case when p_status = 'locked' then auth.uid() else locked_by end
   where id = p_period_id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), app.is_superadmin(), v_period.company_id, 'payroll.' || p_status,
    'payroll_periods', p_period_id::text,
    jsonb_build_object('from', v_period.status, 'to', p_status)
  );

  return jsonb_build_object('status', 'ok', 'period_id', p_period_id, 'period_status', p_status);
end;
$$;

-- ----------------------------------------------------------------------------
-- Hapus draf periode. Periode terkunci/dibayar ditolak trigger, jadi fungsi
-- ini hanya berguna untuk membatalkan hitungan yang salah.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_delete_payroll_period(p_period_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_period public.payroll_periods%rowtype;
begin
  select * into v_period
  from public.payroll_periods p
  where p.id = p_period_id
  for update;

  if not found then
    raise exception 'Periode gaji tidak ditemukan.' using errcode = '45006';
  end if;

  if not (v_period.company_id = app.current_company_id() and app.can_manage_hr()) then
    raise exception 'Hanya HR perusahaan ini yang boleh menghapus draf periode gaji.'
      using errcode = '42501';
  end if;

  if v_period.status <> 'draft' then
    raise exception 'Periode % s.d. % sudah %; hanya draf yang boleh dihapus.',
      v_period.period_start, v_period.period_end, v_period.status using errcode = '45009';
  end if;

  delete from public.payroll_items where period_id = p_period_id;
  delete from public.payroll_periods where id = p_period_id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), app.is_superadmin(), v_period.company_id, 'payroll.delete', 'payroll_periods',
    p_period_id::text,
    jsonb_build_object('period_start', v_period.period_start, 'period_end', v_period.period_end)
  );

  return jsonb_build_object('status', 'ok', 'deleted_period_id', p_period_id);
end;
$$;
