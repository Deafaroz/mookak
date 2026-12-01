# Alur Login & Aktivasi Akun

Pola yang dipilih: **admin membuat data karyawan, karyawan mengaktifkan akunnya
sendiri.** Admin tidak pernah membuat atau mengetahui password siapa pun.

---

## 1. Prinsip

1. Data karyawan (nama, cabang, divisi, atasan, peran, gaji) hanya bisa diisi
   admin — memang hanya dia yang tahu.
2. Akun login dibuat saat karyawan melakukan **aktivasi** dengan kode 6 angka,
   lalu ia menentukan password sendiri.
3. Kode aktivasi berlaku 7 hari, sekali pakai, dan disimpan di database sebagai
   hash (bukan kode aslinya), sehingga bocornya isi tabel tidak membocorkan kode.
4. Sidik jari didaftarkan pada HP karyawan itu sendiri, setelah akun aktif.
   Hanya public key yang tersimpan di server.

---

## 2. Tambahan database (migrasi baru `0015_activation.sql`)

Skema saat ini belum punya tempat menyimpan kode aktivasi, jadi perlu satu tabel
dan dua RPC kecil.

**`employee_invites`**

| Kolom | Keterangan |
|---|---|
| `id` | UUID |
| `company_id` | tenant, mengikuti karyawan |
| `employee_id` | karyawan yang diundang (unik bila masih aktif) |
| `code_hash` | hash kode 6 angka; kode asli tidak disimpan |
| `expires_at` | default 7 hari |
| `used_at` | terisi saat aktivasi berhasil |
| `attempts` | jumlah percobaan salah, maksimal 5 |
| `created_by`, `created_at` | jejak admin yang membuat |

RLS: admin perusahaan boleh **membaca** undangan perusahaannya (tanpa bisa
melihat kode, karena yang tersimpan hanya hash). Tidak ada policy tulis —
pembuatan dan pembatalan lewat RPC.

**RPC**

- `rpc_create_invite(employee_id)` → membatalkan kode lama yang belum terpakai,
  membuat kode baru, dan **mengembalikan kode aslinya satu kali** untuk
  diteruskan admin ke karyawan.
- `rpc_revoke_invite(invite_id)` → membatalkan kode yang salah kirim.

**Edge Function `activate-account`**

Satu-satunya bagian yang memegang kunci rahasia server. Tugasnya:

1. Terima `code`, `email`, `password`.
2. Cari undangan dengan kode yang cocok, belum kedaluwarsa, belum terpakai,
   `attempts < 5`. Kode salah → `attempts` bertambah.
3. Buat pengguna di Supabase Auth dengan email & password tersebut.
4. Isi `employees.user_id`, `employees.email`, tandai `used_at`.
5. Kembalikan sesi login supaya karyawan langsung masuk tanpa login ulang.

Kode error yang dipakai ulang: `45006` (kode tidak ditemukan),
`45009` (kode kedaluwarsa / sudah terpakai), `42501` (bukan admin, saat membuat
undangan).

---

## 3. Alur A — admin membuat karyawan

Layar: `admin/karyawan.html`

1. Admin menekan **Tambah karyawan**.
2. Isi: nama, email, nomor WhatsApp, jabatan, divisi, peran, cabang, jam kerja.
   Cukup itu — **atasan tidak dipilih**: database mengisinya dari supervisor
   divisi tersebut (kepala divisi, atau karyawan berperan Supervisor di divisi
   yang sama). Jadi contohnya: Andi supervisor divisi IT, Reza karyawan divisi
   IT → Reza otomatis beratasankan Andi. Divisi yang belum ada ikut dibuat
   otomatis saat nama divisinya diketik.
3. Email **opsional** di sini — karyawan mengisinya sendiri saat aktivasi.
   Ini mengurangi pekerjaan admin dan menghindari salah tulis email.
4. Setelah tersimpan, muncul tombol **Buat kode aktivasi**.
5. Kode 6 angka tampil sekali, dengan tombol **Salin** dan **Kirim WhatsApp**
   (membuka WhatsApp dengan pesan yang sudah terisi). Kode juga bisa dibuat
   ulang kapan saja bila hilang atau kedaluwarsa.

Di daftar karyawan, kolom status menunjukkan: `Belum aktivasi`,
`Aktif`, atau `Nonaktif`.

---

## 4. Alur B — karyawan aktivasi

Layar: `daftar.html`, tiga langkah dalam satu halaman (tanpa pindah berkas).

**Langkah 1 — Kode**

Enam kotak angka, otomatis pindah fokus. Ada tautan "Belum punya kode?
Hubungi admin/HR". Pesan salah: "Kode tidak cocok. Sisa percobaan: 3."

**Langkah 2 — Email & password**

- Email (dipakai untuk masuk dan untuk memulihkan password).
- Password minimal 10 karakter, dengan pengukur kekuatan sederhana.
- Konfirmasi password.

**Langkah 3 — Sidik jari**

Tombol **Daftarkan sidik jari / Face ID** memanggil WebAuthn dan menyimpan
kredensial ke `webauthn_credentials`. Boleh dilewati, tetapi diberi peringatan:
perusahaanmu mewajibkan biometrik untuk absen (`require_biometric`), jadi
absensi tidak akan bisa dilakukan sebelum perangkat didaftarkan. Pendaftaran
bisa diulang dari `profil.html`.

Setelah selesai → langsung masuk `beranda.html`.

---

## 5. Alur C — login

Layar: `login.html`

1. Email + password → Supabase Auth membuat sesi.
2. `auth.js` memeriksa: apakah ada baris `employees` untuk user ini dan
   `is_active = true`. Bila tidak → keluar lagi dengan pesan
   "Akun ini tidak terhubung ke karyawan aktif. Hubungi admin."
3. Arahkan sesuai peran:
   - `employee` → `beranda.html`
   - `supervisor` → `beranda.html` (halaman persetujuan belum dibuat)
   - `hr_admin` → `beranda.html` (HR ikut absen; menu Kelola ada di beranda)
   - `company_admin` → `admin/karyawan.html` (admin tidak ikut absen dan tidak
     dihitung di tagihan)
   - terdaftar di `platform_admins` → `owner/dasbor.html`
4. Sesi disimpan Supabase; membuka `index.html` saat sudah login langsung
   dilempar ke halaman sesuai peran. `login.html` menolak bila sudah login.

Pesan login sengaja umum: "Email atau password salah" — tidak membedakan mana
yang salah, agar tidak bisa dipakai menebak email mana yang terdaftar.

---

## 6. Alur D — lupa password

Layar: `lupa-sandi.html` dan `atur-ulang-sandi.html`

1. Masukkan email → Supabase mengirim tautan pemulihan.
2. Tautan membuka `atur-ulang-sandi.html` → password baru → masuk.
3. Bila email karyawan tidak aktif atau salah, jalur cadangannya adalah admin
   membuat kode aktivasi baru. Karena akun sudah ada, aktivasi ulang hanya
   mengganti password (bukan membuat akun kedua).

Pesan setelah mengirim tautan selalu "Kalau email itu terdaftar, tautan sudah
dikirim" — supaya tidak bisa dipakai memeriksa email siapa saja yang punya akun.

---

## 7. Penjagaan yang dipasang di sisi aplikasi

| Kejadian | Perilaku |
|---|---|
| Buka halaman `admin/*` tanpa peran admin | Dilempar ke `beranda.html` |
| Buka `owner/*` bukan superadmin | Dilempar ke `beranda.html` |
| Sesi kedaluwarsa | Kembali ke `login.html` dengan pesan singkat |
| Karyawan dinonaktifkan saat masih login | Sesi diakhiri pada pemeriksaan berikutnya |
| Kode aktivasi salah 5 kali | Undangan mati, admin membuat kode baru |
| Absen tanpa sidik jari terdaftar | Ditolak `45004` dengan tautan ke `profil.html` |

Semua ini hanya lapisan kenyamanan. Penjagaan sebenarnya tetap di database
(RLS + RPC), jadi memaksa membuka halaman lewat alamat langsung tidak
memberikan data apa pun.

---

## 8. Berkas yang akan dibuat pada tahap ini

```
assets/js/config.js        alamat Supabase + kunci anon
assets/js/supabase.js      satu klien untuk semua halaman
assets/js/auth.js          login, logout, sesi, penjaga peran
assets/js/api.js           pembungkus rpc_* (termasuk rpc_create_invite)
assets/js/biometrik.js     daftar & pakai WebAuthn
assets/js/ui.js            notifikasi, format, dialog
assets/js/nav.js           header + menu bawah

assets/css/app.css         gaya mobile-first

index.html                 pengalih sesi
login.html
daftar.html                aktivasi 3 langkah
lupa-sandi.html
atur-ulang-sandi.html
beranda.html               halaman kosong dulu, diisi pada tahap absensi

admin/karyawan.html        daftar karyawan + tombol kode aktivasi
```

Supabase Edge Function `activate-account` dibuat terpisah dan dipasang lewat
dashboard Supabase.

---

## 9. Asumsi yang dipakai

1. Email wajib diisi saat aktivasi (dibutuhkan untuk login dan pemulihan
   password). Bila perusahaan ingin tanpa email, bisa ditambahkan kemudian
   dengan email semu dari nomor karyawan.
2. Kode aktivasi ditampilkan **sekali** saat dibuat, lalu tidak bisa dilihat
   lagi — hanya bisa dibuat ulang. Ini disengaja agar kode tidak menumpuk di
   layar admin.
3. Satu akun hanya terhubung ke satu karyawan (`employees.user_id` unik).
   Karyawan yang pindah perusahaan mendapat akun baru.
