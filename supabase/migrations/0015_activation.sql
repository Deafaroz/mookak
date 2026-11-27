-- ============================================================================
-- 0015 - Aktivasi akun karyawan dengan kode 6 angka
-- ============================================================================
-- Alur:
--   1. Admin/HR membuat karyawan (belum punya akun login) di halaman admin.
--   2. HR menekan "Buat kode aktivasi" -> rpc_create_invite.
--      Kode asli HANYA muncul sekali di layar HR, lalu dikirim manual lewat
--      WhatsApp/email. Database hanya menyimpan hash SHA-256 dari kode.
--   3. Karyawan membuka daftar.html, memasukkan kode + email + password.
--   4. Edge Function activate-account memanggil rpc_verify_invite (memeriksa
--      kode), membuat user di Supabase Auth, lalu rpc_activate_invite yang
--      menautkan employees.user_id dan menandai kode terpakai.
--
-- Catatan keamanan:
--   - Kode 6 angka hanya 1 juta kemungkinan, jadi percobaan dibatasi di
--     database (activation_attempts): 8 kali salah per 15 menit per email/IP.
--   - Tabel undangan tidak bisa ditulis lewat API. Bahkan HR hanya boleh
--     MEMBACA kolom status (tanpa code_hash), lewat grant per kolom.
--   - rpc_verify_invite / rpc_activate_invite hanya boleh dipanggil server
--     (service_role), bukan dari browser.
-- ----------------------------------------------------------------------------

-- ----------------------------------------------------------------------------
-- Kode 6 angka acak. Memakai gen_random_uuid() sebagai sumber acak supaya
-- tidak bergantung pada pgcrypto (yang di Supabase ada di schema extensions).
-- ----------------------------------------------------------------------------
create or replace function app.generate_invite_code()
returns text
language sql
volatile
as $$
  select lpad(
    (abs(('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))::bit(32)::bigint) % 1000000)::text,
    6, '0'
  );
$$;

comment on function app.generate_invite_code is
  'Kode aktivasi 6 angka. Hanya hash-nya yang disimpan di employee_invites.';

-- ----------------------------------------------------------------------------
-- Undangan aktivasi
-- ----------------------------------------------------------------------------
create table public.employee_invites (
  id               uuid primary key default gen_random_uuid(),
  company_id       uuid not null references public.companies(id) on delete cascade,
  employee_id      uuid not null references public.employees(id) on delete cascade,
  code_hash        text not null,
  expires_at       timestamptz not null default (now() + interval '7 days'),
  used_at          timestamptz,
  revoked_at       timestamptz,
  claimed_user_id  uuid references auth.users(id) on delete set null,
  created_by       uuid references auth.users(id),
  created_at       timestamptz not null default now()
);

comment on table public.employee_invites is
  'Kode aktivasi akun karyawan. Kode asli tidak disimpan; hanya hash SHA-256, berlaku 7 hari, sekali pakai.';
comment on column public.employee_invites.code_hash is
  'sha256(kode). Tidak diberikan ke browser, termasuk ke HR yang membuatnya.';

-- Satu kode aktif per karyawan, dan tidak ada dua undangan aktif dengan kode sama.
create unique index uq_employee_invites_active_code
  on public.employee_invites (code_hash)
  where used_at is null and revoked_at is null;

create unique index uq_employee_invites_active_employee
  on public.employee_invites (employee_id)
  where used_at is null and revoked_at is null;

create index idx_employee_invites_company
  on public.employee_invites (company_id, created_at desc);

-- ----------------------------------------------------------------------------
-- Catatan percobaan aktivasi (pembatas brute force 6 angka)
-- ----------------------------------------------------------------------------
create table public.activation_attempts (
  id          bigint generated always as identity primary key,
  email       text,
  ip_hash     text,
  code_hash   text,
  succeeded   boolean not null default false,
  created_at  timestamptz not null default now()
);

comment on table public.activation_attempts is
  'Jejak percobaan aktivasi untuk membatasi tebakan kode. Hanya ditulis/dibaca fungsi SECURITY DEFINER.';

create index idx_activation_attempts_recent
  on public.activation_attempts (created_at desc);
create index idx_activation_attempts_email
  on public.activation_attempts (lower(email), created_at desc)
  where succeeded = false;
create index idx_activation_attempts_ip
  on public.activation_attempts (ip_hash, created_at desc)
  where succeeded = false;

-- ----------------------------------------------------------------------------
-- RLS
-- ----------------------------------------------------------------------------
alter table public.employee_invites   enable row level security;
alter table public.activation_attempts enable row level security;

-- HR hanya melihat status undangan perusahaannya sendiri.
create policy employee_invites_select on public.employee_invites
  for select to authenticated
  using (company_id = app.current_company_id() and app.can_manage_hr());

-- Tidak ada policy INSERT/UPDATE/DELETE: semua perubahan lewat RPC di bawah.
-- activation_attempts sengaja tanpa policy sama sekali (hanya service_role).

-- ----------------------------------------------------------------------------
-- Hak akses
-- ----------------------------------------------------------------------------
-- Tabel ini baru, jadi grant menyeluruh dari 0011 tidak berlaku untuknya.
-- code_hash sengaja TIDAK di-grant agar tidak bisa dibaca lewat PostgREST.
revoke all on public.employee_invites from authenticated, anon;
grant select (id, company_id, employee_id, expires_at, used_at, revoked_at, created_at)
  on public.employee_invites to authenticated;
grant select, insert, update, delete on public.employee_invites to service_role;

revoke all on public.activation_attempts from authenticated, anon;
grant select, insert, update, delete on public.activation_attempts to service_role;

-- ----------------------------------------------------------------------------
-- HR: buat kode aktivasi
-- Balasan: { status, invite_id, code, expires_at, employee_id, full_name,
--            phone, email, company_name }
-- "code" hanya ada di balasan ini; setelah itu tidak bisa dibaca lagi.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_create_invite(p_employee_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_emp        public.employees%rowtype;
  v_company    public.companies%rowtype;
  v_code       text;
  v_invite_id  uuid;
  v_expires    timestamptz := now() + interval '7 days';
  v_try        integer;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh membuat kode aktivasi.'
      using errcode = '42501';
  end if;

  select * into v_emp from public.employees where id = p_employee_id;

  if v_emp.id is null or v_emp.company_id <> app.current_company_id() then
    raise exception 'Karyawan tidak ditemukan di perusahaan ini.' using errcode = '45006';
  end if;

  if not v_emp.is_active or v_emp.employment_status = 'resigned' then
    raise exception 'Karyawan ini sudah tidak aktif. Aktifkan dulu datanya.' using errcode = '45009';
  end if;

  if v_emp.user_id is not null then
    raise exception 'Karyawan ini sudah punya akun. Tidak perlu kode aktivasi.' using errcode = '45009';
  end if;

  select * into v_company from public.companies where id = v_emp.company_id;
  if v_company.status in ('suspended', 'closed') then
    raise exception 'Langganan perusahaan sedang tidak aktif. Hubungi admin platform.' using errcode = '45011';
  end if;

  -- Kode lama otomatis dibatalkan: satu karyawan hanya boleh punya satu kode aktif.
  update public.employee_invites
     set revoked_at = now()
   where employee_id = p_employee_id
     and used_at is null
     and revoked_at is null;

  -- Peluang tabrakan kode sangat kecil, tetapi tetap dicoba beberapa kali
  -- karena ada indeks unik untuk kode yang masih aktif.
  for v_try in 1..5 loop
    v_code := app.generate_invite_code();

    begin
      insert into public.employee_invites (company_id, employee_id, code_hash, expires_at, created_by)
      values (
        v_emp.company_id,
        p_employee_id,
        encode(sha256(convert_to(v_code, 'UTF8')), 'hex'),
        v_expires,
        auth.uid()
      )
      returning id into v_invite_id;
      exit;
    exception
      when unique_violation then
        v_invite_id := null;
    end;
  end loop;

  if v_invite_id is null then
    raise exception 'Gagal membuat kode unik. Coba lagi.' using errcode = '45009';
  end if;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    auth.uid(), app.is_superadmin(), v_emp.company_id, 'invite.create',
    'employee_invites', v_invite_id::text,
    jsonb_build_object('employee_id', p_employee_id, 'expires_at', v_expires)
  );

  return jsonb_build_object(
    'status', 'ok',
    'invite_id', v_invite_id,
    'code', v_code,
    'expires_at', v_expires,
    'employee_id', v_emp.id,
    'full_name', v_emp.full_name,
    'phone', v_emp.phone,
    'email', v_emp.email,
    'company_name', v_company.name
  );
end;
$$;

comment on function public.rpc_create_invite is
  'Membuat kode aktivasi 6 angka untuk satu karyawan. Kode asli hanya dikembalikan sekali.';

-- ----------------------------------------------------------------------------
-- HR: batalkan kode yang salah kirim
-- ----------------------------------------------------------------------------
create or replace function public.rpc_revoke_invite(p_invite_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_inv public.employee_invites%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Harus login.' using errcode = '42501';
  end if;

  if not app.can_manage_hr() then
    raise exception 'Hanya HR atau admin perusahaan yang boleh membatalkan kode aktivasi.'
      using errcode = '42501';
  end if;

  select * into v_inv from public.employee_invites where id = p_invite_id for update;

  if v_inv.id is null or v_inv.company_id <> app.current_company_id() then
    raise exception 'Kode aktivasi tidak ditemukan.' using errcode = '45006';
  end if;

  if v_inv.used_at is not null then
    raise exception 'Kode ini sudah dipakai dan tidak bisa dibatalkan.' using errcode = '45009';
  end if;

  if v_inv.revoked_at is not null then
    return jsonb_build_object('status', 'ok', 'invite_id', v_inv.id, 'state', 'already_revoked');
  end if;

  update public.employee_invites set revoked_at = now() where id = p_invite_id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id
  ) values (
    auth.uid(), app.is_superadmin(), v_inv.company_id, 'invite.revoke',
    'employee_invites', p_invite_id::text
  );

  return jsonb_build_object('status', 'ok', 'invite_id', p_invite_id, 'state', 'revoked');
end;
$$;

comment on function public.rpc_revoke_invite is
  'Membatalkan kode aktivasi yang belum terpakai (mis. salah kirim nomor).';

-- ----------------------------------------------------------------------------
-- SERVER: periksa kode tanpa memakainya
-- Dipanggil Edge Function sebelum membuat user Auth, supaya kode salah tidak
-- menghasilkan akun yatim. Balasan dipakai sebagai pratinjau nama karyawan.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_verify_invite(
  p_code    text,
  p_email   text default null,
  p_ip_hash text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code_hash text;
  v_email     text := lower(btrim(coalesce(p_email, '')));
  v_failures  integer;
  v_inv       record;
begin
  -- Fungsi ini dirancang untuk server (service_role). auth.uid() terisi hanya
  -- bila dipanggil dengan JWT pengguna, dan itu tidak diizinkan.
  if auth.uid() is not null then
    raise exception 'Fungsi ini hanya boleh dipanggil server.' using errcode = '42501';
  end if;

  -- Kode salah TIDAK dilempar sebagai exception, melainkan dikembalikan sebagai
  -- status. Alasannya: exception di PL/pgSQL membatalkan seluruh blok, termasuk
  -- catatan percobaan yang baru saja ditulis. Kalau dilempar, pembatas 8
  -- percobaan tidak pernah menghitung apa pun.
  if p_code is null or p_code !~ '^[0-9]{6}$' then
    return jsonb_build_object(
      'status', 'rejected', 'code', 45006,
      'message', 'Kode aktivasi terdiri dari 6 angka.'
    );
  end if;

  -- Bersihkan jejak lama supaya tabel tidak tumbuh tanpa batas.
  delete from public.activation_attempts where created_at < now() - interval '7 days';

  select count(*) into v_failures
  from public.activation_attempts a
  where not a.succeeded
    and a.created_at > now() - interval '15 minutes'
    and (
      (v_email <> '' and lower(a.email) = v_email)
      or (p_ip_hash is not null and a.ip_hash = p_ip_hash)
    );

  if v_failures >= 8 then
    return jsonb_build_object(
      'status', 'rejected', 'code', 45009,
      'message', 'Terlalu banyak percobaan kode. Tunggu 15 menit lalu coba lagi.'
    );
  end if;

  v_code_hash := encode(sha256(convert_to(p_code, 'UTF8')), 'hex');

  select
    i.id                as invite_id,
    i.expires_at,
    i.employee_id,
    e.full_name,
    e.phone             as employee_phone,
    e.email             as employee_email,
    e.user_id           as employee_user_id,
    e.is_active         as employee_is_active,
    e.employment_status,
    e.role,
    e.company_id,
    c.name              as company_name,
    c.status            as company_status
    into v_inv
  from public.employee_invites i
  join public.employees e on e.id = i.employee_id
  join public.companies c on c.id = i.company_id
  where i.code_hash = v_code_hash
    and i.used_at is null
    and i.revoked_at is null;

  if v_inv.invite_id is null or v_inv.expires_at <= now() then
    insert into public.activation_attempts (email, ip_hash, code_hash, succeeded)
    values (nullif(v_email, ''), p_ip_hash, v_code_hash, false);

    return jsonb_build_object(
      'status', 'rejected', 'code', 45006,
      'message', 'Kode aktivasi tidak cocok, sudah kedaluwarsa, atau sudah dipakai.'
    );
  end if;

  if not v_inv.employee_is_active or v_inv.employment_status = 'resigned' then
    return jsonb_build_object(
      'status', 'rejected', 'code', 45009,
      'message', 'Data karyawan ini sudah tidak aktif. Hubungi HR.'
    );
  end if;

  if v_inv.employee_user_id is not null then
    return jsonb_build_object(
      'status', 'rejected', 'code', 45009,
      'message', 'Karyawan ini sudah punya akun. Masuk lewat halaman Masuk.'
    );
  end if;

  if v_inv.company_status in ('suspended', 'closed') then
    return jsonb_build_object(
      'status', 'rejected', 'code', 45011,
      'message', 'Langganan perusahaan sedang tidak aktif. Hubungi admin platform.'
    );
  end if;

  insert into public.activation_attempts (email, ip_hash, code_hash, succeeded)
  values (nullif(v_email, ''), p_ip_hash, v_code_hash, true);

  return jsonb_build_object(
    'status', 'ok',
    'invite_id', v_inv.invite_id,
    'employee_id', v_inv.employee_id,
    'company_id', v_inv.company_id,
    'company_name', v_inv.company_name,
    'full_name', v_inv.full_name,
    'phone', v_inv.employee_phone,
    'email', coalesce(v_inv.employee_email, nullif(v_email, '')),
    'role', v_inv.role,
    'expires_at', v_inv.expires_at
  );
end;
$$;

comment on function public.rpc_verify_invite is
  'Memeriksa kode aktivasi (tanpa memakainya) dan membatasi percobaan salah. Mengembalikan status ok/rejected, khusus service_role.';

-- ----------------------------------------------------------------------------
-- SERVER: pakai kode + tautkan akun Auth ke karyawan
-- Dipanggil SETELAH user Auth dibuat. Bila fungsi ini gagal, Edge Function
-- wajib menghapus user yang baru dibuat supaya tidak ada akun yatim.
-- ----------------------------------------------------------------------------
create or replace function public.rpc_activate_invite(
  p_code    text,
  p_user_id uuid,
  p_email   text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_code_hash text;
  v_inv       public.employee_invites%rowtype;
  v_emp       public.employees%rowtype;
  v_company   public.companies%rowtype;
  v_email     text := lower(btrim(coalesce(p_email, '')));
begin
  if auth.uid() is not null then
    raise exception 'Fungsi ini hanya boleh dipanggil server.' using errcode = '42501';
  end if;

  if p_user_id is null then
    raise exception 'Akun login tidak valid.' using errcode = '22023';
  end if;

  if p_code is null or p_code !~ '^[0-9]{6}$' then
    raise exception 'Kode aktivasi terdiri dari 6 angka.' using errcode = '45006';
  end if;

  v_code_hash := encode(sha256(convert_to(p_code, 'UTF8')), 'hex');

  -- Kunci baris undangan: dua permintaan bersamaan tidak bisa memakai kode
  -- yang sama dua kali.
  select * into v_inv
  from public.employee_invites i
  where i.code_hash = v_code_hash
    and i.used_at is null
    and i.revoked_at is null
  for update;

  if v_inv.id is null or v_inv.expires_at <= now() then
    raise exception 'Kode aktivasi tidak cocok, sudah kedaluwarsa, atau sudah dipakai.'
      using errcode = '45006';
  end if;

  select * into v_emp from public.employees where id = v_inv.employee_id;

  if v_emp.id is null then
    raise exception 'Data karyawan untuk kode ini tidak ditemukan.' using errcode = '45006';
  end if;

  if not v_emp.is_active or v_emp.employment_status = 'resigned' then
    raise exception 'Data karyawan ini sudah tidak aktif. Hubungi HR.' using errcode = '45009';
  end if;

  if v_emp.user_id is not null then
    raise exception 'Karyawan ini sudah punya akun. Masuk lewat halaman Masuk.' using errcode = '45009';
  end if;

  select * into v_company from public.companies where id = v_inv.company_id;
  if v_company.status in ('suspended', 'closed') then
    raise exception 'Langganan perusahaan sedang tidak aktif. Hubungi admin platform.'
      using errcode = '45011';
  end if;

  begin
    update public.employees
       set user_id = p_user_id,
           email   = coalesce(nullif(btrim(email), ''), nullif(v_email, ''), email)
     where id = v_emp.id;
  exception
    when unique_violation then
      raise exception 'Akun ini sudah terhubung ke karyawan lain. Hubungi HR.'
        using errcode = '45009';
  end;

  update public.employee_invites
     set used_at = now(),
         claimed_user_id = p_user_id
   where id = v_inv.id;

  insert into public.audit_log (
    actor_user_id, actor_is_superadmin, company_id, action, table_name, record_id, metadata
  ) values (
    p_user_id, false, v_inv.company_id, 'employee.activate', 'employees', v_emp.id::text,
    jsonb_build_object('invite_id', v_inv.id)
  );

  return jsonb_build_object(
    'status', 'ok',
    'employee_id', v_emp.id,
    'company_id', v_inv.company_id,
    'company_name', v_company.name,
    'full_name', v_emp.full_name,
    'role', v_emp.role
  );
end;
$$;

comment on function public.rpc_activate_invite is
  'Memakai kode aktivasi dan menautkan user Auth ke karyawan. Khusus service_role.';

-- ----------------------------------------------------------------------------
-- Batasi eksekusi
-- ----------------------------------------------------------------------------
revoke execute on function app.generate_invite_code() from public, anon, authenticated;
revoke execute on function public.rpc_create_invite(uuid) from public, anon;
revoke execute on function public.rpc_revoke_invite(uuid) from public, anon;
revoke execute on function public.rpc_verify_invite(text, text, text) from public, anon, authenticated;
revoke execute on function public.rpc_activate_invite(text, uuid, text) from public, anon, authenticated;

grant execute on function public.rpc_create_invite(uuid) to authenticated, service_role;
grant execute on function public.rpc_revoke_invite(uuid) to authenticated, service_role;
grant execute on function public.rpc_verify_invite(text, text, text) to service_role;
grant execute on function public.rpc_activate_invite(text, uuid, text) to service_role;
