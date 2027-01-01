# Tiket Wisata

Aplikasi Flutter untuk Loket, Validasi, dan Owner, dengan server Dart lokal di
folder `server/`. Desain acuan: `uiux_wisata/wisata.figcraft`.

## Jalankan server di Windows

```powershell
Set-Location D:\project\wisata
flutter pub get
dart run server/main.dart
```

Server API lokal mendengarkan di `http://127.0.0.1:8787`. XAMPP harus aktif
dengan MySQL/MariaDB berjalan. UI Flutter dijalankan terpisah dengan `flutter
run`; perintah itu tidak menyalakan API Dart.

Alur uji: beli tiket sebagai `loket`, buka struk dan salin data QR, keluar lalu
masuk sebagai `pintu`. Tempel data di kolom scanner, periksa tiket, centang bahwa
semua anggota hadir, lalu konfirmasi. Pemindaian ulang tiket yang sama akan
menampilkan status sudah digunakan. Dashboard `owner` mengambil hasil dari
server yang sama. Untuk menguji parkir, aktifkan dahulu kategori dan tarif
yang disetujui melalui **Master → Kategori dan tarif parkir**.

Flutter web menggunakan BarcodeDetector bawaan browser agar pemindaian tidak
membutuhkan unduhan pustaka dari internet. Kamera browser memerlukan izin,
konteks yang aman (localhost atau HTTPS), dan dukungan browser/perangkat.
Scanner QR eksternal yang mengirim hasil seperti ketikan bisa memakai kolom
data QR. Web mengunduh struk PDF untuk dicetak melalui penampil PDF.

## Penggunaan di LAN

Siapkan tiga kata sandi bootstrap yang berbeda di lingkungan proses server:
`WISATA_OWNER_PASSWORD`, `WISATA_LOKET_PASSWORD`, dan `WISATA_PINTU_PASSWORD`
(minimum 14 karakter). Jalankan `dart run server/main.dart`.
Data operasional disimpan di MariaDB/MySQL lokal.

- Atur `WISATA_PORT` untuk mengganti port default `8787`.
- Sajikan UI dan API melalui alamat HTTPS yang sama. Server default mendengarkan
  `127.0.0.1`; proxy HTTPS di host LAN dapat meneruskan koneksi ke port
  tersebut. `WISATA_BIND` hanya diperlukan bila arsitektur proxy membutuhkan
  antarmuka lain. Jangan jalankan dua proses untuk berkas data yang sama.
- Untuk Android, bangun dengan `flutter build apk --dart-define=WISATA_API=https://alamat-server`.
  Server harus dapat dijangkau perangkat dan sertifikat HTTPS harus dipercaya.
  Build debug emulator Android memakai `10.0.2.2:8787` bila tidak dioverride.
- APK rilis memerlukan keystore pribadi. Simpan `key.properties` di folder
  `android/` dengan `storeFile`, `storePassword`, `keyAlias`, dan `keyPassword`.
  File tersebut dan keystore sudah diabaikan Git; simpan cadangan keystore
  secara aman. Build rilis akan gagal sampai signing key tersedia.
- Owner dapat membuat cadangan SQL di `.wisata-data/backup` melalui
  **Pengaturan operasional → Cadangan lokal**. Cadangan mencakup transaksi,
  akun, konfigurasi, audit, shift, dan foto bukti. Pemulihan perlu administrator
  MySQL.

## Database MySQL lokal

Server memakai MariaDB/MySQL dari XAMPP. Nyalakan modul **MySQL** di XAMPP
sebelum menjalankan server. Tidak ada penyimpanan operasional berbasis JSON.

Kredensial akun database aplikasi disimpan lokal di `.wisata-data/mysql.env`
dan tidak masuk Git. Server memakai akun terbatas `wisata_app`, bukan akun
admin database. Setelah perubahan dependency, jalankan `flutter pub get` sekali.

## Status pembayaran, pemindaian, dan koreksi

- Status pembayaran: `pending` (transfer menunggu Owner; QRIS menunggu callback
  Notiflow),
  `paid` (lunas; QR hanya diterbitkan di sini), `failed` (dana tidak masuk),
  dan `cancelled` (dibatalkan). Hanya transaksi `pending` yang dapat ditandai
  gagal/dibatalkan, dan Owner wajib menuliskan alasan minimal 8 karakter.
  Perubahan status tercatat di riwayat pembayaran transaksi dan audit.
- Referensi transfer dinormalisasi (trim, huruf besar) dan tidak boleh
  sama dengan transaksi lain yang masih `pending` atau `paid`. Referensi pada
  transaksi `failed`/`cancelled` boleh dipakai untuk transaksi baru.
- Setiap pemeriksaan dan validasi QR dicatat di riwayat pemindaian (berhasil
  maupun ditolak: QR tidak sah, rombongan belum lengkap, sudah digunakan).
  Petugas validasi hanya melihat riwayatnya sendiri; Owner melihat semua.
- Setiap kali struk dikirim ke printer, diunduh sebagai PDF, dibatalkan, atau
  gagal, hasilnya dicatat di transaksi (`printCount`, `lastPrintResult`) dan
  audit. Cetak ulang memakai QR yang sama dan halaman cetak ulang diberi tanda
  `SALINAN`.
- Permintaan koreksi dicatat dengan nomor `KOR-…` berstatus `dicatat` dan
  dapat dilihat di **Lainnya → Permintaan koreksi** maupun di detail transaksi.
  Koreksi belum mengubah nominal, membatalkan transaksi, atau mengaktifkan
  ulang QR; void/refund otomatis belum tersedia.
- Tarif tiket masuk, kategori parkir, stasiun, metode, nama, dan alamat
  lokasi tercatat per perubahan di audit. Perubahan tarif juga tersimpan di
  riwayat tarif per kategori (nilai sebelum → sesudah). Transaksi lama tidak
  berubah harganya.

### Ringkasan endpoint utama

| Metode & path | Peran | Fungsi |
| --- | --- | --- |
| `POST /api/sales` | loket | Buat transaksi; idempoten per `requestId`; menyimpan stasiun loket |
| `POST /api/sales/cart` | loket | Buat satu order untuk beberapa jenis tiket; idempoten per `orderId` |
| `GET /api/sales/cart/status?orderId=` | loket | Pantau status order QRIS dari halaman struk |
| `POST /api/payments/notiflow` | Notiflow | Cocokkan dana masuk dan lunasi satu order QRIS yang unik |
| `GET /api/sales/status?requestId=` | loket | Pulihkan struk untuk permintaan yang sama |
| `POST /api/sales/print` | loket | Catat hasil cetak: `sent`, `downloaded`, `cancelled`, `failed` |
| `POST /api/payments/verify` | owner | Tandai `pending` menjadi `paid` + terbitkan QR untuk tiket masuk |
| `POST /api/payments/status` | owner | Tandai `pending` menjadi `failed`/`cancelled` dengan alasan |
| `POST /api/tickets/check` | validasi | Periksa QR tanpa mengubah status; tercatat di scan |
| `POST /api/tickets/admit` | validasi | Validasi sekali pakai untuk rombongan; tercatat di scan |
| `GET /api/scans` | validasi (milik sendiri), owner (semua) | Riwayat pemindaian terbaru |
| `GET /api/history` | semua peran (terfilter) | Riwayat transaksi sesuai peran |
| `GET /api/summary` | owner | Ringkasan + filter `type`, `status`, `station`, `cashier`, `method` |
| `POST /api/settings` | owner | Simpan pengaturan dengan `revision` optimistis |
| `GET /api/settings/history` | owner | Riwayat perubahan tarif per kategori |
| `POST /api/admin/correction` / `GET /api/corrections` | owner | Catat / lihat permintaan koreksi |
| `POST /api/admin/backup` / `GET /api/admin/backups` | owner | Buat / lihat daftar cadangan |
| `POST /api/camera/events` | token kamera | Terima interval hitungan CCTV (idempoten per `eventId`) |
| `GET /api/camera/summary` | owner | Sumber, total, status data, status integrasi |

Filter laporan memakai nilai `all` atau nilai yang sah: `type` =
`admission`/`parking`, `status` = `paid`/`pending`/`failed`/`cancelled`,
`method` = `tunai`/`qris`/`transfer`; `station` dan `cashier` memakai nama
loket/petugas. Nilai lain ditolak dengan `422`. Laporan menghitung pendapatan
lunas dan jumlah orang dari tiket lunas yang tervalidasi; data CCTV selalu
ditampilkan terpisah.

## Integrasi penghitung CCTV

Perangkat/adapter CCTV dapat mengirim **hasil penghitungan** melalui API.
Atur `WISATA_CAMERA_TOKEN` minimal 24 karakter pada server dan panggil
`POST /api/camera/events` dengan `Authorization: Bearer <token>`. Contoh bentuk
data:

```json
{
  "source": "Kamera Parkir",
  "eventId": "parkir-20261227-1215-vehicles-in",
  "metric": "vehicles",
  "direction": "in",
  "start": "2026-12-27T12:00:00+07:00",
  "end": "2026-12-27T12:15:00+07:00",
  "count": 6
}
```

`metric` memakai `people` atau `vehicles`, `direction` memakai `in` atau `out`.
Waktu akhir harus sudah lewat. Kirim ulang dengan `eventId` dan data yang sama
tidak menambah hitungan. Interval tumpang tindih untuk sumber, metrik, dan arah
yang sama ditolak. Dashboard hanya menjumlah interval yang seluruhnya berada
dalam periode. Nilai `0` berarti sumber benar-benar mengirim nol; `—` berarti
tidak ada interval yang diterima dalam periode. Pada tampilan hari ini, data
lebih dari 30 menit ditandai lama.

### Alarm VIGI, arah, dan uji lapangan

Alur yang dijalankan kode: (1) kamera mendeteksi, (2) kamera mengirim event ke
`POST /api/camera/alarm/<token>`, (3) server memeriksa token, mencegah event
duplikat, menyimpan event dan foto bila ada, lalu (4) menu CCTV memasangkan
event dengan peran kamera dan menghitung objek serta arah.

Parser saat ini membaca `device_name`, `event_list`, `event_type`, `dateTime`,
`obj_num`, dan `direction`; nomor track dicari dari beberapa nama kunci seperti
`track_id` dan `object_id`. Gambar opsional dibaca dari nilai base64 pada
`image`, `image_data`, `snapshot`, atau alias yang dikenali parser, lalu
disimpan di direktori data server `camera-images`. Lampiran gambar dan track
tetap bergantung pada field yang benar-benar dikirim kamera.

Line Crossing dipasangkan ke peran kamera Manusia atau Kendaraan. Hanya event
Line Crossing dengan arah eksplisit `in`/`masuk`/`entry` atau
`out`/`keluar`/`exit` yang masuk hitungan arah. Arah yang hilang atau tidak
dikenali tampil sebagai belum diketahui dan tidak menambah hitungan masuk.
`obj_num` dipakai sebagai jumlah objek bila berupa bilangan non-negatif. Bila
field itu tidak ada, satu event Line Crossing unik dihitung sebagai satu
lintasan; karena itu satu event gabungan beberapa orang tanpa `obj_num` bisa
terhitung kurang. Deteksi Human/Vehicle biasa dicatat terpisah sebagai objek
di area dan tidak dianggap sebagai orang masuk.

Menu CCTV Owner menyediakan uji yang disimpan di server: pilih skenario dan
kamera, mulai sebelum percobaan, lalu tekan “Selesai & hitung” setelah event
terkirim. Hasil menghitung Line Crossing masuk selama rentang uji, termasuk
`obj_num` bila tersedia. Catatan memuat target, hasil, selisih, waktu, kamera,
dan catatan penguji. Riwayat dibatasi 200 uji terakhir. Uji ini menguji alur
aplikasi dan event yang diterima; kelulusan akurasi kamera tetap perlu
dibuktikan di lokasi.

Sampel lokal yang tersedia hanya fixture API pada `test/ticket_flow_test.dart`
(`Human Detection`, `dateTime`, `track_id`, dan `obj_num`). Backup data lokal
yang diperiksa tidak memuat payload alarm mentah maupun contoh Line Crossing.
Jadi field arah, track, jumlah objek, dan Attach Image dari kamera nyata belum
bisa dipastikan dari capture VIGI pada repo ini.

### Stream live

Halaman Owner menyediakan dua slot stream opsional. Isi URL stream di proses
server sebelum menjalankannya; RTSP/RTSPS dapat diputar di aplikasi Android,
sedangkan browser memerlukan stream HTTP/HTTPS yang didukung browser. Contoh
PowerShell:

```powershell
$env:WISATA_CAMERA_1_NAME = 'Pintu masuk'
$env:WISATA_CAMERA_1_URL = 'rtsp://alamat-kamera/stream1'
$env:WISATA_CAMERA_2_NAME = 'Area parkir'
$env:WISATA_CAMERA_2_URL = 'rtsp://alamat-kamera/stream2'
dart run server/main.dart
```

URL kosong membuat slot tampil sebagai belum dikonfigurasi. Untuk kamera yang
mendukungnya, gunakan substream resolusi rendah agar dua tayangan live lebih
ringan. URL hanya dikirim melalui endpoint ringkasan yang memerlukan sesi Owner;
jangan menaruh URL berisi kredensial di log atau tangkapan layar.

## Shift loket

Loket membuka shift dengan menghitung kas awal. Transaksi tercatat pada shift
aktif; hanya penjualan tunai lunas yang menambah kas seharusnya, sebesar nilai
tagihan setelah kembalian. Saat tutup shift, petugas menghitung isi laci. Selisih
yang masih dalam toleransi Owner (awal Rp5.000) diterima. Selisih lebih besar
ditolak dan tidak menampilkan kas seharusnya kepada Loket. Setelah lima
percobaan gagal, peringatan muncul di Dashboard Owner. Owner dapat mengatur PIN
persetujuan dari peringatan tersebut dan memberikannya langsung kepada Loket.
PIN baru dapat dipakai setelah batas percobaan tercapai. Shift berikutnya
membandingkan kas awalnya dengan hitungan tutup terakhir di stasiun yang sama;
selisih dicatat dan tampil di Dashboard Owner, tetapi tidak menghalangi shift
baru.

Keranjang pembayaran menyimpan satu ID order untuk seluruh jenis tiket, dengan
ID shift, loket, dan petugas pada setiap item. Satu verifikasi Owner mengubah
status seluruh item order. Keranjang yang dijeda disimpan lokal pada perangkat
loket dan dapat dilanjutkan dari menu transaksi.

### QRIS dinamis dan Notiflow

Isi payload teks QRIS statis asli dari penyedia pembayaran dan secret webhook
sebelum menjalankan server. Jangan gunakan gambar QR atau secret contoh:

```powershell
$env:WISATA_BIND = '0.0.0.0'
$env:WISATA_QRIS_STATIC = '<payload QRIS statis asli>'
$env:WISATA_QRIS_NOTIFY_SECRET = '<secret acak minimal 24 karakter>'
dart run server/main.dart
```

Di Notiflow, atur POST JSON ke `http://IP-KOMPUTER:8787/api/payments/notiflow`
dengan header `Authorization: Bearer <secret yang sama>`. Kirim field `text`
(judul dan isi notifikasi), `amount` bila tersedia, serta `direction: IN` bila
tersedia. Server menolak notifikasi keluar, memeriksa nominal tepat, dan hanya
melunasi satu order QRIS dinamis yang cocok. Nominal dinamis memakai kode unik
Rp1–Rp999 agar pembayaran dengan total dasar yang sama tidak tertukar. QR berlaku 60
menit. Callback ulang untuk order yang sudah lunas bersifat idempoten.

Mode QRIS dipilih Owner dari **Master → Operasional**. Saat otomatis aktif,
server membuat QR bernominal dan Notiflow melunasi order. Saat mati, Loket
menampilkan QR statis, mengonfirmasi dana masuk, lalu mengambil foto bukti
sebelum transaksi dicatat lunas. Metode transfer memakai rekening aktif yang
diatur Owner, mewajibkan foto dari kamera, dan tetap menunggu verifikasi Owner.
Order transfer tersimpan di riwayat Owner dan Loket dapat langsung melayani
transaksi berikutnya. Foto bukti tersimpan bersama order dan dapat dibuka dari
detail transaksi Owner.

Saat order QRIS dibuat, aplikasi menampilkan QR dan memantau status. Setelah
Notiflow mengonfirmasi pembayaran, aplikasi otomatis membuka alur cetak struk.
Printer Android tetap memakai dialog cetak sistem; pencetakan senyap bergantung
pada plugin/SDK printer yang didukung perangkat.

## Verifikasi dan kesiapan perangkat

### Deploy API dan web ke VPS

Checkout produksi berada di `/opt/wisata/repo`. Setelah commit tersedia di
branch `main`, jalankan sebagai `root`:

```bash
/opt/wisata/repo/deploy/update-vps.sh
```

Skrip menarik commit terbaru, memeriksa dan membangun API, lalu mengganti
binary dan aset web. File konfigurasi rahasia dan database tidak disentuh.
Versi binary dan `build/web` sebelumnya disimpan sebagai cadangan. Jika health
check API lokal gagal, skrip memulihkan keduanya. Pastikan Dart SDK sudah
terpasang sebelum menjalankan.

```powershell
flutter analyze
flutter test
```

Jika payload QRIS statis belum diisi, QRIS tidak dapat diproses. Mode otomatis
memerlukan payload dan secret Notiflow; transfer tetap menunggu konfirmasi
Owner. Koneksi Notiflow harus dapat mencapai server dari jaringan lokal.
Printer thermal, kompatibilitas kamera, kontrak data CCTV, serta HTTPS LAN perlu
diuji di lokasi. Permintaan koreksi dicatat tanpa membatalkan transaksi atau
mengaktifkan ulang QR.
