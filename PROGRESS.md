# Progres Fitur Absen

Diperbarui: 29 November 2026

Tabel ini dipakai untuk tahu posisi aplikasi sekarang: apa yang sudah bisa
dipakai, apa yang sudah ada tetapi masih menunggu data, dan apa yang belum
dibuat sama sekali.

Keterangan status:

- **✅ Selesai** — halaman dan penyimpanan datanya sudah ada di aplikasi.
- **🟡 Sebagian** — halamannya ada, tetapi masih butuh data atau langkah lain
  supaya benar-benar bisa dipakai.
- **🔜 Belum** — belum dibuat.

## 1. Akun & masuk

| Fitur | Status | Keterangan |
|---|---|---|
| Masuk dengan email dan password | ✅ Selesai | Sudah dipakai sehari-hari. |
| Aktivasi akun karyawan (kode 6 angka) | ✅ Selesai | Karyawan membuat password sendiri lewat kode dari admin. |
| Lupa password lewat email | ✅ Selesai | Kirim tautan, lalu buat password baru. |
| Pendaftaran perusahaan baru | ✅ Selesai | Pilih paket, perkiraan biaya, dan pengajuan berlangganan. |

## 2. Data perusahaan & karyawan

| Fitur | Status | Keterangan |
|---|---|---|
| Profil perusahaan dan cabang | ✅ Selesai | Termasuk titik lokasi kantor dan radius absen. |
| Daftar karyawan + kode aktivasi | ✅ Selesai | Tambah, ubah, nonaktifkan. |
| Profil karyawan (data diri) | ✅ Selesai | `profil.html`: nomor karyawan, jabatan, peran, status, divisi, cabang, jam kerja, email, dan tanggal bergabung. |
| Divisi dan atasan langsung | 🟡 Sebagian | Halamannya ada, tetapi **belum ada divisi yang dibuat** dan kedua karyawan sekarang belum punya divisi/atasan. Akibatnya pengajuan cuti dan lembur belum bisa disetujui siapa pun. |
| Ubah divisi karyawan lama | 🔜 Belum | Karyawan yang sudah ada belum bisa dipindah divisi dari aplikasi. |

## 3. Jam kerja & jadwal

| Fitur | Status | Keterangan |
|---|---|---|
| Jam kerja (shift) | ✅ Selesai | Jam masuk/pulang, istirahat, toleransi telat, hari kerja. |
| Jadwal shift karyawan | ✅ Selesai | Atur shift per tanggal. |

## 4. Absensi

| Fitur | Status | Keterangan |
|---|---|---|
| Absen masuk dan pulang (GPS) | 🟡 Sebagian | Halaman dan aturan lokasi sudah ada; **belum pernah dicoba di HP dengan akun asli**. |
| Absen dengan sidik jari | 🟡 Sebagian | Memakai sidik jari HP (WebAuthn). Daftar ulang dan cabut perangkat ada di halaman Profil; **belum pernah dicoba di HP dengan akun asli**. |
| Istirahat dihitung otomatis | ✅ Selesai | Menit kerja = pulang − masuk − istirahat shift, tanpa tombol istirahat. |
| Koreksi absensi oleh HR | ✅ Selesai | Ubah status dan menit kerja bila karyawan lupa absen. |
| Tutup hari absensi | ✅ Selesai | Absensi yang sudah ditutup tidak bisa diubah karyawan. |

## 5. Hari libur

| Fitur | Status | Keterangan |
|---|---|---|
| Daftar hari libur perusahaan | ✅ Selesai | Tanggal, nama, cuti bersama, apakah mengurangi cuti tahunan. |

## 6. Cuti

| Fitur | Status | Keterangan |
|---|---|---|
| Saldo cuti otomatis | ✅ Selesai | Dihitung dari hak cuti, cuti terpakai, dan cuti menunggu. |
| Ajukan cuti | ✅ Selesai | Tanggal, jenis cuti, alasan, dokumen bila perlu. |
| Batalkan pengajuan | ✅ Selesai | Saldo kembali otomatis. |
| Persetujuan cuti oleh atasan/HR | ✅ Selesai | Satu halaman persetujuan untuk atasan dan HR. |

## 7. Lembur

| Fitur | Status | Keterangan |
|---|---|---|
| Ajukan lembur | 🟡 Sebagian | Form dan persetujuan karyawan ada; **butuh divisi/atasan dan gaji terisi** supaya bisa dipakai. |
| Persetujuan lembur oleh atasan | 🟡 Sebagian | Setujui/tolak dengan catatan; menunggu atasan terisi. |
| Selesaikan lembur + hitung upah | 🟡 Sebagian | Menit aktual dicatat, upah dihitung 1/173 × gaji; **masih Rp0 karena gaji belum diisi**. |

## 8. Gaji

| Fitur | Status | Keterangan |
|---|---|---|
| Gaji pokok dan tunjangan tetap per karyawan | 🟡 Sebagian | Form ada dan riwayat gaji tersimpan; **belum ada satu pun gaji yang diisi**. |
| Rate potongan kehadiran per perusahaan | 🟡 Sebagian | Tenggang telat, potongan telat/pulang cepat/tidak masuk; masih angka default (potongan Rp0). |
| Proses gaji satu periode | 🔜 Belum | Mesin hitungnya sudah ada di database, halamannya belum dibuat. |
| Slip gaji karyawan | 🔜 Belum | — |

## 9. Laporan

| Fitur | Status | Keterangan |
|---|---|---|
| Rekap kehadiran per periode/divisi | 🔜 Belum | Langkah berikutnya. |
| Unduh laporan (Excel/PDF) | 🔜 Belum | — |
| Kunjungan lapangan | 🔜 Belum | Data kunjungan sudah disiapkan di database. |

## 10. Langganan

| Fitur | Status | Keterangan |
|---|---|---|
| Paket dan tagihan perusahaan | 🟡 Sebagian | Pendaftaran dan perkiraan biaya jalan; dasbor tagihan belum ada. |
| Dasbor pemilik aplikasi | 🔜 Belum | — |

## Prasyarat sebelum aplikasi bisa dipakai penuh

Empat hal ini bukan bug, tetapi harus diisi dulu lewat aplikasi:

1. **Buat divisi dan tentukan atasan** untuk setiap karyawan. Tanpa ini cuti
   dan lembur tidak punya tujuan persetujuan.
2. **Isi gaji pokok dan tunjangan** setiap karyawan. Tanpa ini upah lembur dan
   potongan kehadiran selalu nol.
3. **Isi rate potongan kehadiran** sesuai kebijakan perusahaan (sekarang masih
   nol, jadi telat tidak dipotong).
4. **Coba absen sekali di HP** dengan akun karyawan asli untuk memastikan GPS
   dan sidik jari berjalan di perangkat yang dipakai.

## Catatan pengujian

Semua halaman baru sudah lolos pemeriksaan sintaks dan sudah tersambung ke
database, tetapi **belum pernah dibuka dan diklik di HP dengan akun asli**.
Pengujian klik menyeluruh baru bisa dilakukan setelah poin 1–3 di atas diisi.
