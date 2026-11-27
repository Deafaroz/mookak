# Mookak / Absen

Aplikasi absensi karyawan multi-tenant: check-in/out dengan GPS, rekap harian,
dan laporan kehadiran. Dibangun dengan HTML, CSS, dan JavaScript murni (tanpa
build tool) serta Supabase sebagai database dan autentikasi. Tampilan dibuat
mobile first karena karyawan memakai HP.

## Isi repositori

```
app/                    aplikasi web (buka index.html lewat server, bukan file://)
  index.html            pengalih sesi
  login.html            masuk
  daftar.html           aktivasi akun karyawan (3 langkah)
  daftar-perusahaan.html  pendaftaran perusahaan baru
  lupa-sandi.html       minta tautan reset password
  atur-ulang-sandi.html buat password baru
  beranda.html          halaman setelah login
  admin/                halaman admin (karyawan, cabang)
  assets/css/app.css    gaya mobile first untuk semua halaman
  assets/js/            config, api, auth, ui, nav, biometrik
```

## Menjalankan

```bash
cd app
python3 -m http.server 3000
```

Lalu buka http://localhost:3000. Aplikasi memakai pustaka Supabase dari CDN
(`esm.sh`), jadi cukup koneksi internet; tidak ada proses build.

## Konfigurasi

Alamat proyek dan kunci publik Supabase ada di `app/assets/js/config.js`.
Kunci yang dipakai adalah kunci *publishable* (aman untuk browser); data
dilindungi Row Level Security. Kunci rahasia (`sb_secret_...`) tidak boleh
masuk ke repositori — kunci itu hanya dipakai di Edge Function.

## Peran pengguna

| Peran | Halaman awal |
|---|---|
| Karyawan | `beranda.html` |
| Supervisor | `beranda.html` |
| HR / admin perusahaan | `admin/karyawan.html` |

Admin membuat data karyawan, lalu karyawan mengaktifkan akunnya sendiri dengan
kode aktivasi 6 angka dan menentukan password sendiri. Detail alurnya ada di
`app/alur-login-register.md`.

## Status

Sudah ada: masuk, aktivasi akun, pendaftaran perusahaan (paket, siklus
tagihan, perkiraan biaya), pengaturan cabang dan titik lokasi absen, daftar
karyawan beserta kode aktivasi, lupa password.

Berikutnya: layar absen (GPS + biometrik), rekap harian, persetujuan cuti,
profil, dan slip gaji.
