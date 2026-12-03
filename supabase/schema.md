# Skema Database Aplikasi Absensi

Dokumen ini merangkum seluruh isi database: tabel, kolom penting, aturan pengaman,
fungsi, dan cara kerja tiap bagian. Ditulis dari 26 berkas migrasi di folder
`migrations/` dan sudah diterapkan pada proyek Supabase **db-absen**.

| Ringkasan | Jumlah |
|---|---|
| Tabel di schema `public` | 36 |
| Tabel dengan RLS aktif | 36 |
| Policy RLS | 91 |
| Fungsi (schema `app` 35 + RPC publik 37) | 72 |
| Tipe enum | 10 |
| Berkas migrasi | 26 |
| Paket langganan awal | 3 |

---

## 1. Gambaran besar

Aplikasi ini multi-tenant: satu database dipakai banyak perusahaan. Setiap tabel
domain membawa `company_id`, dan database sendiri yang menyaring baris lewat
**Row Level Security** — bukan JavaScript di browser.

Ada tiga lapis:

```
┌──────────────────────────────────────────────────────────────┐
│ 1. Tabel public.*        tempat data tinggal (36 tabel)      │
│    Baca  : lewat API (PostgREST) sesuai policy RLS           │
│    Tulis : hanya lewat RPC untuk data uang/hukum/bukti       │
├──────────────────────────────────────────────────────────────┤
│ 2. Schema app.*          fungsi internal (35 fungsi)         │
│    Bantu RLS, hitung jarak, upah sejam, penjaga trigger      │
│    Tidak diekspos sebagai endpoint API                       │
├──────────────────────────────────────────────────────────────┤
│ 3. public.rpc_*          pintu tulis resmi (37 fungsi)       │
│    SECURITY DEFINER: validasi pelaku, GPS, waktu, status     │
│    Setiap koreksi penting dicatat ke audit_log               │
└──────────────────────────────────────────────────────────────┘
```

Prinsip yang dipegang di seluruh skema:

1. **Tenant disaring database.** Tidak ada halaman yang "lupa filter".
2. **Uang, hukum, dan bukti tidak ditulis langsung.** Absensi, cuti, lembur,
   payroll, dan pembayaran tidak punya policy INSERT/UPDATE/DELETE sama sekali.
3. **Izin hapus dipisah dari izin ubah.** Tidak ada policy `FOR ALL`, karena di
   dalamnya termasuk DELETE dan hampir semua relasi memakai `ON DELETE CASCADE`.
4. **Superadmin adalah jalur terpisah.** Owner platform ada di `platform_admins`,
   bukan karyawan dengan peran tertinggi. Ia melihat ringkasan tenant dan tagihan,
   tetapi **tidak** otomatis membaca absensi per orang.
5. **Yang menyangkut uang dibekukan.** Invoice, item gaji, dan hasil hitung lembur
   menyimpan angka final; kebijakan dan tarif diberi versi tanggal.

---

## 2. Peta relasi

```mermaid
erDiagram
    companies ||--o{ branches : "punya cabang"
    companies ||--o{ departments : "punya divisi"
    companies ||--o{ employees : "punya karyawan"
    branches ||--o{ employees : "penempatan"
    departments ||--o{ employees : "divisi"
    employees ||--o{ employees : "supervisor"
    employees ||--o{ employee_compensations : "riwayat gaji"
    employees ||--o{ webauthn_credentials : "perangkat"

    companies ||--o{ shifts : "shift"
    employees ||--o{ shift_assignments : "jadwal per tanggal"
    companies ||--o{ holidays : "hari libur"

    employees ||--o{ attendance_days : "rekap harian"
    attendance_days ||--o{ attendance_events : "punch mentah"
    attendance_days ||--o{ visits : "kunjungan lapangan"
    companies ||--o{ attendance_policies : "rate potongan"

    employees ||--o{ leave_requests : "pengajuan"
    leave_requests ||--o{ leave_ledger : "mutasi saldo"
    employees ||--o{ leave_balances : "saldo per tahun"
    companies ||--o{ leave_types : "jenis cuti"

    employees ||--o{ overtime_requests : "pengajuan lembur"
    attendance_days ||--o{ overtime_calculations : "hasil hitung"

    companies ||--o{ payroll_periods : "periode gaji"
    payroll_periods ||--o{ payroll_items : "slip per karyawan"
    employees ||--o{ payroll_items : "dibayar"

    plans ||--o{ subscriptions : "dipilih"
    companies ||--o{ subscriptions : "langganan"
    subscriptions ||--o{ invoices : "ditagihkan"
    invoices ||--o{ invoice_items : "rincian"
    invoices ||--o{ payments : "pembayaran"

    companies ||--o{ notifications : "inbox"
    companies ||--o{ audit_log : "jejak"
```

---

## 3. Konvensi kolom

| Pola | Arti |
|---|---|
| `id uuid primary key default gen_random_uuid()` | Semua tabel domain memakai UUID. |
| `company_id` | Penanda tenant. Wajib ada di setiap tabel domain. |
| `created_at`, `updated_at` | `updated_at` diisi otomatis oleh trigger `app.set_updated_at()`. |
| `effective_from` / `effective_to` | Data berversi (gaji, kebijakan, tarif). Baris lama tidak diubah, cukup ditutup masa berlakunya. |
| `... generated always as (...) stored` | Angka turunan dihitung database, tidak bisa diisi manual: `monthly_wage`, `crosses_midnight`, `remaining_days`, `gross_amount`, `net_amount`. |
| Snapshot | `invoices.seats`, `invoices.unit_price`, `payroll_items.*`, `overtime_calculations.amount` menyimpan angka saat itu supaya dokumen lama tidak berubah. |
| `auth.users(id)` | Tautan ke akun login Supabase. Satu akun = satu karyawan (`employees.user_id` unik). |

---

## 4. Tipe enum (10)

| Enum | Nilai | Dipakai di |
|---|---|---|
| `app.member_role` | `employee`, `supervisor`, `hr_admin`, `company_admin` | `employees.role` |
| `app.day_status` | `scheduled`, `present`, `late`, `absent`, `on_leave`, `sick`, `permit`, `day_off`, `holiday` | `attendance_days` |
| `app.event_type` | `check_in`, `check_out`, `break_start`, `break_end`, `visit_in`, `visit_out` | `attendance_events` |
| `app.event_source` | `mobile`, `web`, `kiosk`, `manual`, `offline_sync` | `attendance_events` |
| `app.leave_status` | `draft`, `pending`, `approved`, `rejected`, `cancelled` | `leave_requests` |
| `app.leave_ledger_type` | `accrual`, `carry_over`, `reserve`, `consume`, `release`, `expire`, `adjustment` | `leave_ledger` |
| `app.overtime_status` | `pending`, `approved`, `rejected`, `cancelled`, `completed` | `overtime_requests` |
| `app.day_type` | `workday`, `rest_day`, `holiday` | `overtime_calculations` |
| `app.invoice_status` | `draft`, `sent`, `paid`, `overdue`, `void` | `invoices` |
| `app.payment_status` | `pending_verification`, `verified`, `rejected` | `payments` |

Enum bisa ditambah nilainya dengan `alter type ... add value`.

---

## 5. Tabel per domain

### 5.1 Organisasi dan akun (8 tabel)

**`companies`** — tenant / perusahaan.
`id`, `name`, `slug` (unik), `legal_name`, `tax_id` (NPWP), `billing_email`,
`address`, `logo_path`, `timezone` (default `Asia/Jakarta`), `currency` (IDR),
`status` (`trial`/`active`/`suspended`/`closed`), timestamp.

**`branches`** — cabang, sekaligus titik absen.
`company_id`, `name`, `code`, `address`, `timezone`, `latitude`, `longitude`,
`geofence_radius_m` (10–5000, default 100), `max_gps_accuracy_m` (default 100),
`is_head_office`, `is_active`. Unik pada `(company_id, code)`.
Tanpa `latitude`/`longitude`, absen ditolak dengan pesan "Titik cabang belum
diatur" — ini disengaja agar geofence tidak mati diam-diam.

**`departments`** — divisi. Memotong cabang (matriks), sehingga satu supervisor
bisa membawahi karyawan di beberapa cabang. `head_employee_id` menunjuk kepala
divisi (FK ditambahkan setelah `employees` ada). Unik `(company_id, name)`.

**`employees`** — karyawan sekaligus akun pengguna.
`company_id`, `user_id` (unik, → `auth.users`), `branch_id`, `department_id`,
`supervisor_id`, `employee_no`, `full_name`, `email`, `phone`, `position`,
`role` (`app.member_role`), `employment_status` (`permanent`, `contract`,
`probation`, `intern`, `resigned`), `schedule_type` (`regular`/`shift`),
`default_shift_id`, `joined_at`, `resigned_at`, `is_field_worker`, `is_attendee`,
`is_active`.
`is_attendee` = ikut absensi harian sekaligus dihitung sebagai seat berbayar.
Default ya; admin perusahaan (`company_admin`) otomatis tidak, dan bisa
dinyalakan lewat halaman karyawan bila pemilik juga ikut bekerja shift.
Unik `(company_id, employee_no)`; `supervisor_id <> id`.
`supervisor_id` tidak diisi manual. Trigger `trg_employees_supervisor_auto`
mengisinya dari supervisor divisi: kepala divisi bila ada, atau karyawan aktif
berperan `supervisor` di divisi itu. Jadi atasan otomatis terbentuk hanya dari
pengisian divisi, dan pengajuan cuti/lembur langsung mengalir ke orang yang
benar. Supervisor sendiri beratasankan HR, lalu admin perusahaan, supaya dia
tetap bisa mengajukan cuti/lembur tanpa menilai sendiri.
Karyawan tidak boleh dihapus (riwayatnya ikut hilang) — cukup dinonaktifkan.

**`employee_compensations`** — riwayat gaji, dipisah dari `employees` karena RLS
bersifat per baris (bukan per kolom) dan butuh masa berlaku.
`base_salary`, `fixed_allowance`, `monthly_wage` (generated = pokok + tunjangan),
`currency`, `effective_from`, `effective_to`, `note`, `created_by`.
Unik `(employee_id, effective_from)`; `effective_to > effective_from`.
Dasar upah sejam lembur = `monthly_wage / 173`.

**`webauthn_credentials`** — kunci perangkat untuk sidik jari / Face ID.
`employee_id`, `credential_id` (unik), `public_key` (bytea), `sign_count`,
`transports`, `aaguid`, `device_label`, `last_used_at`, `revoked_at`.
Hanya public key yang disimpan; data biometrik tidak pernah keluar dari HP.

**`webauthn_challenges`** — tantangan sekali pakai saat mendaftarkan perangkat.
`company_id`, `employee_id`, `challenge` (acak 32 byte), `origin` (asal
aplikasi), `rp_id` (domain), `expires_at` (5 menit), `used_at`, `created_at`.
Ditulis hanya oleh Edge Function `webauthn-register` dengan `service_role`;
tanpa policy RLS dan hak akses `anon`/`authenticated` dicabut, jadi isinya
tidak terbaca lewat API.

**`employee_invites`** — kode aktivasi akun karyawan.
`company_id`, `employee_id`, `code_hash` (SHA-256 kode 6 angka), `expires_at`
(default 7 hari), `used_at`, `revoked_at`, `claimed_user_id` (→ `auth.users`),
`created_by`, `created_at`. Kode asli tidak pernah disimpan dan hanya
dikembalikan sekali oleh `rpc_create_invite`. Dua indeks unik parsial menjaga
satu kode aktif per karyawan dan satu kode aktif per `code_hash`. HR hanya
boleh membaca statusnya — kolom `code_hash` sengaja tidak di-grant sehingga
tidak bisa dibaca lewat PostgREST — dan semua perubahan lewat RPC.

**`activation_attempts`** — jejak percobaan aktivasi, pembatas tebakan kode.
`id` (bigint identity), `email`, `ip_hash`, `code_hash`, `succeeded`,
`created_at`. Tanpa policy RLS dan hanya bisa dibaca/ditulis `service_role`.
`rpc_verify_invite` menolak setelah 8 percobaan salah dalam 15 menit untuk satu
email atau satu IP, dan membersihkan baris yang lebih tua dari 7 hari.

**`employee_invites`** — kode aktivasi akun karyawan (migrasi 0015).
`company_id`, `employee_id`, `code_hash`, `expires_at` (default 7 hari),
`used_at`, `revoked_at`, `claimed_user_id`, `created_by`.
Kode aslinya 6 angka dan tidak pernah disimpan — hanya hash SHA-256-nya, sehingga
HR yang membuat undangan pun tidak bisa melihatnya. Satu undangan aktif per
karyawan, dan satu kode aktif hanya boleh dipakai satu undangan; keduanya dijaga
indeks unik parsial. Karyawan hanya bisa membaca undangannya sendiri, sedangkan
pembuatan dan pencabutan lewat `rpc_create_invite` / `rpc_revoke_invite`.

### 5.2 Jadwal kerja (3 tabel)

**`shifts`** — pola jam kerja.
`branch_id` (NULL = semua cabang), `name`, `code`, `start_time`, `end_time`,
`crosses_midnight` (generated: `end_time <= start_time`), `break_minutes`
(0–240, default 60), `late_tolerance_minutes` (0–120, default 10),
`work_days` (array ISO 1=Senin…7=Minggu, default `{1,2,3,4,5}`),
`is_default`, `is_active`. Hanya boleh ada satu shift default aktif per
perusahaan (unique index parsial).

**`shift_assignments`** — jadwal per tanggal untuk sistem shift.
`employee_id`, `work_date`, `shift_id`, `is_day_off`, `note`, `created_by`.
Unik `(employee_id, work_date)`; `is_day_off` atau `shift_id` wajib terisi.
`app.is_working_day` membaca tabel ini lebih dulu sebelum pola `work_days`.
Diisi lewat `rpc_save_shift_assignment` (shift atau libur satu tanggal) dan
dikosongkan lagi lewat `rpc_clear_shift_assignment`; bisa dipakai supervisor,
HR, dan admin.

**`holidays`** — hari libur perusahaan.
`holiday_date`, `name`, `is_joint_leave`, `reduces_annual_leave`.
Unik `(company_id, holiday_date)`. Default `reduces_annual_leave = false`
mengikuti Pasal 118 ayat (6) UU 27/2026 (cuti bersama tidak mengurangi cuti
tahunan).

### 5.3 Absensi (4 tabel)

**`attendance_policies`** — rate potongan kehadiran, bisa diatur perusahaan.
`effective_from`/`effective_to`, `late_grace_minutes` (default 10),
`late_penalty_per_minute`, `late_penalty_cap_percent`,
`early_leave_penalty_per_minute`, `absent_penalty_daily_multiplier`,
`missing_punch_counts_as_absent`, `require_geofence`, `require_biometric`,
`allow_outside_geofence_with_approval`, `extra_rules` (jsonb).
Unik `(company_id, effective_from)` — berversi agar payroll periode lama akurat.

**`attendance_days`** — rekap satu karyawan per satu tanggal kerja.
`employee_id`, `branch_id`, `work_date`, `shift_id`, `scheduled_start`,
`scheduled_end`, `day_status`, `first_check_in_at`, `last_check_out_at`,
`worked_minutes`, `late_minutes`, `early_leave_minutes`, `overtime_minutes`,
`leave_request_id`, `policy_id`, `is_closed`, `closed_at`.
Unik `(employee_id, work_date)`.

**`attendance_events`** — jejak mentah setiap punch + bukti.
`client_event_id`, `attendance_day_id`, `branch_id`, `event_type`, `source`,
`occurred_at` (waktu perangkat), `client_occurred_at`, `latitude`, `longitude`,
`accuracy_m`, `distance_m` (dihitung server), `is_inside_geofence`,
`is_offline_sync`, `webauthn_credential_id`, `webauthn_verified`,
`device_label`, `photo_path`, `notes`, `created_by`.
Unik `(employee_id, client_event_id)` → idempoten saat antrian offline dikirim
ulang. **Baris tabel ini permanen**: trigger menolak UPDATE dan DELETE.

**`visits`** — kunjungan lapangan.
`attendance_day_id`, `seq` (> 0), `client_name`, `client_address`, `purpose`,
`latitude`, `longitude`, `accuracy_m`, `distance_m`, `started_at`, `ended_at`,
`duration_minutes`, `status` (`ongoing`/`completed`/`cancelled`), `notes`,
`photo_path`, `check_out_photo_path`.
Unik `(attendance_day_id, seq)` → urutan inilah yang tampil sebagai timeline
**Kantor → Kunjungan 1 → 2 → … → Kantor**.

### 5.4 Cuti (5 tabel)

**`leave_types`** — jenis cuti per perusahaan.
`code`, `name`, `is_paid`, `deducts_balance`, `requires_document`,
`max_days_per_request`, `is_active`. Unik `(company_id, code)`.
Default saat perusahaan dibuat: `annual` (Cuti Tahunan), `sick` (Cuti Sakit,
wajib dokumen, tidak memotong saldo), `permit` (Izin).

**`leave_policies`** — hak cuti berversi.
`leave_type_id`, `effective_from`/`effective_to`, `entitlement_days` (default 12),
`accrual_method` (`annual_grant`/`monthly_prorate`), `min_service_months`
(default 12), `max_carry_over_days`, `carry_over_expiry_months`,
`allow_negative_balance`, `legal_reference`.
Unik `(leave_type_id, effective_from)`.

**`leave_balances`** — rekap saldo per tahun (cepat dibaca).
`entitled_days`, `carried_over_days`, `used_days`, `pending_days`,
`expired_days`, `adjustment_days`, dan `remaining_days` (generated):
`entitled + carried_over + adjustment − used − pending − expired`.
Unik `(employee_id, leave_type_id, balance_year)`.

**`leave_requests`** — pengajuan cuti.
`employee_id`, `leave_type_id`, `approver_id` (snapshot atasan saat diajukan),
`start_date`, `end_date`, `working_days` (dihitung server: hanya hari kerja),
`balance_year`, `reason`, `status`, `submitted_at`, `decided_at`,
`decision_note`, `attachment_path`, `replaces_request_id`.
`end_date >= start_date`; `working_days > 0`.

**`leave_ledger`** — buku besar mutasi saldo (bisa diaudit).
`leave_request_id`, `balance_year`, `entry_type`, `days`, `note`, `created_by`.
Konvensi tanda: negatif mengurangi sisa, positif menambah.
Alur: `reserve −5` saat diajukan → `consume −5` + `release +5` saat disetujui
(total tetap −5) → atau `release +5` saat ditolak/dibatalkan.

### 5.5 Lembur (3 tabel)

**`overtime_rules`** — tarif dan batas, mengikat PP 35/2021.
`work_pattern` (`five_day`/`six_day`), `effective_from`/`effective_to`,
`hourly_divisor` (default 173), `workday_multipliers` (`{1.5,2}`),
`rest_day_multipliers` (5 hari: `{2×8, 3, 4, 4, 4}`), `max_hours_per_day`
(default 4), `max_hours_per_week` (default 18), `legal_reference`.
Unik `(company_id, work_pattern, effective_from)`.

**`overtime_requests`** — perintah kerja lembur + persetujuan karyawan.
`employee_id`, `approver_id`, `work_date`, `planned_minutes` (1–720),
`actual_minutes` (0–1440), `reason`, `status`, `consent_at`, `decided_at`,
`decision_note`, `created_by`.

**`overtime_calculations`** — hasil hitung yang dibekukan.
`attendance_day_id`, `overtime_request_id`, `rule_id`, `work_date`, `day_type`,
`minutes`, `hourly_rate`, `total_multiplier`, `amount`, `hours_detail` (jsonb
rincian per jam), `exceeds_daily_limit`, `exceeds_weekly_limit`, `computed_at`.
Unik `(attendance_day_id, overtime_request_id)`.

### 5.6 Payroll (2 tabel)

**`payroll_periods`** — periode gaji.
`period_start`, `period_end`, `status` (`draft`/`locked`/`paid`), `locked_at`,
`locked_by`, `created_by`. `period_end >= period_start`.
Periode tidak boleh bertumpang tindih (dijaga trigger + advisory lock), dan
`locked` hanya bisa maju ke `paid`, tidak bisa dibuka kembali.

**`payroll_items`** — slip gaji per karyawan, angka final.
`period_id`, `employee_id`, `compensation_id`, `base_salary`, `fixed_allowance`,
`overtime_amount`, `attendance_deduction`, `leave_deduction`, `other_earnings`,
`other_deductions`, `gross_amount` (generated), `net_amount` (generated),
`currency`, `detail` (jsonb rincian per hari).
Unik `(period_id, employee_id)`.

### 5.7 Penagihan (6 tabel)

**`platform_settings`** — identitas penerbit invoice, **satu baris** saja
(`id boolean primary key default true check (id)`).
`company_name`, `company_address`, `tax_id`, `bank_account`, `tax_percent`
(default 11), `invoice_due_days` (default 14), `invoice_prefix` (default `INV`),
`default_currency`.

**`plans`** — paket langganan.
`code` (unik), `name`, `price_per_employee`, `currency`, `min_seats` (default 6),
`free_seats` (default 5), `features` (jsonb), `is_active`, `sort_order`.
Isi awal: Standard 12.500, Pro 20.000, Enterprise 30.000 per karyawan/bulan.

**`subscriptions`** — langganan tenant.
`plan_id`, `status` (`trial`/`active`/`past_due`/`suspended`/`cancelled`),
`billing_cycle` (`monthly`/`semiannual`/`annual`), `price_per_employee`
(harga khusus tenant), `seats`, `discount_percent`, `trial_ends_at`,
`current_period_start`, `current_period_end`, `cancelled_at`, `notes`.
Satu tenant hanya boleh punya satu langganan aktif (unique index parsial).

**`invoices`** — tagihan, seluruh kolomnya snapshot.
`invoice_number` (unik, dari sequence), `subscription_id`, `period_start`,
`period_end`, `seats`, `billable_seats`, `unit_price`, `subtotal`,
`discount_percent`, `discount_amount`, `tax_percent`, `tax_amount`, `total`,
`currency`, `status`, `issued_at`, `due_at`, `sent_at`, `paid_at`, `notes`.
Unik `(company_id, period_start, period_end)`; periode tidak boleh tumpang
tindih dengan invoice non-`void`.

**`invoice_items`** — rincian baris invoice.
`invoice_id`, `description`, `quantity`, `unit_price`, `amount`, `sort_order`.

**`payments`** — pembayaran manual atau gateway.
`invoice_id`, `amount` (> 0), `method` (`bank_transfer`/`cash`/`gateway`),
`reference_no`, `proof_path`, `status` (`pending_verification`/`verified`/
`rejected`), `note`, `verified_by`, `verified_at`, `paid_at`, `created_by`.
Pembayaran melebihi sisa tagihan atau untuk invoice lunas/void ditolak.

### 5.8 Platform, inbox, audit (5 tabel)

**`platform_admins`** — owner/pengelola platform.
`user_id` (PK, → `auth.users`), `full_name`, `email`, `is_active`.
Tidak punya baris di `employees`.

**`audit_log`** — jejak akses dan perubahan penting.
`actor_user_id`, `actor_is_superadmin`, `company_id`, `action`, `table_name`,
`record_id`, `metadata` (jsonb), `ip`, `created_at`.
Hanya bisa dibaca superadmin; penulisan hanya dari fungsi `SECURITY DEFINER`.

**`activation_attempts`** — jejak percobaan aktivasi (migrasi 0015).
`id` (bigint identity), `email`, `ip_hash`, `code_hash`, `succeeded`,
`created_at`. Dipakai alur aktivasi untuk membatasi tebakan kode 6 angka
(brute force). Tanpa policy RLS: hanya ditulis dan dibaca fungsi
`SECURITY DEFINER`, dengan indeks pada `created_at`, `lower(email)`, dan
`ip_hash` untuk hitungan percobaan terakhir per email/IP.

**`notifications`** — inbox tunggal untuk tagihan, pengumuman, dan approval.
`company_id` (boleh NULL untuk pengumuman platform), `audience`
(`company_admin`/`all`/`user`), `user_id`, `type` (`invoice`/`system`/
`announcement`/`approval`), `title`, `body`, `ref_table`, `ref_id`, `created_by`.
`audience = 'user'` wajib punya `user_id`.

**`notification_reads`** — status baca per pengguna.
PK gabungan `(notification_id, user_id)` + `read_at`. Dipisah dari
`notifications` karena satu pengumuman dibaca banyak orang pada waktu berbeda.

---

## 6. Fungsi bantu di schema `app` (35)

Semua `SECURITY DEFINER`, `STABLE`, dan memakai `search_path` tetap.

**Identitas & peran**

| Fungsi | Kegunaan |
|---|---|
| `app.current_employee_id()` | ID karyawan milik user yang login. |
| `app.current_company_id()` | ID perusahaan milik user yang login. |
| `app.is_superadmin()` | Apakah user terdaftar aktif di `platform_admins`. |
| `app.current_role()` | Peran tenant user (`app.member_role`). |
| `app.is_company_admin()` | Peran = `company_admin`. |
| `app.can_manage_hr()` | Peran `hr_admin` atau `company_admin`. |
| `app.can_view_employee(id)` | Diri sendiri, atasan langsung, kepala divisi, atau HR. |
| `app.can_approve_for(id)` | Boleh memutuskan pengajuan karyawan tersebut. |

**Perhitungan**

| Fungsi | Kegunaan |
|---|---|
| `app.haversine_m(lat1,lng1,lat2,lng2)` | Jarak meter antara dua koordinat. |
| `app.work_date_for(company, at, shift)` | Tanggal kerja menurut zona waktu; shift malam tetap milik tanggal mulai. |
| `app.is_working_day(company, employee, date)` | Cek libur nasional → pengecualian jadwal → pola `work_days`. |
| `app.hourly_wage(employee, date)` | Upah sejam = `monthly_wage / 173`. |

**Operasional internal**

| Fungsi | Kegunaan |
|---|---|
| `app.set_updated_at()` | Trigger pengisi `updated_at`. |
| `app.notify(...)` | Membuat baris `notifications`. |
| `app.ensure_leave_balance(...)` | Membuat/mengambil baris saldo cuti (dikunci `FOR UPDATE`). |
| `app.seed_company_defaults(company_id)` | Data awal perusahaan: shift, kebijakan, jenis cuti, aturan lembur. |
| `app.slugify(text)` | Ubah nama jadi slug huruf kecil tanpa spasi; bukan pengenal unik, akhiran diurus pemanggil. |
| `app.generate_invite_code()` | Kode aktivasi 6 angka; hanya hash-nya yang disimpan di `employee_invites`. |
| `app.seed_shift_templates(company_id)` | Template jam kerja bawaan: Reguler (Sen–Jum 08–17) dan Shift Pagi/Siang/Malam; tidak menimpa yang sudah diubah. |
| `app.seed_shift_templates_on_company()` | Trigger: menyiapkan template shift otomatis saat perusahaan baru dibuat. |

**Penjaga (trigger)**

| Fungsi | Menolak |
|---|---|
| `app.guard_employee_write()` | Pindah tenant, ubah `role`/`user_id` oleh selain admin. |
| `app.guard_attendance_event()` | UPDATE/DELETE jejak absensi mentah. |
| `app.guard_closed_attendance_day()` | Ubah hari absensi yang sudah ditutup. |
| `app.guard_payroll_period_overlap()` | Periode gaji bertumpang tindih. |
| `app.guard_locked_payroll_period()` | Buka/ubah/hapus periode `locked`/`paid`. |
| `app.guard_locked_payroll_item()` | Ubah item gaji di periode terkunci. |
| `app.guard_invoice_overlap()` | Invoice dengan periode bertumpang tindih. |
| `app.default_attendee_flag()` | Mengisi `is_attendee`; admin perusahaan otomatis ditandai tidak ikut absen. |
| `app.block_non_attendee_punch()` | Absensi untuk karyawan yang ditandai tidak ikut absen. |

**Atasan otomatis (divisi)**

| Fungsi | Kegunaan |
|---|---|
| `app.department_supervisor(company, department)` | Supervisor satu divisi: kepala divisi, atau karyawan aktif berperan `supervisor` di divisi itu. |
| `app.department_upper(company, head)` | Atasan bagi kepala divisi: HR lebih dulu, lalu admin perusahaan. |
| `app.sync_department_supervisor(company, department)` | Menyamakan atasan semua anggota divisi dengan supervisor divisi itu. |
| `app.set_employee_supervisor()` | Trigger yang mengisi `employees.supervisor_id` dari divisinya. |
| `app.after_employee_department_change()` | Trigger setelah divisi karyawan berubah: atasan ikut disesuaikan. |
| `app.after_department_head_change()` | Trigger setelah kepala divisi berubah: anggota divisi ikut disesuaikan. |

---

## 7. RPC publik (37)

Semua `SECURITY DEFINER` dan mengembalikan `jsonb` (kecuali
`rpc_platform_overview` yang mengembalikan tabel). Semua memeriksa pelaku
sendiri; RLS bukan satu-satunya penjaga. Tiga RPC aktivasi dan pendaftaran
(`rpc_verify_invite`, `rpc_activate_invite`, `rpc_register_company`) hanya boleh
dipanggil `service_role` lewat Edge Function, tidak pernah dari browser.

### Absensi & kunjungan

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_punch` | `client_event_id`, `event_type`, `lat`, `lng`, `accuracy_m`, `branch_id`, `credential_id`, `client_occurred_at`, `source`, `device_label`, `photo_path`, `notes` | Karyawan untuk dirinya |
| `rpc_start_visit` | `client_event_id`, `lat`, `lng`, `accuracy_m`, `client_name`, `client_address`, `purpose`, `photo_path` | Karyawan lapangan |
| `rpc_end_visit` | `client_event_id`, `visit_id`, `lat`, `lng`, `accuracy_m`, `notes`, `photo_path` | Pemilik kunjungan |
| `rpc_day_timeline` | `employee_id`, `work_date` | Diri sendiri / atasan / HR |
| `rpc_correct_attendance_day` | `attendance_day_id`, `day_status`, `late_minutes`, `early_leave_minutes`, `overtime_minutes`, `note` | HR; dicatat di `audit_log` |
| `rpc_record_attendance_day` | `employee_id`, `work_date`, `day_status`, `late_minutes`, `early_leave_minutes`, `overtime_minutes`, `note` | HR; membuat catatan walau tanggal itu belum punya data, dicatat di `audit_log` |

### Karyawan & aktivasi

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_create_employee` | `employee` (`full_name`, `email`, `phone`, `position`, `role`, `branch_id`, `shift_id`, `department_name`) | HR / admin perusahaan; karyawan belum punya akun login |
| `rpc_create_invite` | `employee_id` | HR / admin perusahaan; kode 6 angka hanya muncul sekali |
| `rpc_revoke_invite` | `invite_id` | HR / admin perusahaan; membatalkan kode yang belum dipakai |
| `rpc_verify_invite` | `code`, `email`, `ip_hash` | Edge Function `activate-account` (`service_role`); memeriksa kode dan membatasi 8 percobaan/15 menit |
| `rpc_activate_invite` | `code`, `user_id`, `email` | Edge Function `activate-account` (`service_role`); menautkan akun Auth ke karyawan |
| `rpc_register_company` | `company`, `admin`, `user_id`, `plan_code`, `billing_cycle` | Edge Function `register-company` (`service_role`); perusahaan + admin pertama + langganan percobaan |
| `rpc_set_employee_attendee` | `employee_id`, `is_attendee` | Admin perusahaan; menentukan ikut absen dan seat berbayar |

### Jadwal & shift

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_save_shift` | `shift` (`id`, `name`, `code`, `start_time`, `end_time`, `break_minutes`, `late_tolerance_minutes`, `work_days`, `branch_id`, `is_default`, `is_active`) | HR / admin perusahaan |
| `rpc_set_employee_shift` | `employee_id`, `shift_id` | HR / admin perusahaan |
| `rpc_save_shift_assignment` | `assignment` (`employee_id`, `work_date`, `shift_id`, `is_day_off`, `note`) | Supervisor / HR / admin |
| `rpc_clear_shift_assignment` | `employee_id`, `work_date` | Supervisor / HR / admin |
| `rpc_seed_shift_templates` | — | HR / admin perusahaan; menyiapkan ulang template bawaan tanpa menimpa yang sudah diubah |
| `rpc_save_department` | `name`, `id` | HR / admin perusahaan; kepala divisi ikut menentukan atasan |
| `rpc_save_branch` | `branch` (`id`, `name`, `address`, `latitude`, `longitude`, `geofence_radius_m`, `timezone`, `is_head_office`, `is_active`) | HR / admin perusahaan; cabang pertama otomatis kantor pusat |

### Cuti

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_submit_leave` | `leave_type_id`, `start_date`, `end_date`, `reason`, `attachment_path` | Karyawan |
| `rpc_decide_leave` | `request_id`, `approve`, `note` | Atasan terkait atau HR |
| `rpc_cancel_leave` | `request_id` | Pemohon, selama belum final |
| `rpc_adjust_leave_balance` | `employee_id`, `leave_type_id`, `year`, `delta_days`, `note` | HR; saldo tidak boleh minus |

### Lembur

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_request_overtime` | `work_date`, `planned_minutes`, `reason`, `consent` | Karyawan |
| `rpc_decide_overtime` | `request_id`, `approve`, `note` | Atasan terkait atau HR |
| `rpc_compute_overtime` | `attendance_day_id` | Atasan/HR; menyimpan hasil beku |
| `rpc_complete_overtime` | `request_id`, `actual_minutes` | Atasan terkait atau HR; catat menit aktual lalu hitung upah |

### Payroll

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_generate_payroll` | `period_start`, `period_end` | HR |
| `rpc_set_payroll_period_status` | `period_id`, `status` (`locked`/`paid`) | HR |
| `rpc_delete_payroll_period` | `period_id` | HR, hanya status `draft` |

### Penagihan & platform

| Fungsi | Parameter | Siapa |
|---|---|---|
| `rpc_generate_invoice` | `company_id`, `period_start`, `period_end` | Superadmin |
| `rpc_send_invoice` | `invoice_id` | Superadmin; membuat notifikasi |
| `rpc_record_payment` | `invoice_id`, `amount`, `method`, `proof_path`, `reference_no` | Admin perusahaan / superadmin |
| `rpc_verify_payment` | `payment_id`, `verified`, `note` | Superadmin |
| `rpc_platform_overview` | — | Superadmin; tercatat di `audit_log` |
| `rpc_mark_notification_read` | `notification_id` | Pengguna penerima |

---

## 8. Matriks akses (RLS)

Keterangan: **B** = boleh baca, **T** = boleh tambah/ubah, **H** = boleh hapus,
**—** = tidak ada jalur tulis lewat API, hanya lewat RPC.

| Domain | Karyawan | Supervisor | HR | Admin perusahaan | Superadmin |
|---|---|---|---|---|---|
| `companies` | B sendiri | B sendiri | B sendiri | B + T sendiri | B semua + tambah |
| `branches` | B | B | B + T | B + T + H | B semua |
| `departments` | B | B | B + T | B + T + H | B semua |
| `employees` | B diri sendiri | B bawahannya | B semua + T | B semua + T | — |
| `employee_compensations` | B sendiri | — | B semua + T | B semua + T | — |
| `webauthn_credentials` | B/T sendiri | B sendiri | B semua, H | B semua, H | — |
| `employee_invites` | — | — | B status undangan | B status undangan | B semua |
| `shifts`, `holidays`, `attendance_policies`, `overtime_rules`, `leave_types`, `leave_policies` | B | B | B + T | B + T + H | — |
| `shift_assignments` | B | B + T + H | B + T + H | B + T + H | — |
| `attendance_days`, `attendance_events`, `visits` | B sendiri | B bawahannya | B semua | B semua | — |
| `leave_balances`, `leave_ledger` | B sendiri | — | B semua | B semua | — |
| `leave_requests` | B sendiri | B bawahannya | B semua | B semua | — |
| `overtime_requests` | B sendiri | B bawahannya | B semua | B semua | — |
| `overtime_calculations` | B sendiri | B bawahannya | B semua | B semua | — |
| `payroll_items` | B slip sendiri | — | B semua | B semua | — |
| `payroll_periods` | — | — | B | B | — |
| `plans` | B (juga anon) | B | B | B | B + T + H |
| `subscriptions`, `invoices`, `invoice_items`, `payments` | — | — | — | B (admin) | B + T + H |
| `platform_admins` | — | — | — | — | B + T + H (diri sendiri: B) |
| `audit_log`, `platform_settings` | — | — | — | — | B (+ T untuk settings) |
| `notifications` | B sesuai audience | B | B + T | B + T + H | B semua + T + H |
| `notification_reads` | B/T/H sendiri | B/T/H sendiri | B/T/H sendiri | B/T/H sendiri | — |

Catatan penting:
- `employee_invites` tidak punya policy tulis; perubahan hanya lewat RPC, dan
  kolom `code_hash` tidak di-grant ke `authenticated` maupun `anon`.
- `activation_attempts` dan `webauthn_challenges` **tanpa policy sama sekali**;
  keduanya hanya dibaca/ditulis `service_role` (fungsi aktivasi dan Edge
  Function `webauthn-register`).
- Tabel **tanpa policy tulis sama sekali**: `attendance_days`,
  `attendance_events`, `visits`, `leave_balances`, `leave_requests`,
  `leave_ledger`, `overtime_requests`, `overtime_calculations`,
  `payroll_periods`, `payroll_items`, `payments`, `audit_log`.
- `employees` tidak punya policy DELETE — karyawan keluar cukup
  `is_active = false`.
- Semua policy hanya untuk role `authenticated`; `plans` juga terbuka untuk
  `anon` (halaman harga publik).

---

## 9. Aturan yang dijaga trigger

1. **Karyawan tidak bisa berpindah tenant.** `company_id` tidak boleh berubah.
2. **Peran tidak bisa dinaikkan sendiri.** Hanya `company_admin`/superadmin yang
   boleh mengubah `role`, `user_id`, atau membuat akun berperan `hr_admin`/
   `company_admin`.
3. **Jejak absensi permanen.** `attendance_events` tidak bisa diubah/dihapus;
   koreksi dilakukan dengan menambah event baru.
4. **Hari absensi terkunci tidak bisa diubah** setelah `is_closed = true`.
5. **Periode gaji dan invoice tidak boleh bertumpang tindih**, dijaga
   `pg_advisory_xact_lock` + pengecekan rentang tanggal.
6. **Slip gaji lama aman.** Periode `locked`/`paid` tidak bisa diubah, dibuka,
   atau dihapus; item gajinya juga terkunci.
7. **Admin perusahaan tidak ikut absensi.** Saat dibuat, `is_attendee` diisi
   otomatis `false` untuk `company_admin`, dan pencatatan absensi untuk karyawan
   yang tidak ikut absen ditolak.
8. **Atasan otomatis dari divisi.** `supervisor_id` diisi dari supervisor divisi
   dan diselaraskan ulang saat karyawan pindah divisi/peran atau kepala divisi
   berganti — tidak diisi manual.
9. **Perusahaan baru langsung punya jam kerja.** Trigger `AFTER INSERT` pada
   `companies` menyiapkan template Reguler dan Shift Pagi/Siang/Malam.
10. **Semua waktu `updated_at` otomatis.**

---

## 10. Aturan hitung

### Lembur (PP 35/2021)

```
upah sejam      = monthly_wage / 173
hari kerja      = jam ke-1 × 1,5 ; jam berikutnya × 2
hari istirahat  = 8 jam pertama × 2 ; jam ke-9 × 3 ; jam 10–12 × 4
batas           = 4 jam/hari dan 18 jam/minggu
```

Pengali bersifat **berjenjang per jam**, bukan rata. Tiga jam lembur di hari
kerja = 1,5 + 2 + 2 = **5,5×**, dan rinciannya disimpan di
`overtime_calculations.hours_detail`. Istirahat tidak dipotong dari lembur;
istirahat hanya mengurangi `worked_minutes`.

### Cuti

```
sisa = entitled + carried_over + adjustment − used − pending − expired
```

Hak default 12 hari kerja setelah 12 bulan (Pasal 79 UU 13/2003; Pasal 118 ayat
(5) UU 27/2026). `working_days` dihitung server: akhir pekan dan hari libur
perusahaan tidak dihitung.

### Payroll

```
gross = base_salary + fixed_allowance + overtime_amount + other_earnings
net   = gross − attendance_deduction − leave_deduction − other_deductions
```

- `base_salary`/`fixed_allowance` diambil dari `employee_compensations` yang
  berlaku pada periode.
- `overtime_amount` dijumlahkan dari `overtime_calculations`.
- Potongan kehadiran memakai `attendance_policies` per tanggal kerja.
- Potongan cuti hanya untuk `leave_types.is_paid = false`.
- Upah sehari untuk potongan = `monthly_wage / 30`.

### Invoice

`seats` = jumlah karyawan aktif yang `is_attendee` (admin perusahaan tidak ikut
dihitung).

```
billable_seats = max(min_seats, seats) − free_seats   (tidak negatif)
subtotal       = billable_seats × unit_price
diskon         = terbesar antara diskon negosiasi dan diskon komitmen
                 (tahunan 5%, semesteran 3%) — tidak ditumpuk
pajak          = (subtotal − diskon) × tax_percent
total          = subtotal − diskon + pajak
```

Contoh pada uji: 4 karyawan, minimum 6 seat, gratis 5 → 1 seat × 12.500 =
12.500; pajak 11% = 1.375; total **13.875**.

---

## 11. Kode error domain

Kelas `P0` sengaja tidak dipakai karena `P0004` adalah `assert_failure` dan tidak
tertangkap `EXCEPTION WHEN OTHERS`. Skema memakai kelas `45xxx`.

| Kode | Arti |
|---|---|
| `42501` | Tidak berhak / harus login |
| `22023` | Nilai tidak valid (tanggal, nominal, jam perangkat) |
| `45002` | Di luar radius cabang / titik cabang belum diatur |
| `45003` | Akurasi GPS terlalu rendah |
| `45004` | Verifikasi biometrik tidak valid (perangkat belum terdaftar) |
| `45005` | Belum absen masuk / belum ada data absensi hari ini |
| `45006` | Data tidak ditemukan |
| `45007` | Sisa cuti tidak mencukupi |
| `45008` | Belum ada atasan/HR yang bisa menyetujui |
| `45009` | Status tidak mengizinkan (sudah final, terkunci, tumpang tindih, absen dobel) |
| `45010` | Aturan lembur belum diatur |
| `45011` | Langganan aktif tidak ditemukan |

---

## 12. Urutan migrasi dan status

| # | Berkas | Isi | Status di db-absen |
|---|---|---|---|
| 0001 | `0001_extensions_and_enums.sql` | schema `app`, 10 enum, `set_updated_at` | ✅ |
| 0002 | `0002_org.sql` | perusahaan, cabang, divisi, karyawan, gaji, WebAuthn | ✅ |
| 0003 | `0003_helpers.sql` | 12 fungsi bantu | ✅ |
| 0004 | `0004_schedule.sql` | shift, penugasan, hari libur | ✅ |
| 0005 | `0005_attendance.sql` | kebijakan, rekap hari, event, kunjungan | ✅ |
| 0006 | `0006_leave.sql` | jenis, kebijakan, saldo, pengajuan, ledger | ✅ |
| 0007 | `0007_overtime.sql` | aturan, pengajuan, hasil hitung lembur | ✅ |
| 0008 | `0008_payroll.sql` | periode, item, 3 RPC payroll | ✅ |
| 0009 | `0009_billing.sql` | pengaturan, paket, langganan, invoice, pembayaran | ✅ |
| 0010 | `0010_platform_inbox_audit.sql` | platform admin, audit, notifikasi | ✅ |
| 0011 | `0011_rls.sql` | 90 policy RLS + grant | ✅ |
| 0012 | `0012_rpc_operations.sql` | absen, kunjungan, cuti, lembur, koreksi | ✅ |
| 0013 | `0013_billing_rpc.sql` | invoice, pembayaran, panel owner | ✅ |
| 0014 | `0014_defaults.sql` | paket, pengaturan, seed per perusahaan | ✅ |
| 0015 | `0015_activation.sql` | undangan aktivasi, pembatas percobaan, 4 RPC kode aktivasi | ✅ |
| 0016 | `0016_register_company.sql` | pendaftaran perusahaan + admin pertama | ✅ |
| 0017 | `0017_branches.sql` | cabang (geofence, kantor pusat) + tambah karyawan | ✅ |
| 0018 | `0018_plan_choice.sql` | paket dan siklus penagihan saat pendaftaran | ✅ |
| 0019 | `0019_shift_templates.sql` | template jam kerja reguler & shift, jam kerja per karyawan | ✅ |
| 0020 | `0020_shift_schedule.sql` | jadwal shift / libur per tanggal (supervisor, HR) | ✅ |
| 0021 | `0021_webauthn_challenges.sql` | tantangan pendaftaran sidik jari (khusus Edge Function) | ✅ |
| 0022 | `0022_attendee_flag.sql` | penanda ikut absen / seat berbayar; admin perusahaan dikecualikan | ✅ |
| 0023 | `0023_division_supervisor.sql` | atasan otomatis dari supervisor divisi + `rpc_save_department` | ✅ |
| 0024 | `0024_create_employee_department.sql` | tambah karyawan sekaligus divisinya | ✅ |
| 0025 | `0025_record_attendance_day.sql` | koreksi absensi HR, termasuk membuat catatan untuk tanggal tanpa data | ✅ |
| 0026 | `0026_overtime_completion.sql` | selesaikan lembur disetujui: catat menit aktual + hitung upah | ✅ |

Proyek Supabase aktif: **db-absen** (`mrgkjfpqdcrfpzvygrzo`, PostgreSQL 17,
region ap-south-1). Verifikasi ulang: 36 tabel, 36 RLS aktif, 91 policy,
72 fungsi (35 `app` + 37 RPC), 10 enum, 3 paket, 1 baris `platform_settings`.

---

## 13. Yang belum ada

Skema ini murni database. Belum termasuk:

- Antarmuka HTML/CSS/JS mobile-first.
- Verifikasi signature WebAuthn saat absen. Pendaftaran perangkat sudah lewat
  Edge Function `webauthn-register`, tetapi `rpc_punch` baru memeriksa bahwa
  kredensial terdaftar dan belum dicabut, belum memeriksa tanda tangan.
- Pembuatan PDF invoice.
- Penjadwalan otomatis invoice bulanan (`pg_cron`).
- Notifikasi email/WhatsApp (tabel `notifications` sudah siap).
- Data awal tenant: akun login pertama, `platform_admins`, perusahaan, dan
  cabang beserta koordinatnya.

---

## 14. Edge Function (Deno)

Ada tiga Edge Function yang menempel pada database ini. Aturan bisnis tetap
di RPC; function hanya menjembatani Supabase Auth dan WebAuthn, karena hanya
di server kunci `service_role` boleh dipakai.

| Slug | Tugas | `verify_jwt` | Source di repo | Status di db-absen |
|---|---|---|---|---|
| `activate-account` | kode aktivasi → akun login | `false` | `functions/activate-account/index.ts` | ACTIVE v1 |
| `register-company` | wizard daftar → perusahaan + admin | `false` | `functions/register-company/index.ts` | ACTIVE v3 |
| `webauthn-register` | challenge + simpan public key perangkat | `true` | **belum ada** | ACTIVE v1 |

Semua function memakai `POST` JSON, membalas `OPTIONS` dengan `ok`, menolak
method lain dengan 405, dan mengirim `Access-Control-Allow-Origin: *` serta
`Cache-Control: no-store`. Balasan gagal selalu berbentuk `{ code, message }`
dengan kode domain `45xxx` dari bagian 11.

Variabel lingkungan yang tersedia otomatis di Supabase: `SUPABASE_URL`,
`SUPABASE_SERVICE_ROLE_KEY`, `SUPABASE_ANON_KEY` (plus `SUPABASE_DB_URL`,
`SUPABASE_JWKS`, `SUPABASE_PUBLISHABLE_KEYS`, `SUPABASE_SECRET_KEYS`). Kunci
`service_role` tidak pernah dikirim ke browser.

### 14.1 `activate-account`

Endpoint `<SUPABASE_URL>/functions/v1/activate-account`, tanpa JWT karena
dipanggil `daftar.html` sebelum pengguna punya sesi.

- Kiriman: `{ code, email, password }`.
- Langkah: validasi bentuk → `rpc_verify_invite(p_code, p_email, p_ip_hash)` →
  `auth.admin.createUser` (email sudah dikonfirmasi) →
  `rpc_activate_invite(p_code, p_user_id, p_email)`.
- `p_ip_hash` = SHA-256 dari `"<service_role_key>:<ip>"`, jadi pembatasan
  8 percobaan per 15 menit bisa jalan tanpa menyimpan IP asli. IP diambil dari
  `x-forwarded-for`, `cf-connecting-ip`, atau `x-real-ip`.
- Balasan 200: `{ ok, employee_id, company_id, company_name, full_name, role,
  access_token, refresh_token, app_url? }` — sesi dikembalikan supaya karyawan
  tidak perlu masuk dua kali. `app_url` hanya terisi bila `APP_URL` di-set.
- Kegagalan: kode salah `400/45006`, kode terpakai atau kedaluwarsa
  `409/45009`, terlalu banyak percobaan `429/45009`, email sudah punya akun
  `409`, password lemah `400/22023`, kegagalan lain `500/45000`.
- Bila `rpc_activate_invite` ditolak setelah user Auth dibuat, user itu langsung
  dihapus lagi supaya tidak ada akun yatim.
- Deploy: `supabase functions deploy activate-account --no-verify-jwt`

### 14.2 `register-company`

Endpoint `<SUPABASE_URL>/functions/v1/register-company`, tanpa JWT karena
pendaftar belum punya akun.

- Kiriman: `{ company: { name, industry, headcount, city }, admin: { name,
  email, phone, password }, plan, billing_cycle }`.
- Validasi bentuk: nama perusahaan dan nama admin minimal 2 karakter,
  `headcount` bilangan bulat 1–5000, email berpola umum, nomor WhatsApp opsional
  dengan pola `^(\+?62|0)8[0-9]{7,13}$`, password minimal 10 karakter. `plan`
  default `standard`, `billing_cycle` default `monthly`; nilai yang tidak dikenal
  ditolak database.
- Langkah: `auth.admin.createUser` (email dikonfirmasi) →
  `rpc_register_company(p_company, p_admin, p_user_id, p_plan_code,
  p_billing_cycle)` yang membuat perusahaan `trial`, karyawan admin pertama,
  langganan percobaan, dan data awal perusahaan.
- Balasan 200: `{ ok, company_id, company_name, employee_id, full_name, role,
  plan, plan_name, billing_cycle, discount_percent, trial_ends_at,
  access_token, refresh_token }`.
- Bila RPC gagal, user Auth yang baru dibuat dihapus lagi.
- Deploy: `supabase functions deploy register-company --no-verify-jwt`

### 14.3 `webauthn-register`

Endpoint `<SUPABASE_URL>/functions/v1/webauthn-register`, dengan JWT
(`verify_jwt = true`): wajib header `Authorization: Bearer <access_token>` milik
karyawan yang sedang login. Dipanggil `app/assets/js/biometrik.js` dalam dua
langkah:

1. `{ "action": "options", "employeeId": "<uuid>" }` → balasan berisi
   `challenge` (base64url), `rp` (`{ name, id }`), dan `user`
   (`{ id: <base64url>, name, displayName }`). Server menyimpan challenge acak
   32 byte di `webauthn_challenges` beserta `origin`, `rp_id`, dan masa berlaku
   5 menit; tabel itu tanpa policy RLS dan hanya bisa ditulis `service_role`.
2. Perangkat membuat pasangan kunci dengan `navigator.credentials.create`,
   lalu klien mengirim `{ "action": "verify", "employeeId", "id", "rawId",
   "type", "response": { "clientDataJSON", "attestationObject" } }` (semua
   biner base64url). Server memverifikasi tantangan lalu menyimpan kredensial
   ke `webauthn_credentials` (`credential_id` unik, `public_key`, `sign_count`,
   `transports`, `aaguid`) dan menandai challenge `used_at`.

Parameter yang diminta klien: `ES256 (-7)` dan `RS256 (-257)`,
`authenticatorAttachment: platform`, `userVerification: required`,
`residentKey: preferred`, `attestation: none`, timeout 60 detik. Hanya public
key yang disimpan; data biometrik tidak pernah keluar dari perangkat.

Deploy: `supabase functions deploy webauthn-register` (JWT tetap diverifikasi,
jadi **tanpa** `--no-verify-jwt`).

Catatan: source function ini belum disimpan di repo, sehingga ringkasan di atas
disusun dari kontrak `app/assets/js/biometrik.js`, tabel migrasi 0002 dan 0021,
serta metadata deploy. Di db-absen sudah ada 1 baris di `webauthn_challenges`
dan 1 kredensial aktif, jadi alurnya pernah dipakai sungguhan. Verifikasi
signature saat absen tetap belum dikerjakan (lihat bagian 13).

Langkah pengisian awal ada di `README.md` (bagian "Cara memasang di Supabase").
