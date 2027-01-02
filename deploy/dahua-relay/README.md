# Relay Dahua (kamera kendaraan)

Dahua DH-IPC-HFW2441T-AS tidak punya Send Command/HTTP Push, jadi relay
ini yang terhubung ke kamera lewat event stream
`/cgi-bin/eventManager.cgi?action=attach&codes=[CrossLineDetection]`
(HTTP Digest Auth), lalu meneruskan CrossLineDetection `action=Start`
beserta snapshot ke `POST http://127.0.0.1:8787/api/camera/dahua/<token>`.
Token dibaca dari `/etc/wisata/server.env` (`WISATA_CAMERA_TOKEN`) dan
tidak pernah dicetak. `action=Stop` dan event lain diabaikan; event dobel
dari objek yang sama kena cooldown.

## Pasang di server tiket

```bash
install -d /opt/wisata/dahua-relay
install -m 0755 deploy/dahua-relay/dahua_relay.py /opt/wisata/dahua-relay/
install -m 0644 deploy/dahua-relay/wisata-dahua-relay.service /etc/systemd/system/
systemctl daemon-reload
# service sengaja TIDAK di-enable sebelum konfigurasi kamera lengkap
```

## Aktifkan (setelah Dahua satu LAN dengan server tiket)

1. Buat IP Dahua tetap (DHCP reservation / IP statis di kamera).
2. `cp deploy/dahua-relay/dahua-relay.env.example /etc/wisata/dahua-relay.env`,
   isi `DAHUA_HOST`, `DAHUA_USER`, `DAHUA_PASSWORD`, lalu `chmod 600`.
   Password kamera jangan dikirim lewat chat.
3. Atur `DAHUA_ENTRY_DIRECTION` sesuai arah kendaraan masuk
   (`LeftToRight`/`RightToLeft`); `Any` menghitung semua lintasan masuk.
4. `systemctl enable --now wisata-dahua-relay`
5. Uji kendaraan asli melewati garis Tripwire, cek menu CCTV:
   hitungan kendaraan bertambah dan foto bukti tampil.

Tanpa konfigurasi lengkap relay keluar dengan kode 78 dan pesan jelas;
unit systemd tidak me-restart-nya (tidak crash loop).

Tes mock: `python3 -m unittest test_dahua_relay -v` di folder ini.
