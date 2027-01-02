# CCTV AI Wisata — Satu Model Bersama VIGI + Dahua

Modul Python pendukung CCTV Wisata. **Satu model deteksi bersama** mengenali
orang **dan** kendaraan (kelas `person` + `car`/`motorcycle`/`bus`/`truck`)
dan dipakai untuk kedua kamera:

- foto/event **VIGI** (`sourceCamera: "vigi"`, `kind: "people"`)
- foto/event **Dahua** (`sourceCamera: "dahua"`, `kind: "vehicle"`)

Tidak ada dua model terpisah. Kedua sumber melewati jalur analisis yang sama
(letterbox → inferensi ONNX → decode YOLO → NMS → crop + deskriptor
penampilan); hasil dibedakan menurut `sourceCamera` dan `kind`, dan setiap
hasil memuat `countByKind` untuk orang maupun kendaraan.

## Status jujur saat ini

- **Model belum terpasang.** Worker hanya memakai model bila
  `CAMERA_AI_MODEL` menunjuk file ONNX yang ada **dan** paket `onnxruntime`
  terpasang. Worker tidak mengunduh model sendiri. Selama belum
  dikonfigurasi, semua job dijawab `status: "model_unavailable"` dengan
  deteksi kosong — artinya *belum dianalisis*, bukan *tidak ada objek*.
- **Stream counter default MATI** dan menunggu konfigurasi LAN (RTSP lokal
  kamera + OpenCV + model). Belum teruji ke kamera asli.
- Angka akurasi hitungan belum terbukti; perlu uji lapangan (orang/kendaraan
  lewat satu per satu, berpasangan, diam di depan garis) sebelum dipercaya.

## Isi folder

| File | Fungsi |
|---|---|
| `deploy/camera-ai/camera_ai_worker.py` | Worker analisis foto, antrean terbatas 1–2 thread, satu model bersama |
| `deploy/camera-ai/stream_counter.py` | Garis virtual dari stream RTSP lokal (default mati) |
| `deploy/camera-ai/camera-ai.env.example` | Contoh konfigurasi environment |
| `deploy/dahua-relay/dahua_relay.py` | Relay Tripwire Dahua (sudah diperbaiki, lihat bawah) |
| `tests/` | Tes unittest (29 tes) |

## Worker analisis foto

Jalankan sebagai proses terpisah; kirim job JSON satu per baris ke stdin,
hasil JSON satu per baris dari stdout:

```bash
CAMERA_AI_MODEL=/opt/wisata/models/yolov8n.onnx \
  python3 deploy/camera-ai/camera_ai_worker.py
```

```json
{"eventId":"evt-1","imagePath":"/path/foto.jpg","kind":"people","sourceCamera":"vigi"}
{"eventId":"evt-2","imagePath":"/path/foto.jpg","kind":"vehicle","sourceCamera":"dahua"}
```

Alternatif sekali jalan: `--job file.json`; cek kesiapan model: `--check`.
Foto juga bisa dikirim sebagai `imageBase64` pengganti `imagePath`.

Output per job: `status`, `detections[]` (label, category, score, bbox
ternormalisasi `{x,y,w,h}`, `center`, `bottomCenter`, info `crop`, dan
deskriptor `appearance` untuk pembeda penampilan kasar — bukan pengenalan
wajah), `count` sesuai `kind`, `countByKind`, dan `modelInfo`.

Status: `ok`, `model_unavailable`, `image_too_large`, `image_error`,
`image_decoder_unavailable`, `invalid_job`, `queue_full`, `timeout`, `error`.

### Environment worker

| Env | Default | Keterangan |
|---|---|---|
| `CAMERA_AI_MODEL` | — | Path file model ONNX bersama (wajib agar deteksi jalan) |
| `CAMERA_AI_INPUT_SIZE` | `640` | Ukuran input letterbox |
| `CAMERA_AI_CONF` | `0.35` | Ambang skor deteksi |
| `CAMERA_AI_IOU` | `0.45` | Ambang IoU NMS |
| `CAMERA_AI_MAX_IMAGE_BYTES` | `8388608` | Batas ukuran file foto |
| `CAMERA_AI_MAX_IMAGE_PIXELS` | `40000000` | Batas dimensi foto |
| `CAMERA_AI_JOB_TIMEOUT_SECONDS` | `10` | Batas waktu per job |
| `CAMERA_AI_QUEUE_MAX` | `32` | Ukuran antrean; penuh → `queue_full` |
| `CAMERA_AI_WORKERS` | `1` | Thread pekerja, dibatasi 1–2 |
| `CAMERA_AI_CLASS_MAP` | COCO | JSON peta id kelas → label bila model bukan COCO |

Dependensi: `onnxruntime`, `numpy`, `Pillow` (hanya untuk jalur model;
tanpanya worker tetap hidup dan menjawab jujur `model_unavailable` /
`image_decoder_unavailable`). Format output model yang didukung: YOLOv8/v11
mentah `[1,4+nc,N]` atau transposenya, dan end-to-end `[1,N,6]`.

## Stream counter (garis virtual)

Default mati. Aktif hanya bila semua terpenuhi: `STREAM_COUNTER_ENABLED=1`,
`STREAM_COUNTER_RTSP_URL` alamat **lokal/LAN** (IP privat, `localhost`, atau
`*.local` — URL publik ditolak), OpenCV tersedia, dan model bersama siap.
Modul ini hanya klien RTSP di LAN; tidak membuka stream ke publik.

| Env | Default | Keterangan |
|---|---|---|
| `STREAM_COUNTER_ENABLED` | `0` | `1` untuk mengaktifkan |
| `STREAM_COUNTER_RTSP_URL` | — | RTSP lokal kamera (jangan tampilkan kredensial di log/chat) |
| `STREAM_COUNTER_LINE` | `0.5,0.1,0.5,0.9` | Garis `x1,y1,x2,y2` ternormalisasi |
| `STREAM_COUNTER_ENTRY_DIRECTION` | — | `A->B` atau `B->A` yang berarti masuk; kosong → `direction:"unknown"` |
| `STREAM_COUNTER_KIND` | — | `people`, `vehicle`, atau kosong (keduanya) |
| `STREAM_COUNTER_CAMERA` | `stream` | Nama `sourceCamera` pada event |
| `STREAM_COUNTER_MAX_FPS` | `5` | Batas frame diproses per detik |
| `STREAM_COUNTER_OUTPUT` | — | File tambahan untuk event JSON (selain stdout) |

Event crossing JSON: `trackId`, `label`, `kind`, `crossing` (`A->B`/`B->A`),
`direction` (`in`/`out`/`unknown`), dan total `counts`.

## Relay Dahua (perbaikan)

Salinan `dahua_relay.py` dengan perbaikan, perilaku lain dipertahankan
(event stream Digest Auth, snapshot, reconnect, exit 78 bila belum
dikonfigurasi):

1. **Arah jujur** — bila `DAHUA_ENTRY_DIRECTION` belum dipetakan ke
   `LeftToRight`/`RightToLeft`, `direction` = `"unknown"` (tidak lagi semua
   dianggap masuk). Isi env itu sesuai posisi kamera setelah dicek di
   lapangan agar arah menjadi `in`/`out`.
2. **Cooldown tidak membuang kendaraan berbeda** — kunci ObjectID + posisi
   bbox; tanpa ObjectID hanya bucket posisi; tanpa keduanya tidak ada
   cooldown buta.
3. **`obj_num`/`object_count`** dari payload kamera bila ada, bukan tetap 1.
4. **bbox ternormalisasi 0–1** — koordinat Dahua 0–8192 dikonversi bila
   ada nilai > 1; bbox mentah disertakan sebagai `bbox_raw`.

## Risiko CPU/RAM (server tiket 4 core / 8 GB)

- Inferensi ONNX CPU model kecil (mis. YOLO nano 640px) umumnya puluhan
 –ratusan ms per foto dan RAM beberapa ratus MB, tapi angka pastinya
  tergantung model; ukur di server sebelum mengaktifkan stream.
- Worker membatasi thread inferensi (2) dan pekerja antrean (maks 2) agar
  tidak merebut CPU API tiket. Antrean penuh menolak job (`queue_full`)
  daripada menumpuk memori.
- Stream counter paling berat: deteksi tiap frame. Batasi
  `STREAM_COUNTER_MAX_FPS` (mulai 2–5) dan pantau CPU; matikan kembali
  (`STREAM_COUNTER_ENABLED=0`) bila API tiket melambat.
- Foto dibatasi ukuran byte + piksel sebelum didekode.

## Tes

```bash
cd wisata-cctv-ai
python3 -m unittest discover -s tests -v
```

Mencakup: fallback `model_unavailable` untuk VIGI dan Dahua, event orang
VIGI + kendaraan Dahua melewati jalur/model yang sama (sesi ONNX palsu),
NMS, letterbox, decode YOLO, antrean terbatas, crossing garis dua arah,
tracking centroid, stream default mati + penolakan URL publik, cooldown
Dahua kendaraan berbeda, arah belum diketahui, `objectCount`, dan konversi
bbox 0–8192.
