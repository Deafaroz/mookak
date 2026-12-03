# Skema Database Aplikasi Absensi (Supabase / PostgreSQL)

Skema lengkap untuk aplikasi absensi multi-tenant: sidik jari (WebAuthn) + GPS,
banyak cabang, sistem reguler & shift, karyawan lapangan dengan kunjungan,
cuti dengan approval atasan, lembur sesuai PP 35/2021, payroll, serta panel
owner dengan invoice per jumlah karyawan.

Seluruh berkas sudah dijalankan pada PostgreSQL 16 sungguhan dengan
`ON_ERROR_STOP=1`, termasuk uji fungsional dan uji isolasi RLS.

## Isi folder

```
supabase/
├─ migrations/
│  ├─ 0001_extensions_and_enums.sql   extension, schema app, enum domain
│  ├─ 0002_org.sql                    perusahaan, cabang, divisi, karyawan, gaji, WebAuthn
│  ├─ 0003_helpers.sql                fungsi bantu RLS, haversine, upah sejam
│  ├─ 0004_schedule.sql               shift, penugasan jadwal, hari libur
│  ├─ 0005_attendance.sql             kebijakan, rekap hari, event, kunjungan
│  ├─ 0006_leave.sql                  jenis, kebijakan, saldo, pengajuan, ledger
│  ├─ 0007_overtime.sql               aturan lembur, pengajuan, hasil hitung
│  ├─ 0008_payroll.sql                periode & item gaji (dibekukan)
│  ├─ 0009_billing.sql                paket, langganan, invoice, pembayaran
│  ├─ 0010_platform_inbox_audit.sql   platform admin, audit, notifikasi
│  ├─ 0011_rls.sql                    semua policy RLS + grant
│  ├─ 0012_rpc_operations.sql         absen, kunjungan, cuti, lembur
│  ├─ 0013_billing_rpc.sql            invoice, verifikasi bayar, panel owner
│  ├─ 0014_defaults.sql               paket, pengaturan, seed per perusahaan
│  ├─ 0015_activation.sql             kode aktivasi akun + batas percobaan
│  ├─ 0016_register_company.sql        pendaftaran perusahaan + tambah karyawan
│  ├─ 0017_branches.sql                cabang / lokasi kantor (titik absen)
│  ├─ 0018_plan_choice.sql             pilihan paket & siklus penagihan saat daftar
│  ├─ 0019_shift_templates.sql         template jam kerja reguler & shift
│  ├─ 0020_shift_schedule.sql          jadwal shift / libur per tanggal
│  ├─ 0021_webauthn_challenges.sql     tantangan pendaftaran sidik jari
│  ├─ 0022_attendee_flag.sql           penanda ikut absen / seat berbayar; admin dikecualikan
│  ├─ 0023_division_supervisor.sql     atasan otomatis dari supervisor divisi + rpc_save_department
│  ├─ 0024_create_employee_department.sql tambah karyawan sekaligus divisinya
│  ├─ 0025_record_attendance_day.sql   koreksi absensi HR untuk tanggal tanpa data
│  ├─ 0026_overtime_completion.sql     selesaikan lembur: menit aktual + upah
├─ functions/
│  ├─ activate-account/index.ts      Edge Function: kode -> akun login
│  ├─ register-company/index.ts      Edge Function: pendaftaran perusahaan
│  └─ webauthn-register/            Edge Function: sidik jari (source belum ada di repo)
├─ tests/
│  ├─ 0000_local_bootstrap.sql        stub auth Supabase untuk uji lokal
│  └─ smoke_test.sql                  uji fungsional + RLS
└─ verify_migrations.py               harness: jalankan semua di PostgreSQL lokal
```

## Cara memasang di Supabase

1. Buat project Supabase baru.
2. Jalankan migrasi **berurutan** lewat SQL Editor, atau:

   ```bash
   supabase link --project-ref <ref>
   supabase db push
   ```

3. Pastikan `platform_settings` dan `plans` sudah terisi (migrasi 0014).
4. Daftarkan akun owner Anda:

   ```sql
   insert into platform_admins (user_id, full_name, email)
   values ('<uuid dari auth.users>', 'Nama Anda', 'email@anda.id');
   ```

5. Buat cabang pertama **beserta koordinatnya**. Absen akan ditolak dengan
   pesan "Titik cabang belum diatur" selama cabang belum punya latitude,
   longitude, dan radius. Ini disengaja: geofence tidak boleh mati diam-diam.

6. Saat membuat perusahaan baru, panggil (sebagai superadmin, atau sebagai
   `company_admin` perusahaan tersebut):

   ```sql
   select app.seed_company_defaults('<company_id>');
   ```

   Ini membuat shift reguler 08:00–17:00, kebijakan kehadiran, jenis cuti,
   dan aturan lembur 5/6 hari. Fungsi ini menolak pemanggil dari perusahaan lain.

## Aktivasi akun karyawan (Edge Function)

Karyawan tidak didaftarkan dengan password oleh HR. HR hanya membuat data
karyawan, lalu menekan "Buat kode aktivasi" (`rpc_create_invite`). Kode 6 angka
hanya muncul **sekali** di layar HR untuk dikirim lewat WhatsApp/email; database
hanya menyimpan hash SHA-256-nya, berlaku 7 hari dan sekali pakai.

Karyawan membuka `daftar.html`, mengisi kode + email + password. Halaman itu
memanggil Edge Function `activate-account` yang:

1. memeriksa kode lewat `rpc_verify_invite` (sekaligus membatasi 8 percobaan
   salah per 15 menit per email/IP);
2. membuat user di Supabase Auth dengan email sudah dikonfirmasi;
3. memanggil `rpc_activate_invite` untuk menautkan `employees.user_id` dan
   menandai kode terpakai (atomik, kunci baris);
4. menghapus lagi user Auth bila langkah 3 ditolak, supaya tidak ada akun yatim;
5. mengembalikan sesi login agar karyawan tidak perlu masuk dua kali.

Pasang Edge Function-nya (butuh Supabase CLI):

```bash
supabase functions deploy activate-account --no-verify-jwt
```

`SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY`, dan `SUPABASE_ANON_KEY` sudah
tersedia otomatis di Edge Function. Kunci `service_role` **tidak boleh** masuk
ke `assets/js/config.js`; yang dipakai browser hanya kunci `anon`.

Catatan: `rpc_verify_invite` dan `rpc_activate_invite` sengaja hanya boleh
dipanggil `service_role`, dan `code_hash` tidak di-grant ke peran `authenticated`
sehingga tidak bisa dibaca lewat PostgREST.

## Pendaftaran perusahaan (Edge Function)

Wizard `daftar-perusahaan.html` mengirim data perusahaan + akun admin ke Edge
Function `register-company`, yang:

1. memvalidasi isian (nama, jumlah karyawan 1–5000, email, nomor WhatsApp,
   password minimal 10 karakter);
2. membuat akun admin di Supabase Auth (email langsung dikonfirmasi);
3. memanggil `rpc_register_company` untuk membuat perusahaan berstatus `trial`,
   karyawan admin pertama (`company_admin`), langganan percobaan 14 hari dengan
   paket dan siklus penagihan pilihan pendaftar, dan data awal perusahaan
   (shift, kebijakan kehadiran, cuti, aturan lembur);
4. menghapus akun Auth bila langkah 3 gagal, supaya tidak ada akun yatim;
5. mengembalikan sesi login agar admin langsung masuk ke halaman pengaturan
   cabang.

```bash
supabase functions deploy register-company --no-verify-jwt
```

Karena absensi memakai geofence per cabang, langkah pertama setelah mendaftar
adalah `admin/perusahaan.html`: menyimpan cabang beserta titik GPS dan radius
absennya (`rpc_save_branch`). Satu perusahaan boleh punya banyak cabang.
Cabang pertama otomatis menjadi kantor pusat, dan karyawan lama yang belum
punya cabang langsung ditempatkan di sana. Cabang yang masih berisi karyawan
aktif tidak bisa dinonaktifkan.

Pilihan paket di wizard: **Standard** (Rp12.500/staf/bulan), **Pro**
(Rp20.000), dan **Enterprise** (Rp30.000). Siklus penagihan bulanan tanpa
diskon, 6 bulan diskon 3%, atau tahunan diskon 5%; diskon berlaku per bulan.
Paket dan siklus disimpan di baris `subscriptions`, sehingga
`rpc_generate_invoice` memakai harga, minimum seat, dan diskon yang benar.
Semua perusahaan tetap mulai dengan percobaan 14 hari.

Setelah itu `admin/karyawan.html` dipakai untuk menambah karyawan
(`rpc_create_employee`, dengan pilihan cabang) dan membuat kode aktivasi untuk
mereka. Bila cabang tidak dipilih, karyawan masuk kantor pusat.

## Pendaftaran sidik jari (Edge Function `webauthn-register`)

`biometrik.js` mendaftarkan perangkat lewat Edge Function `webauthn-register`
yang berjalan dengan `verify_jwt = true` — pengguna harus sudah login karena
header `Authorization: Bearer <access_token>` wajib ada. Alurnya dua langkah:

1. `{ action: 'options', employeeId }` → server membuat challenge acak 32 byte,
   menyimpannya di `webauthn_challenges` (berlaku 5 menit, sekali pakai) dan
   mengembalikan `challenge`, `rp` (`{ name, id }`), serta `user`
   (`{ id, name, displayName }`) dalam base64url.
2. `{ action: 'verify', employeeId, id, rawId, type, response: {
   clientDataJSON, attestationObject } }` → server memeriksa jenis data, tantangan,
   asal aplikasi, dan domain `rp`; membaca `attestationObject` (CBOR) untuk
   mengambil kunci publik, menyimpannya ke `webauthn_credentials`, lalu menandai
   challenge terpakai sehingga tidak bisa dipakai dua kali.

Selain memeriksa JWT, function ini memastikan `employees.user_id` menunjuk akun
pemanggil. Perangkat yang diminta: authenticator platform (sidik jari/Face ID),
ES256 dan RS256, `userVerification: required`, `attestation: none`. Tabel
`webauthn_challenges` tanpa policy RLS dan hanya bisa ditulis `service_role`,
jadi isinya tidak terbaca lewat API publik.

```bash
supabase functions deploy webauthn-register
```

Berbeda dari dua function sebelumnya, perintah ini **tanpa**
`--no-verify-jwt`, karena sesi karyawan yang membuktikan identitas pemanggil.

Source `webauthn-register` belum tersimpan di repo; yang tersedia hanya versi
live di proyek db-absen. Untuk menariknya ke repo:

```bash
supabase functions download webauthn-register
```

## Ringkasan Edge Function

| Slug | Tugas | `verify_jwt` | Source di repo | Status di db-absen |
|---|---|---|---|---|
| `activate-account` | kode aktivasi → akun login | `false` | ya | ACTIVE v1 |
| `register-company` | pendaftaran perusahaan + admin | `false` | ya | ACTIVE v3 |
| `webauthn-register` | challenge + simpan kunci perangkat | `true` | belum | ACTIVE v1 |

Ketiganya `POST` JSON dengan CORS terbuka dan `Cache-Control: no-store`, serta
memakai kode error domain `45xxx` yang sama dengan RPC. Kunci
`service_role` hanya hidup di dalam function, tidak pernah di browser.

## Alur pemakaian sehari-hari

| Kebutuhan | Panggilan |
|---|---|
| Daftarkan perusahaan baru (server) | `rpc_register_company(company_json, admin_json, user_id, plan_code, billing_cycle)` |
| Simpan cabang / lokasi kantor (HR) | `rpc_save_branch(branch_json)` |
| Tambah karyawan (HR) | `rpc_create_employee(employee_json)` |
| Buat/batalkan kode aktivasi (HR) | `rpc_create_invite(employee_id)`, `rpc_revoke_invite(invite_id)` |
| Aktivasi akun (server) | `rpc_verify_invite(kode, email, ip_hash)` lalu `rpc_activate_invite(kode, user_id, email)` |
| Absen masuk/pulang | `rpc_punch(client_event_id, 'check_in'/'check_out', lat, lng, accuracy, ...)` |
| Mulai kunjungan lapangan | `rpc_start_visit(...)` lalu `rpc_end_visit(...)` |
| Timeline hari (Kantor → Kunjungan 1 → 2) | `rpc_day_timeline(employee_id, work_date)` |
| Ajukan cuti | `rpc_submit_leave(leave_type_id, start, end, reason)` |
| Batalkan pengajuan sendiri | `rpc_cancel_leave(request_id)` |
| Atasan memutuskan cuti | `rpc_decide_leave(request_id, approve, note)` |
| Koreksi absensi (HR) | `rpc_correct_attendance_day(day_id, status, late, early, overtime, note)` |
| Sesuaikan saldo cuti (HR) | `rpc_adjust_leave_balance(employee_id, leave_type_id, year, delta, note)` |
| Ajukan & putuskan lembur | `rpc_request_overtime(...)`, `rpc_decide_overtime(...)` |
| Hitung upah lembur | `rpc_compute_overtime(attendance_day_id)` |
| Terbitkan invoice (owner) | `rpc_generate_invoice(company_id, period_start, period_end)` |
| Kirim invoice ke inbox tenant | `rpc_send_invoice(invoice_id)` |
| Tenant bayar & owner verifikasi | `rpc_record_payment(...)`, `rpc_verify_payment(...)` |
| Panel owner | `rpc_platform_overview()` |

## Keputusan desain yang penting

**Multi-tenant lewat RLS, bukan JavaScript.** Setiap tabel membawa `company_id`.
Policy membatasi baris di database; menyaring di browser tidak dihitung sebagai
keamanan.

**Superadmin adalah jalur terpisah.** Owner ada di `platform_admins`, bukan
`employees` dengan role tertinggi. Akibatnya owner bisa melihat ringkasan tenant
dan tagihan, tetapi **tidak** otomatis membaca absensi karyawan. Setiap
pemanggilan `rpc_platform_overview` tercatat di `audit_log`.

**Absensi = rekap hari + event mentah.** `attendance_days` menyimpan hasil
(satu baris per karyawan per tanggal), `attendance_events` menyimpan setiap
punch beserta bukti GPS. Kunjungan lapangan memakai jalur data yang sama
sehingga tampilan timeline konsisten untuk karyawan kantor maupun lapangan.

**GPS dihitung server.** Klien hanya mengirim koordinat dan akurasi.
`rpc_punch` menghitung jarak (haversine), menolak di luar radius, menolak
akurasi buruk, dan memverifikasi kredensial WebAuthn sebelum mencatat.

**Sidik jari = WebAuthn.** Browser tidak memberi akses ke data sidik jari.
Yang disimpan hanya public key perangkat; verifikasi terjadi di perangkat.
Tabel `webauthn_credentials` menyimpan kunci, bukan template sidik jari.

**Idempoten untuk sinyal buruk.** `attendance_events` unik pada
`(employee_id, client_event_id)`. Antrian offline boleh dikirim ulang tanpa
menghasilkan absensi ganda — kiriman ulang dikenali sebelum validasi geofence,
karena HP bisa sudah berpindah lokasi saat antrian baru terkirim.

**Jam kejadian vs jam kirim.** `attendance_events.occurred_at` memakai waktu
perangkat (supaya absen offline tercatat pada jam sebenarnya), sementara
`created_at` mencatat kapan server menerimanya. Jam perangkat tidak dipercaya
mentah: waktu dari masa depan ditolak, kejadian lebih dari 72 jam lalu ditolak,
dan selisih lebih dari 15 menit dengan jam server ditandai `is_offline_sync`
untuk diperiksa HR. Mesin status juga menolak absen keluar tanpa absen masuk,
serta absen masuk/keluar dua kali pada hari yang sama.

**Tidak ada penulisan langsung ke data yang menentukan uang atau bukti.**
`attendance_days`, `attendance_events`, `visits`, `leave_balances`,
`leave_requests`, `leave_ledger`, `overtime_requests`, `overtime_calculations`,
dan `payments` tidak punya policy INSERT/UPDATE/DELETE sama sekali. Semuanya
lewat RPC `SECURITY DEFINER`; koreksi HR pun lewat RPC yang mencatat
`audit_log` (sebelum dan sesudah). `attendance_events` bahkan dijaga trigger:
tidak ada jalur yang bisa mengubah atau menghapusnya (penghapusan hanya terjadi
berantai saat perusahaan dihapus).

**Izin hapus dipisah dari izin ubah.** Tidak ada lagi policy `FOR ALL`, karena
di dalamnya termasuk DELETE dan hampir semua tabel memakai `ON DELETE CASCADE`.
Karyawan tidak bisa dihapus sama sekali (pakai `is_active = false`), supaya
riwayat absensi dan penggajiannya tidak ikut lenyap.

**Peran tidak bisa dinaikkan sendiri.** Trigger `app.guard_employee_write`
menolak perubahan `role`, `user_id`, dan `company_id` oleh selain
`company_admin`/superadmin. Tanpa ini, HR bisa menjadikan dirinya
`company_admin` lewat satu `update`.

**Periode tidak boleh bertumpang tindih.** Periode gaji dan invoice diperiksa
trigger; "1–31 Nov" dan "15 Nov–15 Des" tidak bisa hidup berdampingan,
sehingga tidak ada penggajian atau penagihan ganda untuk tanggal yang sama.

**Semua yang menyangkut uang dibekukan.** `invoices` menyimpan snapshot jumlah
karyawan dan harga satuan; `payroll_items` dan `overtime_calculations` menyimpan
hasil akhir. Kebijakan dan tarif diberi versi `effective_from`/`effective_to`,
sehingga mengubah kebijakan hari ini tidak mengubah slip gaji tahun lalu.

**Saldo cuti memakai buku besar.** `leave_balances` untuk pembacaan cepat,
`leave_ledger` untuk audit. Konvensi tandanya: negatif mengurangi sisa saldo,
positif menambah. Alurnya: `reserve -5` saat diajukan, lalu `consume -5` +
`release +5` saat disetujui (total tetap -5), atau `release +5` saat
ditolak/dibatalkan. Baris saldo dikunci (`FOR UPDATE`) saat pengajuan, supaya
dua klik cepat tidak sama-sama lolos dan membuat saldo minus.

**Lembur tidak dipotong istirahat.** Istirahat terjadi di tengah jam kerja,
bukan setelah jam pulang; memotongnya dari lembur membuat lembur 2 jam hanya
tercatat 1 jam. Istirahat hanya mengurangi `worked_minutes`.

**Lembur mengikat aturan, bukan selera tenant.** `overtime_rules` hanya boleh
mengikuti PP 35/2021: upah sejam = 1/173 × (gaji pokok + tunjangan tetap),
jam pertama 1,5×, jam berikutnya 2×, hari libur 2×/3×/4×, maksimum 4 jam sehari
dan 18 jam seminggu. Pengali bersifat berjenjang per jam — 3 jam di hari kerja
bernilai 5,5×, bukan 6× — sehingga hasil disimpan sebagai rincian per jam
(`hours_detail`), bukan hanya total menit.

## Aturan legal yang tertanam

| Aturan | Nilai | Dasar |
|---|---|---|
| Cuti tahunan | 12 hari kerja setelah 12 bulan | Pasal 79 UU 13/2003; Pasal 118 ayat (5) UU 27/2026 |
| Cuti bersama | tidak mengurangi cuti tahunan | Pasal 118 ayat (6) UU 27/2026 (berlaku 28 Okt 2026) |
| Batas lembur | 4 jam/hari, 18 jam/minggu | Pasal 26 PP 35/2021 |
| Upah lembur hari kerja | 1,5× lalu 2× | Pasal 31 ayat (1) PP 35/2021 |
| Persetujuan lembur | wajib | Pasal 28 PP 35/2021 |

Peraturan ketenagakerjaan berubah cukup sering (cuti bersama baru berubah pada
Oktober 2026). Skema ini menyimpan aturan sebagai data berversi supaya
penyesuaian tidak perlu mengubah kode. Tetap konsultasikan angka finalnya ke
konsultan HR — dokumen ini bukan nasihat hukum.

## Catatan teknis

- **Jangan memakai SQLSTATE kelas `P0`** untuk error domain. `P0004` adalah
  `assert_failure`, dan `EXCEPTION WHEN OTHERS` di PL/pgSQL sengaja **tidak**
  menangkapnya sehingga tidak bisa diuji maupun ditangani klien. Skema ini
  memakai kelas `45xxx` (user-defined) untuk error seperti geofence ditolak.
- Semua penulisan data operasional lewat fungsi `SECURITY DEFINER` yang
  memvalidasi pelaku, GPS, dan waktu. Tabel absensi, cuti, lembur, dan
  pembayaran tidak punya policy tulis sama sekali.
- Diskon invoice tidak ditumpuk: dipakai yang terbesar antara diskon negosiasi
  dan diskon komitmen periode (tahunan 5%, semesteran 3%).
- Pembayaran ditolak bila invoice sudah lunas/void atau nominalnya melebihi
  sisa tagihan, supaya kelebihan dana tidak tertelan diam-diam.
- Fungsi bantu ada di schema `app` agar tidak terekspos sebagai endpoint API.

## Yang belum termasuk

Layar HTML/CSS/JS ada di folder `../app`; folder ini tetap murni database.
Belum ada: verifikasi signature WebAuthn saat absen (`rpc_punch` baru memeriksa
bahwa kredensial terdaftar dan belum dicabut) — pendaftaran perangkat sendiri
sudah jalan lewat Edge Function `webauthn-register`; lalu pembuatan PDF invoice,
penjadwalan otomatis invoice bulanan (`pg_cron`), serta notifikasi
email/WhatsApp. Titik sambungnya sudah disiapkan (tabel
`notifications`, `audit_log`, `platform_settings`, dan RPC yang siap dipanggil).

## Verifikasi

```bash
python3 -m venv /tmp/pgenv && /tmp/pgenv/bin/pip install pgserver
XDG_RUNTIME_DIR=/tmp python3 verify_migrations.py --fresh
```

Hasil terakhir pada db-absen: **26 dari 26 berkas migrasi sudah diterapkan**,
36 tabel, 36 RLS aktif, 91 policy RLS, dan 72 fungsi (35 `app` + 37 RPC).
Uji fungsional mencakup geofence, akurasi GPS, biometrik, idempotensi offline,
urutan kunjungan, cuti + approval, pembatalan cuti, lembur 5,5×, invoice
(minimum seat + pajak), isolasi data antar peran, aktivasi akun dengan kode
6 angka (kode salah, batas 8 percobaan, kode sekali pakai, dan tautan akun ke
karyawan), serta pendaftaran perusahaan (status trial, langganan, data awal,
satu akun satu perusahaan, serta paket Pro + siklus tahunan yang tersimpan dan
dipakai invoice dengan diskon 5%), tambah karyawan oleh HR, serta cabang
(kantor pusat otomatis untuk cabang pertama, hanya satu kantor pusat, radius
absensi divalidasi, karyawan lama ditempatkan otomatis, dan cabang berisi
karyawan aktif tidak bisa dinonaktifkan).

Uji negatif (bagian 9 `smoke_test.sql`) memastikan yang **harus ditolak** benar
benar ditolak: HR menaikkan perannya sendiri, menghapus karyawan, memanggil
`seed_company_defaults` sebagai karyawan biasa, absen keluar tanpa absen masuk,
absen masuk dua kali, mengubah jejak GPS, membayar invoice yang sudah lunas,
membayar melebihi tagihan, dan membuat periode gaji yang bertumpang tindih.
