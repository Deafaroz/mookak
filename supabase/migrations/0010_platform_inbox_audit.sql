-- ============================================================================
-- 0010 - Platform (owner), inbox, dan audit
-- ============================================================================
-- platform_admins sengaja TERPISAH dari employees. Superadmin bukan level
-- tertinggi pada tangga peran tenant, melainkan jalur akses yang berbeda.
-- ----------------------------------------------------------------------------

create table public.platform_admins (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  full_name  text not null,
  email      text not null,
  is_active  boolean not null default true,
  created_at timestamptz not null default now()
);

comment on table public.platform_admins is
  'Owner/pengelola platform. Tidak punya baris di employees, sehingga tidak otomatis bisa membaca absensi tenant.';

-- ----------------------------------------------------------------------------

create table public.audit_log (
  id                bigserial primary key,
  actor_user_id     uuid references auth.users(id) on delete set null,
  actor_is_superadmin boolean not null default false,
  company_id        uuid references public.companies(id) on delete set null,
  action            text not null,
  table_name        text,
  record_id         text,
  metadata          jsonb not null default '{}'::jsonb,
  ip                inet,
  created_at        timestamptz not null default now()
);

comment on table public.audit_log is
  'Jejak akses dan perubahan penting, termasuk setiap kali superadmin membuka data tenant.';

create index idx_audit_log_company on public.audit_log (company_id, created_at desc);
create index idx_audit_log_actor on public.audit_log (actor_user_id, created_at desc);

-- ----------------------------------------------------------------------------

create table public.notifications (
  id          uuid primary key default gen_random_uuid(),
  company_id  uuid references public.companies(id) on delete cascade,
  audience    text not null default 'company_admin'
              check (audience in ('company_admin', 'all', 'user')),
  user_id     uuid references auth.users(id) on delete cascade,
  type        text not null default 'system'
              check (type in ('invoice', 'system', 'announcement', 'approval')),
  title       text not null,
  body        text,
  ref_table   text,
  ref_id      uuid,
  created_by  uuid references auth.users(id),
  created_at  timestamptz not null default now(),
  check (audience <> 'user' or user_id is not null)
);

comment on table public.notifications is
  'Inbox. Satu tabel untuk tagihan, pengumuman, dan permintaan approval.';
comment on column public.notifications.audience is
  'company_admin = hanya admin perusahaan yang melihat (mis. invoice); all = semua karyawan; user = satu orang.';

create index idx_notifications_company on public.notifications (company_id, created_at desc);
create index idx_notifications_user on public.notifications (user_id, created_at desc);

-- ----------------------------------------------------------------------------
-- Status baca harus per pengguna, bukan satu kolom read_at, karena satu
-- pengumuman bisa dibaca banyak orang pada waktu berbeda.
-- ----------------------------------------------------------------------------
create table public.notification_reads (
  notification_id uuid not null references public.notifications(id) on delete cascade,
  user_id         uuid not null references auth.users(id) on delete cascade,
  read_at         timestamptz not null default now(),
  primary key (notification_id, user_id)
);
