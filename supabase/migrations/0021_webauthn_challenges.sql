-- 0021_webauthn_challenges.sql
-- ----------------------------------------------------------------------------
-- Tantangan (challenge) untuk pendaftaran sidik jari / Face ID.
--
-- WebAuthn mengharuskan setiap pendaftaran perangkat memakai "tantangan" acak
-- yang dibuat server, berumur pendek, dan hanya boleh dipakai sekali. Tantangan
-- itu tidak bisa disimpan di browser (bisa dipalsukan), jadi disimpan di sini.
--
-- Tabel ini hanya dipakai Edge Function `webauthn-register` dengan kunci
-- service_role. Tidak ada policy RLS sama sekali dan hak akses `anon` /
-- `authenticated` dicabut, sehingga isinya tidak bisa dibaca lewat API publik.
-- ----------------------------------------------------------------------------

create table if not exists public.webauthn_challenges (
  id          uuid primary key default gen_random_uuid(),
  company_id  uuid not null references public.companies(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  challenge   text not null,
  -- Asal aplikasi (mis. https://absen.contoh.com) dan domain rp yang dipakai
  -- saat tantangan dibuat. Keduanya dicocokkan lagi ketika HP menjawab, supaya
  -- tantangan yang dibuat di satu situs tidak bisa dipakai di situs lain.
  origin      text not null,
  rp_id       text not null,
  expires_at  timestamptz not null,
  used_at     timestamptz,
  created_at  timestamptz not null default now()
);

create index if not exists idx_webauthn_challenges_employee
  on public.webauthn_challenges (employee_id, created_at desc);

alter table public.webauthn_challenges enable row level security;

revoke all on public.webauthn_challenges from anon, authenticated;
grant all on public.webauthn_challenges to service_role;

comment on table public.webauthn_challenges is
  'Tantangan WebAuthn sekali pakai untuk pendaftaran perangkat. Hanya service_role.';
