-- ============================================================================
-- 0013 - RPC penagihan, inbox, dan panel platform
-- ============================================================================
-- Model tagihan: per karyawan per bulan (PEPM), minimum seat, seat gratis,
-- diskon periode, dan invoice diterbitkan di muka untuk satu periode.
-- Jumlah karyawan dibekukan saat invoice dibuat.
-- ----------------------------------------------------------------------------

create or replace function public.rpc_generate_invoice(
  p_company_id   uuid,
  p_period_start date,
  p_period_end   date
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_sub        public.subscriptions;
  v_plan       public.plans;
  v_settings   public.platform_settings;
  v_seats      integer;
  v_billable   integer;
  v_discount   numeric(5, 2);
  v_subtotal   numeric(14, 2);
  v_disc_amt   numeric(14, 2);
  v_tax_amt    numeric(14, 2);
  v_total      numeric(14, 2);
  v_number     text;
  v_id         uuid;
begin
  if not app.is_superadmin() then
    raise exception 'Hanya superadmin platform yang boleh menerbitkan invoice.' using errcode = '42501';
  end if;

  if p_period_end < p_period_start then
    raise exception 'Periode invoice tidak valid.' using errcode = '22023';
  end if;

  select * into v_sub
  from public.subscriptions s
  where s.company_id = p_company_id and s.status in ('trial', 'active', 'past_due')
  order by s.created_at desc
  limit 1;

  if v_sub.id is null then
    raise exception 'Langganan aktif untuk perusahaan ini tidak ditemukan.' using errcode = '45011';
  end if;

  select * into v_plan from public.plans where id = v_sub.plan_id;
  select * into v_settings from public.platform_settings limit 1;

  -- snapshot jumlah karyawan aktif
  select count(*) into v_seats
  from public.employees e
  where e.company_id = p_company_id
    and e.is_active
    and e.employment_status <> 'resigned';

  -- minimum seat dan seat gratis
  v_billable := greatest(greatest(v_seats, coalesce(v_plan.min_seats, 0)) - coalesce(v_plan.free_seats, 0), 0);

  -- Diskon TIDAK ditumpuk: yang dipakai adalah yang terbesar antara diskon
  -- hasil negosiasi dan diskon komitmen periode. Jadi tenant dengan
  -- negosiasi 10% + tahunan 5% tetap mendapat 10%, bukan 15%.
  v_discount := greatest(
    coalesce(v_sub.discount_percent, 0),
    case v_sub.billing_cycle
      when 'annual' then 5
      when 'semiannual' then 3
      else 0
    end
  );

  v_subtotal := round(v_billable * v_sub.price_per_employee, 2);
  v_disc_amt := round(v_subtotal * v_discount / 100.0, 2);
  v_tax_amt  := round((v_subtotal - v_disc_amt) * coalesce(v_settings.tax_percent, 11) / 100.0, 2);
  v_total    := v_subtotal - v_disc_amt + v_tax_amt;

  v_number := coalesce(v_settings.invoice_prefix, 'INV')
              || '/' || to_char(p_period_end, 'YYYY')
              || '/' || lpad(nextval('public.invoice_number_seq')::text, 4, '0');

  insert into public.invoices (
    invoice_number, company_id, subscription_id,
    period_start, period_end, seats, billable_seats,
    unit_price, subtotal, discount_percent, discount_amount,
    tax_percent, tax_amount, total, currency, status, due_at, created_by
  ) values (
    v_number, p_company_id, v_sub.id,
    p_period_start, p_period_end, v_seats, v_billable,
    v_sub.price_per_employee, v_subtotal, v_discount, v_disc_amt,
    coalesce(v_settings.tax_percent, 11), v_tax_amt, v_total,
    coalesce(v_settings.default_currency, 'IDR'), 'draft',
    (current_date + coalesce(v_settings.invoice_due_days, 14)), auth.uid()
  ) returning id into v_id;

  insert into public.invoice_items (invoice_id, description, quantity, unit_price, amount, sort_order)
  values (v_id,
          format('Langganan %s - %s karyawan x %s', coalesce(v_plan.name, 'Paket'), v_billable,
                 to_char(v_sub.price_per_employee, 'FM999,999,999')),
          v_billable, v_sub.price_per_employee, v_subtotal, 1);

  if v_disc_amt > 0 then
    insert into public.invoice_items (invoice_id, description, quantity, unit_price, amount, sort_order)
    values (v_id, format('Diskon periode %s%%', v_discount), 1, -v_disc_amt, -v_disc_amt, 2);
  end if;

  update public.subscriptions
     set seats = v_seats,
         current_period_start = p_period_start,
         current_period_end = p_period_end
   where id = v_sub.id;

  return jsonb_build_object(
    'status', 'ok',
    'invoice_id', v_id,
    'invoice_number', v_number,
    'seats', v_seats,
    'billable_seats', v_billable,
    'subtotal', v_subtotal,
    'discount_amount', v_disc_amt,
    'tax_amount', v_tax_amt,
    'total', v_total
  );
end;
$$;

-- ----------------------------------------------------------------------------

create or replace function public.rpc_send_invoice(p_invoice_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_inv public.invoices;
begin
  if not app.is_superadmin() then
    raise exception 'Hanya superadmin platform yang boleh mengirim invoice.' using errcode = '42501';
  end if;

  select * into v_inv from public.invoices where id = p_invoice_id for update;
  if v_inv.id is null then
    raise exception 'Invoice tidak ditemukan.' using errcode = '45006';
  end if;
  if v_inv.status not in ('draft', 'sent', 'overdue') then
    raise exception 'Invoice berstatus % tidak bisa dikirim.', v_inv.status using errcode = '45009';
  end if;

  update public.invoices
     set status = 'sent', sent_at = now(), issued_at = coalesce(issued_at, now())
   where id = p_invoice_id;

  -- masuk ke inbox admin perusahaan
  perform app.notify(
    v_inv.company_id, 'company_admin', null, 'invoice',
    format('Invoice %s', v_inv.invoice_number),
    format('Tagihan periode %s s.d. %s untuk %s karyawan. Total %s %s, jatuh tempo %s.',
           v_inv.period_start, v_inv.period_end, v_inv.billable_seats,
           v_inv.currency, to_char(v_inv.total, 'FM999,999,999,999'), v_inv.due_at),
    'invoices', v_inv.id
  );

  insert into public.audit_log (actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id)
  values (auth.uid(), true, v_inv.company_id, 'invoice.send', 'invoices', p_invoice_id::text);

  return jsonb_build_object('status', 'ok', 'invoice_id', p_invoice_id);
end;
$$;

-- ----------------------------------------------------------------------------

create or replace function public.rpc_record_payment(
  p_invoice_id  uuid,
  p_amount      numeric,
  p_method      text default 'bank_transfer',
  p_proof_path  text default null,
  p_reference_no text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_inv       public.invoices;
  v_id        uuid;
  v_paid      numeric(14, 2);
  v_remaining numeric(14, 2);
begin
  select * into v_inv from public.invoices where id = p_invoice_id for update;

  if v_inv.id is null then
    raise exception 'Invoice tidak ditemukan.' using errcode = '45006';
  end if;

  if not (app.is_superadmin()
          or (v_inv.company_id = app.current_company_id() and app.is_company_admin())) then
    raise exception 'Tidak berhak mencatat pembayaran invoice ini.' using errcode = '42501';
  end if;

  if p_amount <= 0 then
    raise exception 'Nominal pembayaran harus lebih dari 0.' using errcode = '22023';
  end if;

  -- Invoice yang sudah lunas atau dibatalkan tidak boleh dibayar lagi.
  if v_inv.status in ('paid', 'void') then
    raise exception 'Invoice % berstatus % dan tidak bisa dibayar lagi.',
      v_inv.invoice_number, v_inv.status using errcode = '45009';
  end if;

  -- Kelebihan bayar tidak ditelan diam-diam: ditolak agar bisa dikoreksi.
  select coalesce(sum(p.amount), 0) into v_paid
  from public.payments p
  where p.invoice_id = p_invoice_id and p.status in ('verified', 'pending_verification');

  v_remaining := v_inv.total - v_paid;

  if p_amount > v_remaining then
    raise exception 'Nominal % melebihi sisa tagihan % pada invoice %.',
      to_char(p_amount, 'FM999,999,999,999'),
      to_char(v_remaining, 'FM999,999,999,999'),
      v_inv.invoice_number using errcode = '45009';
  end if;

  insert into public.payments (
    invoice_id, company_id, amount, method, reference_no, proof_path, status, created_by
  ) values (
    p_invoice_id, v_inv.company_id, p_amount, p_method, p_reference_no, p_proof_path,
    'pending_verification', auth.uid()
  ) returning id into v_id;

  -- beri tahu owner bahwa ada pembayaran menunggu verifikasi
  insert into public.notifications (user_id, audience, type, title, body, ref_table, ref_id, created_by)
  select pa.user_id, 'user', 'system', 'Pembayaran menunggu verifikasi',
         format('%s membayar %s %s untuk invoice %s.',
                (select c.name from public.companies c where c.id = v_inv.company_id),
                v_inv.currency, to_char(p_amount, 'FM999,999,999,999'), v_inv.invoice_number),
         'payments', v_id, auth.uid()
  from public.platform_admins pa
  where pa.is_active;

  return jsonb_build_object('status', 'ok', 'payment_id', v_id, 'invoice_id', p_invoice_id);
end;
$$;

-- ----------------------------------------------------------------------------

create or replace function public.rpc_verify_payment(
  p_payment_id uuid,
  p_verified   boolean,
  p_note       text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_pay     public.payments;
  v_inv     public.invoices;
  v_paid    numeric(14, 2);
begin
  if not app.is_superadmin() then
    raise exception 'Hanya superadmin platform yang boleh memverifikasi pembayaran.' using errcode = '42501';
  end if;

  select * into v_pay from public.payments where id = p_payment_id for update;
  if v_pay.id is null then
    raise exception 'Pembayaran tidak ditemukan.' using errcode = '45006';
  end if;
  if v_pay.status <> 'pending_verification' then
    raise exception 'Pembayaran ini sudah diverifikasi.' using errcode = '45009';
  end if;

  update public.payments
     set status = case when p_verified then 'verified'::app.payment_status
                       else 'rejected'::app.payment_status end,
         verified_by = auth.uid(),
         verified_at = now(),
         paid_at = case when p_verified then now() else null end,
         note = p_note
   where id = p_payment_id;

  if p_verified then
    select * into v_inv from public.invoices where id = v_pay.invoice_id;

    select coalesce(sum(p.amount), 0) into v_paid
    from public.payments p
    where p.invoice_id = v_pay.invoice_id and p.status = 'verified';

    if v_paid >= v_inv.total then
      update public.invoices set status = 'paid', paid_at = now() where id = v_inv.id;

      perform app.notify(
        v_inv.company_id, 'company_admin', null, 'invoice',
        format('Pembayaran invoice %s diterima', v_inv.invoice_number),
        format('Terima kasih. Pembayaran sebesar %s %s telah diverifikasi.',
               v_inv.currency, to_char(v_pay.amount, 'FM999,999,999,999')),
        'invoices', v_inv.id
      );
    end if;
  end if;

  return jsonb_build_object(
    'status', 'ok',
    'payment_id', p_payment_id,
    'verified', p_verified,
    'invoice_paid_total', v_paid
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- Panel superadmin: daftar tenant + ringkasan (agregat, bukan isi absensi)
-- Setiap pemanggilan dicatat di audit_log.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_platform_overview()
returns table (
  company_id          uuid,
  company_name        text,
  company_status      text,
  employee_count      bigint,
  branch_count        bigint,
  last_activity_at    timestamptz,
  subscription_status text,
  current_period_end  date,
  outstanding_amount  numeric
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not app.is_superadmin() then
    raise exception 'Hanya superadmin platform.' using errcode = '42501';
  end if;

  insert into public.audit_log (actor_user_id, actor_is_superadmin, action, table_name)
  values (auth.uid(), true, 'platform.overview', 'companies');

  return query
  select
    c.id,
    c.name,
    c.status,
    (select count(*) from public.employees e
      where e.company_id = c.id and e.is_active and e.employment_status <> 'resigned'),
    (select count(*) from public.branches b where b.company_id = c.id and b.is_active),
    (select max(ad.updated_at) from public.attendance_days ad where ad.company_id = c.id),
    s.status,
    s.current_period_end,
    (select coalesce(sum(i.total), 0) from public.invoices i
      where i.company_id = c.id and i.status in ('sent', 'overdue'))
  from public.companies c
  left join public.subscriptions s
    on s.company_id = c.id and s.status in ('trial', 'active', 'past_due')
  order by c.name;
end;
$$;

-- ----------------------------------------------------------------------------

create or replace function public.rpc_mark_notification_read(p_notification_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  insert into public.notification_reads (notification_id, user_id)
  values (p_notification_id, auth.uid())
  on conflict (notification_id, user_id) do nothing;

  return jsonb_build_object('status', 'ok');
end;
$$;

-- ----------------------------------------------------------------------------
-- Batasi eksekusi: pengunjung anonim tidak boleh memanggil RPC.
-- ----------------------------------------------------------------------------
revoke execute on all functions in schema public from public;
revoke execute on all functions in schema app from public;
grant execute on all functions in schema public to authenticated, service_role;
grant execute on all functions in schema app to authenticated, service_role;
