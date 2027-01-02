#!/usr/bin/env python3
"""Worker analisis foto CCTV Wisata — SATU model bersama untuk semua kamera.

Satu model deteksi ONNX (kelas person + kendaraan: car/motorcycle/bus/truck)
dipakai untuk foto/event kamera VIGI (orang) maupun Dahua (kendaraan).
Tidak ada model terpisah per kamera: kedua sumber melewati jalur yang sama
(letterbox -> inferensi -> decode -> NMS -> crop + deskriptor penampilan),
hasil dibedakan lewat field ``sourceCamera`` dan ``kind`` pada job/output.

Kejujuran status:
- Model HANYA dipakai bila path dikonfigurasi via env ``CAMERA_AI_MODEL``
  DAN paket ``onnxruntime`` tersedia DAN file model ada. Worker tidak pernah
  mengunduh model sendiri.
- Bila syarat itu tidak terpenuhi, setiap job dijawab status
  ``model_unavailable`` dengan ``detections=[]`` dan ``count=0``.
  Itu berarti "belum dianalisis", BUKAN "tidak ada orang/kendaraan".

Input job (JSON, satu per baris di stdin, atau file via ``--job``):
  {"eventId": "evt-123", "imagePath": "/path/foto.jpg",
   "kind": "people"|"vehicle", "sourceCamera": "vigi"|"dahua"|...}
  Alternatif foto: "imageBase64": "<base64 JPEG/PNG>" (pengganti imagePath).

Output JSON per job:
  {"eventId", "sourceCamera", "kind", "status", "detections": [
     {"label", "category": "people"|"vehicle", "score",
      "bbox": {"x","y","w","h"} ternormalisasi 0-1 (kiri-atas + ukuran),
      "center": {"x","y"}, "bottomCenter": {"x","y"},
      "crop": {"normalizedBox", "pixelBox", "marginRatio"},
      "appearance": {"type", "vector", "meanColor", "aspectRatio"} | null}],
   "count" (sesuai kind job; total bila kind kosong),
   "countByKind": {"people": n, "vehicle": n},
   "modelInfo": {...}, "elapsedMs", "error": str|null}

Status yang mungkin: ok, model_unavailable, image_decoder_unavailable,
image_error, image_too_large, invalid_job, queue_full, timeout, error.

Antrean terbatas: job stdin masuk queue dengan ukuran maksimum
(CAMERA_AI_QUEUE_MAX) dan 1-2 thread pekerja (CAMERA_AI_WORKERS).
Queue penuh -> job dijawab ``queue_full`` (tidak menumpuk memori).
Timeout per job (CAMERA_AI_JOB_TIMEOUT_SECONDS) dicek antar-tahap;
inferensi ONNX yang sudah berjalan di thread tidak bisa dibatalkan paksa,
jadi hasil yang melewati batas ditandai ``timeout`` dan dibuang.
"""
import base64
import io
import json
import os
import queue
import sys
import threading
import time

# Kelas COCO bawaan model YOLO umum: satu model mengenali orang + kendaraan.
DEFAULT_CLASS_MAP = {
    0: "person",
    2: "car",
    3: "motorcycle",
    5: "bus",
    7: "truck",
}
PEOPLE_LABELS = {"person", "people", "human"}
VEHICLE_LABELS = {"vehicle", "car", "motorcycle", "bus", "truck", "bicycle"}


def category_of(label):
    """Kategori hitungan dari label model: 'people' atau 'vehicle'."""
    label = str(label).lower()
    if label in PEOPLE_LABELS:
        return "people"
    if label in VEHICLE_LABELS:
        return "vehicle"
    return None


def _env_float(env, name, default):
    try:
        return float(env.get(name) or default)
    except (TypeError, ValueError):
        return float(default)


def _env_int(env, name, default):
    try:
        return int(float(env.get(name) or default))
    except (TypeError, ValueError):
        return int(default)


class WorkerConfig:
    """Konfigurasi worker dari environment (lihat README untuk daftar env)."""

    def __init__(self, env=None):
        env = dict(os.environ if env is None else env)
        self.model_path = (env.get("CAMERA_AI_MODEL") or "").strip() or None
        self.input_size = max(64, _env_int(env, "CAMERA_AI_INPUT_SIZE", 640))
        self.conf_threshold = _env_float(env, "CAMERA_AI_CONF", 0.35)
        self.iou_threshold = _env_float(env, "CAMERA_AI_IOU", 0.45)
        self.max_image_bytes = _env_int(
            env, "CAMERA_AI_MAX_IMAGE_BYTES", 8 * 1024 * 1024)
        self.max_image_pixels = _env_int(
            env, "CAMERA_AI_MAX_IMAGE_PIXELS", 40_000_000)
        self.job_timeout = _env_float(
            env, "CAMERA_AI_JOB_TIMEOUT_SECONDS", 10)
        self.queue_max = max(1, _env_int(env, "CAMERA_AI_QUEUE_MAX", 32))
        # Sengaja dibatasi 1-2 thread: server tiket 4 core / 8 GB.
        self.workers = min(2, max(1, _env_int(env, "CAMERA_AI_WORKERS", 1)))
        self.class_map = dict(DEFAULT_CLASS_MAP)
        raw_map = (env.get("CAMERA_AI_CLASS_MAP") or "").strip()
        if raw_map:
            try:
                parsed = json.loads(raw_map)
                self.class_map = {int(k): str(v) for k, v in parsed.items()}
            except (ValueError, TypeError, AttributeError):
                pass  # peta kelas rusak -> pakai bawaan, jangan crash


# --------------------------------------------------------------------------
# Geometri murni (bisa dites tanpa model/kamera)
# --------------------------------------------------------------------------

def letterbox_params(width, height, size):
    """Parameter letterbox: skala + padding agar gambar pas ke size x size."""
    if width <= 0 or height <= 0 or size <= 0:
        raise ValueError("dimensi letterbox tidak valid")
    scale = min(size / width, size / height)
    new_w = int(round(width * scale))
    new_h = int(round(height * scale))
    pad_x = (size - new_w) / 2.0
    pad_y = (size - new_h) / 2.0
    return {"scale": scale, "newWidth": new_w, "newHeight": new_h,
            "padX": pad_x, "padY": pad_y, "size": size}


def unletterbox_box(box, params, width, height):
    """Kotak piksel ruang letterbox (x1,y1,x2,y2) -> ternormalisasi gambar asli."""
    x1, y1, x2, y2 = box
    scale = params["scale"]
    ox1 = (x1 - params["padX"]) / scale / width
    oy1 = (y1 - params["padY"]) / scale / height
    ox2 = (x2 - params["padX"]) / scale / width
    oy2 = (y2 - params["padY"]) / scale / height
    ox1, ox2 = sorted((ox1, ox2))
    oy1, oy2 = sorted((oy1, oy2))
    clamp = lambda v: max(0.0, min(1.0, v))
    ox1, oy1, ox2, oy2 = clamp(ox1), clamp(oy1), clamp(ox2), clamp(oy2)
    return {"x": ox1, "y": oy1, "w": max(0.0, ox2 - ox1),
            "h": max(0.0, oy2 - oy1)}


def box_iou(a, b):
    """IoU dua bbox ternormalisasi format {x,y,w,h}."""
    ax2, ay2 = a["x"] + a["w"], a["y"] + a["h"]
    bx2, by2 = b["x"] + b["w"], b["y"] + b["h"]
    iw = max(0.0, min(ax2, bx2) - max(a["x"], b["x"]))
    ih = max(0.0, min(ay2, by2) - max(a["y"], b["y"]))
    inter = iw * ih
    union = a["w"] * a["h"] + b["w"] * b["h"] - inter
    return inter / union if union > 0 else 0.0


def nms(detections, iou_threshold=0.45):
    """Non-maximum suppression per label, urut skor tertinggi dulu."""
    ordered = sorted(detections, key=lambda d: d["score"], reverse=True)
    kept = []
    for det in ordered:
        suppressed = any(
            other["label"] == det["label"]
            and box_iou(other["bbox"], det["bbox"]) > iou_threshold
            for other in kept)
        if not suppressed:
            kept.append(det)
    return kept


def decode_yolo_output(output, class_map, conf_threshold, params,
                       width, height):
    """Decode output YOLOv8/v11 generik menjadi kandidat deteksi.

    Format yang didukung (batch 1):
    - [1, 4+nc, N]  : keluaran mentah YOLOv8/v11 (cx, cy, w, h, skor kelas…)
    - [1, N, 4+nc]  : versi transposenya
    - [1, N, 6]     : end-to-end NMS-free (x1, y1, x2, y2, skor, kelas)
    Koordinat diasumsikan piksel ruang letterbox; bila semua nilai kotak
    <= 1.5 dianggap ternormalisasi terhadap ukuran input lalu diskalakan.
    Hanya kelas di class_map yang kategorinya people/vehicle yang diambil.
    """
    import numpy as np

    arr = np.asarray(output, dtype=np.float64)
    if arr.ndim == 3:
        arr = arr[0]
    if arr.ndim != 2 or arr.size == 0:
        return []
    size = params["size"]
    candidates = []

    def add(class_id, score, box_pixels):
        label = class_map.get(int(class_id))
        if label is None or category_of(label) is None:
            return
        if score < conf_threshold:
            return
        bbox = unletterbox_box(box_pixels, params, width, height)
        if bbox["w"] <= 0 or bbox["h"] <= 0:
            return
        candidates.append({"label": label, "category": category_of(label),
                           "score": float(score), "bbox": bbox})

    rows, cols = arr.shape
    if cols == 6 and rows != 6:
        # End-to-end: x1, y1, x2, y2, score, class_id
        scale = size if float(np.max(np.abs(arr[:, :4]))) <= 1.5 else 1.0
        for x1, y1, x2, y2, score, class_id in arr:
            add(class_id, score,
                (x1 * scale, y1 * scale, x2 * scale, y2 * scale))
        return candidates

    # Mentah: pastikan bentuk [N, 4+nc]; bila [4+nc, N] transposekan.
    # Heuristik: nc minimal harus menampung id kelas terbesar di class_map,
    # dan N kandidat YOLO biasanya jauh lebih besar dari 4+nc.
    min_nc = (max(class_map) + 1) if class_map else 1
    if cols < 5 and rows >= 5:
        arr = arr.T
    elif rows < cols and rows <= 4 + 256 and cols > 4 + 256:
        arr = arr.T
    elif cols - 4 < min_nc <= rows - 4:
        arr = arr.T
    rows, cols = arr.shape
    if cols < 5:
        return []
    boxes = arr[:, :4]
    scale = size if float(np.max(np.abs(boxes))) <= 1.5 else 1.0
    class_scores = arr[:, 4:]
    for i in range(rows):
        class_id = int(np.argmax(class_scores[i]))
        score = float(class_scores[i, class_id])
        cx, cy, w, h = (float(v) * scale for v in boxes[i])
        add(class_id, score,
            (cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2))
    return candidates


# --------------------------------------------------------------------------
# Crop + deskriptor penampilan (jalur sama untuk VIGI dan Dahua)
# --------------------------------------------------------------------------

def crop_info(bbox, width, height, margin_ratio=0.10):
    """Info crop per deteksi: kotak ternormalisasi + piksel, dengan margin."""
    mx = bbox["w"] * margin_ratio
    my = bbox["h"] * margin_ratio
    clamp = lambda v: max(0.0, min(1.0, v))
    x1 = clamp(bbox["x"] - mx)
    y1 = clamp(bbox["y"] - my)
    x2 = clamp(bbox["x"] + bbox["w"] + mx)
    y2 = clamp(bbox["y"] + bbox["h"] + my)
    return {
        "normalizedBox": {"x": x1, "y": y1, "w": x2 - x1, "h": y2 - y1},
        "pixelBox": {"x": int(round(x1 * width)), "y": int(round(y1 * height)),
                     "w": int(round((x2 - x1) * width)),
                     "h": int(round((y2 - y1) * height))},
        "marginRatio": margin_ratio,
    }


def appearance_descriptor(image, bbox):
    """Deskriptor penampilan sederhana dari crop (bukan pengenalan wajah).

    Vektor luminansi grid 4x4 ternormalisasi + warna rata-rata + rasio aspek.
    Cukup sebagai bahan pembeda penampilan kasar di sisi API; bukan jaminan
    identitas orang/kendaraan yang sama.
    """
    width, height = image.size
    info = crop_info(bbox, width, height)
    px = info["pixelBox"]
    box = (px["x"], px["y"], px["x"] + max(1, px["w"]),
           px["y"] + max(1, px["h"]))
    crop = image.crop(box).convert("RGB")
    small = crop.resize((4, 4))
    pixels = list(small.getdata())
    luminance = [(0.299 * r + 0.587 * g + 0.114 * b) / 255.0
                 for r, g, b in pixels]
    mean = sum(luminance) / len(luminance) if luminance else 0.0
    vector = [round(v - mean, 4) for v in luminance]
    full = crop.resize((16, 16))
    data = list(full.getdata())
    mean_color = [round(sum(c[i] for c in data) / len(data) / 255.0, 4)
                  for i in range(3)] if data else [0.0, 0.0, 0.0]
    aspect = (bbox["w"] * width) / max(1.0, bbox["h"] * height)
    return {"type": "grid-luminance-v1", "vector": vector,
            "meanColor": mean_color, "aspectRatio": round(aspect, 4)}


def enrich_detection(det, image):
    """Tambahkan center/bottomCenter/crop/appearance ke satu deteksi."""
    bbox = det["bbox"]
    width, height = image.size
    det = dict(det)
    det["score"] = round(float(det["score"]), 4)
    det["bbox"] = {k: round(float(v), 6) for k, v in bbox.items()}
    det["center"] = {"x": round(bbox["x"] + bbox["w"] / 2, 6),
                     "y": round(bbox["y"] + bbox["h"] / 2, 6)}
    det["bottomCenter"] = {"x": round(bbox["x"] + bbox["w"] / 2, 6),
                           "y": round(bbox["y"] + bbox["h"], 6)}
    det["crop"] = crop_info(bbox, width, height)
    try:
        det["appearance"] = appearance_descriptor(image, bbox)
    except Exception:
        det["appearance"] = None
    return det


# --------------------------------------------------------------------------
# Detektor bersama (satu model untuk VIGI + Dahua)
# --------------------------------------------------------------------------

class SharedDetector:
    """Satu sesi ONNX bersama; dipakai ulang untuk semua kamera/kind.

    ``session`` bisa disuntikkan untuk tes. Di produksi sesi dibuat malas
    (lazy) sekali saja dari CAMERA_AI_MODEL bila onnxruntime tersedia.
    """

    def __init__(self, config, session=None):
        self.config = config
        self._session = session
        self._session_injected = session is not None
        self._load_error = None
        self._lock = threading.Lock()

    def model_info(self):
        cfg = self.config
        available, reason = self._availability()
        return {
            "shared": True,
            "configured": bool(cfg.model_path),
            "modelFile": os.path.basename(cfg.model_path)
            if cfg.model_path else None,
            "available": available,
            "reason": reason,
            "runtime": "onnxruntime" if available else None,
            "inputSize": cfg.input_size,
            "classes": sorted(set(cfg.class_map.values())),
            "categories": ["people", "vehicle"],
        }

    def _availability(self):
        if self._session is not None:
            return True, None
        if not self.config.model_path:
            return False, "CAMERA_AI_MODEL belum dikonfigurasi"
        if not os.path.isfile(self.config.model_path):
            return False, "file model CAMERA_AI_MODEL tidak ditemukan"
        try:
            import onnxruntime  # noqa: F401
        except Exception:
            return False, "paket onnxruntime tidak tersedia"
        if self._load_error:
            return False, self._load_error
        return True, None

    def _get_session(self):
        if self._session is not None:
            return self._session
        with self._lock:
            if self._session is not None:
                return self._session
            available, reason = self._availability()
            if not available:
                raise ModelUnavailable(reason)
            try:
                import onnxruntime as ort
                options = ort.SessionOptions()
                # Batasi thread inferensi agar tidak merebut CPU API tiket.
                options.intra_op_num_threads = 2
                options.inter_op_num_threads = 1
                self._session = ort.InferenceSession(
                    self.config.model_path, sess_options=options,
                    providers=["CPUExecutionProvider"])
            except Exception as exc:
                self._load_error = f"gagal memuat model: {type(exc).__name__}"
                raise ModelUnavailable(self._load_error)
            return self._session

    def detect_image(self, image):
        """Deteksi orang+kendaraan pada gambar PIL. Raise ModelUnavailable."""
        import numpy as np

        cfg = self.config
        session = self._get_session()
        width, height = image.size
        params = letterbox_params(width, height, cfg.input_size)
        tensor = self._preprocess(image, params)
        input_name = session.get_inputs()[0].name
        outputs = session.run(None, {input_name: tensor})
        if not outputs:
            return []
        candidates = decode_yolo_output(
            outputs[0], cfg.class_map, cfg.conf_threshold,
            params, width, height)
        kept = nms(candidates, cfg.iou_threshold)
        return [enrich_detection(det, image) for det in kept]

    def _preprocess(self, image, params):
        """Letterbox abu-abu 114, normalisasi 0-1, tensor NCHW float32."""
        import numpy as np
        from PIL import Image

        size = params["size"]
        resized = image.convert("RGB").resize(
            (params["newWidth"], params["newHeight"]))
        canvas = Image.new("RGB", (size, size), (114, 114, 114))
        canvas.paste(resized, (int(round(params["padX"])),
                               int(round(params["padY"]))))
        arr = np.asarray(canvas, dtype=np.float32) / 255.0
        return np.expand_dims(np.transpose(arr, (2, 0, 1)), axis=0)


class ModelUnavailable(Exception):
    pass


# --------------------------------------------------------------------------
# Analisis job (jalur yang sama untuk event VIGI maupun Dahua)
# --------------------------------------------------------------------------

def _base_result(job, detector, status, error=None):
    return {
        "eventId": job.get("eventId"),
        "sourceCamera": job.get("sourceCamera"),
        "kind": job.get("kind"),
        "status": status,
        "detections": [],
        "count": 0,
        "countByKind": {"people": 0, "vehicle": 0},
        "modelInfo": detector.model_info(),
        "elapsedMs": None,
        "error": error,
    }


def _load_image(job, config):
    """Baca foto job dengan batas ukuran. Return (image, status, error)."""
    raw = None
    if job.get("imageBase64"):
        try:
            raw = base64.b64decode(job["imageBase64"], validate=True)
        except Exception:
            return None, "image_error", "imageBase64 tidak valid"
    elif job.get("imagePath"):
        path = str(job["imagePath"])
        try:
            if os.path.getsize(path) > config.max_image_bytes:
                return None, "image_too_large", "file foto melebihi batas ukuran"
            with open(path, "rb") as fh:
                raw = fh.read(config.max_image_bytes + 1)
        except OSError as exc:
            return None, "image_error", f"foto tidak terbaca: {type(exc).__name__}"
    else:
        return None, "invalid_job", "job wajib punya imagePath atau imageBase64"
    if raw is None or len(raw) == 0:
        return None, "image_error", "foto kosong"
    if len(raw) > config.max_image_bytes:
        return None, "image_too_large", "foto melebihi batas ukuran"
    try:
        from PIL import Image
    except Exception:
        return None, "image_decoder_unavailable", \
            "paket Pillow tidak tersedia untuk membaca foto"
    try:
        image = Image.open(io.BytesIO(raw))
        width, height = image.size
        if width <= 0 or height <= 0 or \
                width * height > config.max_image_pixels:
            return None, "image_too_large", "dimensi foto melebihi batas piksel"
        image.load()
        return image.convert("RGB"), None, None
    except Exception as exc:
        return None, "image_error", f"foto rusak/tidak dikenal: {type(exc).__name__}"


def analyze_job(job, detector, config=None):
    """Analisis satu job foto. Satu jalur untuk VIGI (people) & Dahua (vehicle)."""
    config = config or detector.config
    started = time.monotonic()
    deadline = started + config.job_timeout

    def finish(result):
        result["elapsedMs"] = int(round((time.monotonic() - started) * 1000))
        return result

    if not isinstance(job, dict):
        result = _base_result({}, detector, "invalid_job", "job bukan objek JSON")
        return finish(result)
    kind = job.get("kind")
    if kind is not None and kind not in ("people", "vehicle"):
        return finish(_base_result(
            job, detector, "invalid_job", "kind harus 'people' atau 'vehicle'"))

    available, reason = detector._availability()
    if not available:
        # Jujur: belum dianalisis sama sekali, bukan "tidak ada objek".
        return finish(_base_result(job, detector, "model_unavailable", reason))

    image, status, error = _load_image(job, config)
    if image is None:
        return finish(_base_result(job, detector, status, error))
    if time.monotonic() > deadline:
        return finish(_base_result(job, detector, "timeout",
                                   "melewati batas waktu sebelum inferensi"))
    try:
        detections = detector.detect_image(image)
    except ModelUnavailable as exc:
        return finish(_base_result(job, detector, "model_unavailable", str(exc)))
    except Exception as exc:
        return finish(_base_result(job, detector, "error",
                                   f"inferensi gagal: {type(exc).__name__}"))
    if time.monotonic() > deadline:
        return finish(_base_result(job, detector, "timeout",
                                   "inferensi melewati batas waktu per job"))

    count_by_kind = {"people": 0, "vehicle": 0}
    for det in detections:
        count_by_kind[det["category"]] += 1
    result = _base_result(job, detector, "ok")
    result["detections"] = detections
    result["countByKind"] = count_by_kind
    result["count"] = count_by_kind[kind] if kind else len(detections)
    return finish(result)


# --------------------------------------------------------------------------
# Antrean terbatas + CLI
# --------------------------------------------------------------------------

class BoundedJobQueue:
    """Antrean job terbatas dengan 1-2 thread pekerja."""

    def __init__(self, detector, config, on_result):
        self.detector = detector
        self.config = config
        self.on_result = on_result
        self._queue = queue.Queue(maxsize=config.queue_max)
        self._threads = []
        for i in range(config.workers):
            thread = threading.Thread(target=self._worker, daemon=True,
                                      name=f"camera-ai-{i}")
            thread.start()
            self._threads.append(thread)

    def submit(self, job):
        """True bila masuk antrean; False bila penuh (jawab queue_full)."""
        try:
            self._queue.put_nowait(job)
            return True
        except queue.Full:
            return False

    def _worker(self):
        while True:
            job = self._queue.get()
            try:
                if job is None:
                    return
                self.on_result(analyze_job(job, self.detector, self.config))
            finally:
                self._queue.task_done()

    def close(self):
        self._queue.join()
        for _ in self._threads:
            self._queue.put(None)
        for thread in self._threads:
            thread.join(timeout=5)


def serve_stdin(detector, config, instream=None, outstream=None):
    """Baca job JSON per baris dari stdin, tulis hasil JSON per baris."""
    instream = instream or sys.stdin
    outstream = outstream or sys.stdout
    lock = threading.Lock()

    def emit(result):
        with lock:
            outstream.write(json.dumps(result) + "\n")
            outstream.flush()

    jobs = BoundedJobQueue(detector, config, emit)
    for line in instream:
        line = line.strip()
        if not line:
            continue
        try:
            job = json.loads(line)
        except ValueError:
            emit(_base_result({}, detector, "invalid_job", "baris bukan JSON"))
            continue
        if not jobs.submit(job):
            emit(_base_result(job if isinstance(job, dict) else {},
                              detector, "queue_full",
                              "antrean analisis penuh, job ditolak"))
    jobs.close()
    return 0


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    config = WorkerConfig()
    detector = SharedDetector(config)
    if argv[:1] == ["--check"]:
        info = detector.model_info()
        print(json.dumps({"status": "ok" if info["available"]
                          else "model_unavailable", "modelInfo": info}))
        return 0
    if argv[:1] == ["--job"] and len(argv) == 2:
        with open(argv[1], "r", encoding="utf-8") as fh:
            job = json.load(fh)
        print(json.dumps(analyze_job(job, detector, config)))
        return 0
    if argv:
        print("pakai: camera_ai_worker.py [--check | --job file.json] "
              "(tanpa argumen: job JSON per baris dari stdin)",
              file=sys.stderr)
        return 64
    return serve_stdin(detector, config)


if __name__ == "__main__":
    sys.exit(main())
