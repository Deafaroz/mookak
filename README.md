# Mookak / Absen

Aplikasi absensi karyawan multi-tenant: check-in/out dengan GPS, rekap harian,
cuti, lembur, dan laporan kehadiran. Dibangun dengan HTML, CSS, dan JavaScript
murni (tanpa build tool) serta Supabase sebagai database dan autentikasi.
Tampilan dibuat mobile first karena karyawan memakai HP.

## Isi repositori

```
app/                          aplikasi web (buka index.html lewat server, bukan file://)
  index.html                  pengalih sesi
  login.html                  masuk
  daftar.html                 aktivasi akun karyawan (3 langkah)
  daftar-perusahaan.html      pendaftaran perusahaan baru
  lupa-sandi.html             minta tautan reset password
  atur-ulang-sandi.html       buat password baru
  beranda.html                halaman setelah login
  absen.html                  absen masuk/pulang (GPS + sidik jari)
  profil.html                 data diri + daftar perangkat sidik jari
  cuti.html                   saldo cuti, ajukan cuti, batalkan
  lembur.html                 ajukan lembur, persetujuan, selesaikan upah
  persetujuan.html            persetujuan cuti untuk atasan dan HR
  admin/                      halaman admin (karyawan, perusahaan, jam kerja,
                              jadwal, hari libur, gaji, koreksi absensi)
  assets/css/app.css          gaya mobile first untuk semua halaman
  assets/js/                  config, api, auth, ui, nav, biometrik
supabase/
  migrations/                 skema dan fungsi database, berurutan 0001–0026
  functions/                  Edge Function: aktivasi akun, pendaftaran perusahaan
  schema.md                   ringkasan skema, RPC, dan migrasi
  tests/                      smoke test SQL
PROGRESS.md                   status tiap fitur: selesai / sebagian / belum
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

| Peran | Halaman awal | Bisa apa |
|---|---|---|
| Karyawan | `beranda.html` | Absen, ajukan cuti, ajukan lembur, lihat status pengajuan |
| Atasan | `beranda.html` | Semua di atas + menyetujui cuti dan lembur anggota divisinya |
| HR | `beranda.html` | Semua di atas + kelola karyawan, divisi, jadwal, hari libur, gaji, koreksi absensi |
| Admin perusahaan | `beranda.html` | Semua di atas + profil perusahaan, cabang, titik lokasi absen, langganan |

Admin membuat data karyawan, lalu karyawan mengaktifkan akunnya sendiri dengan
kode aktivasi 6 angka dan menentukan password sendiri. Detail alurnya ada di
`app/alur-login-register.md`.

## Status

Rincian per fitur ada di [PROGRESS.md](PROGRESS.md). Ringkasnya:

Sudah ada: masuk, aktivasi akun, pendaftaran perusahaan (paket, siklus
tagihan, perkiraan biaya), profil perusahaan dan titik lokasi absen, data
karyawan beserta kode aktivasi, jam kerja, jadwal shift, absen GPS + sidik
jari, istirahat otomatis, hari libur, gaji pokok dan tunjangan beserta rate
potongan kehadiran, koreksi absensi, cuti (saldo, pengajuan, persetujuan),
dan lembur (pengajuan, persetujuan, penyelesaian upah).

Berikutnya: rekap kehadiran dan unduh laporan, proses gaji satu periode,
slip gaji, kunjungan lapangan, serta dasbor langganan.
