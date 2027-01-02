#!/usr/bin/env python3
"""Penghitung garis virtual dari stream RTSP lokal CCTV Wisata.

DEFAULT MATI. Modul ini hanya berjalan bila SEMUA syarat terpenuhi:
- env STREAM_COUNTER_ENABLED=1
- env STREAM_COUNTER_RTSP_URL menunjuk alamat LOKAL (IP privat/loopback/
  link-local, localhost, atau *.local). URL publik ditolak.
- OpenCV (cv2) tersedia untuk membaca frame.
- Model bersama camera-ai tersedia (CAMERA_AI_MODEL + onnxruntime),
  model yang sama dengan analisis foto VIGI/Dahua — bukan model kedua.

Modul ini hanya menjadi KLIEN RTSP di LAN; ia tidak membuka server/stream
apa pun ke publik. Output event JSON per baris ke stdout (dan opsional
file STREAM_COUNTER_OUTPUT).

Logika crossing + tracking centroid murni (tanpa kamera) ada di kelas
CentroidTracker dan StreamCounter agar bisa dites unit.

Arah: garis virtual berarah dari titik P1 ke P2. Sisi titik dihitung dari
tanda cross product. Perpindahan sisi negatif -> positif disebut "A->B",
sebaliknya "B->A". Mana yang berarti masuk/keluar tergantung posisi kamera,
jadi dipetakan operator lewat STREAM_COUNTER_ENTRY_DIRECTION=A->B|B->A.
Bila belum dipetakan, direction event = "unknown" (jangan dianggap masuk).
"""
import ipaddress
import json
import math
import os
import sys
import time
from urllib.parse import urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import camera_ai_worker as worker  # noqa: E402


# --------------------------------------------------------------------------
# Geometri crossing murni
# --------------------------------------------------------------------------

def side_of_line(point, line):
    """Tanda sisi titik terhadap garis berarah P1->P2: -1, 0, atau +1."""
    (x1, y1), (x2, y2) = line
    cross = (x2 - x1) * (point[1] - y1) - (y2 - y1) * (point[0] - x1)
    if cross > 0:
        return 1
    if cross < 0:
        return -1
    return 0


def _segments_intersect(p1, p2, p3, p4):
    def orient(a, b, c):
        val = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])
        if abs(val) < 1e-12:
            return 0
        return 1 if val > 0 else -1

    o1, o2 = orient(p1, p2, p3), orient(p1, p2, p4)
    o3, o4 = orient(p3, p4, p1), orient(p3, p4, p2)
    return o1 != o2 and o3 != o4


def crossing_direction(prev_point, point, line):
    """'A->B' / 'B->A' bila segmen gerak memotong segmen garis, else None.

    A->B = sisi negatif ke positif; B->A = positif ke negatif.
    Gerak yang memotong perpanjangan garis di luar segmen tidak dihitung.
    """
    prev_side = side_of_line(prev_point, line)
    side = side_of_line(point, line)
    if prev_side == 0 or side == 0 or prev_side == side:
        return None
    if not _segments_intersect(prev_point, point, line[0], line[1]):
        return None
    return "A->B" if prev_side < 0 < side else "B->A"


def map_direction(crossing, entry_direction):
    """Petakan crossing ke in/out; belum dipetakan -> 'unknown'."""
    if entry_direction not in ("A->B", "B->A"):
        return "unknown"
    return "in" if crossing == entry_direction else "out"


# --------------------------------------------------------------------------
# Tracking centroid sederhana antar-frame
# --------------------------------------------------------------------------

class CentroidTracker:
    """Pasangkan deteksi antar-frame berdasarkan jarak centroid terdekat.

    Hanya deteksi kategori sama yang dipasangkan. Track yang tidak terlihat
    lebih dari max_age_frames dibuang. Ini tracking kasar untuk garis
    virtual, bukan re-identification.
    """

    def __init__(self, max_distance=0.15, max_age_frames=30):
        self.max_distance = max_distance
        self.max_age_frames = max_age_frames
        self.tracks = {}  # id -> {point, category, label, lastFrame, prevPoint}
        self._next_id = 1

    @staticmethod
    def _point_of(det):
        point = det.get("bottomCenter") or det.get("center") or {}
        return (float(point.get("x", 0.0)), float(point.get("y", 0.0)))

    def update(self, detections, frame_index):
        """Return daftar (track_id, det, prev_point|None) untuk frame ini."""
        # Buang track basi dulu.
        stale = [tid for tid, t in self.tracks.items()
                 if frame_index - t["lastFrame"] > self.max_age_frames]
        for tid in stale:
            del self.tracks[tid]

        pairs = []  # (jarak, track_id, det_index)
        for det_index, det in enumerate(detections):
            point = self._point_of(det)
            for tid, track in self.tracks.items():
                if track["category"] != det.get("category"):
                    continue
                dist = math.hypot(point[0] - track["point"][0],
                                  point[1] - track["point"][1])
                if dist <= self.max_distance:
                    pairs.append((dist, tid, det_index))
        pairs.sort()

        assigned_tracks, assigned_dets, results = set(), {}, []
        for _dist, tid, det_index in pairs:
            if tid in assigned_tracks or det_index in assigned_dets:
                continue
            assigned_tracks.add(tid)
            assigned_dets[det_index] = tid

        for det_index, det in enumerate(detections):
            point = self._point_of(det)
            tid = assigned_dets.get(det_index)
            if tid is None:
                tid = self._next_id
                self._next_id += 1
                prev_point = None
            else:
                prev_point = self.tracks[tid]["point"]
            self.tracks[tid] = {"point": point,
                                "category": det.get("category"),
                                "label": det.get("label"),
                                "lastFrame": frame_index}
            results.append((tid, det, prev_point))
        return results


# --------------------------------------------------------------------------
# Penghitung garis virtual (logika murni, deteksi disuntikkan)
# --------------------------------------------------------------------------

class StreamCounter:
    def __init__(self, line, entry_direction=None, kind=None,
                 source_camera="stream", tracker=None):
        self.line = line  # ((x1,y1),(x2,y2)) ternormalisasi
        self.entry_direction = entry_direction
        self.kind = kind  # None = people+vehicle, atau salah satu
        self.source_camera = source_camera
        self.tracker = tracker or CentroidTracker()
        self.counts = {"A->B": 0, "B->A": 0}
        self._counted = set()  # (track_id, crossing) anti hitung dobel

    def process_detections(self, detections, frame_index, timestamp=None):
        """Proses deteksi satu frame; return daftar event crossing."""
        if self.kind:
            detections = [d for d in detections
                          if d.get("category") == self.kind]
        events = []
        for track_id, det, prev_point in self.tracker.update(
                detections, frame_index):
            if prev_point is None:
                continue
            point = CentroidTracker._point_of(det)
            crossing = crossing_direction(prev_point, point, self.line)
            if crossing is None:
                continue
            key = (track_id, crossing)
            if key in self._counted:
                continue
            self._counted.add(key)
            self.counts[crossing] += 1
            events.append({
                "eventType": "line_crossing",
                "sourceCamera": self.source_camera,
                "kind": det.get("category"),
                "label": det.get("label"),
                "trackId": track_id,
                "crossing": crossing,
                "direction": map_direction(crossing, self.entry_direction),
                "frameIndex": frame_index,
                "timestamp": timestamp,
                "point": {"x": round(point[0], 6), "y": round(point[1], 6)},
                "counts": dict(self.counts),
            })
        return events


# --------------------------------------------------------------------------
# Konfigurasi + validasi URL lokal
# --------------------------------------------------------------------------

def parse_line(raw):
    """'x1,y1,x2,y2' ternormalisasi -> ((x1,y1),(x2,y2)) atau None."""
    try:
        values = [float(v) for v in str(raw).split(",")]
    except (TypeError, ValueError):
        return None
    if len(values) != 4 or any(v < 0.0 or v > 1.0 for v in values):
        return None
    line = ((values[0], values[1]), (values[2], values[3]))
    if line[0] == line[1]:
        return None
    return line


def is_local_rtsp_url(url):
    """True hanya untuk RTSP ke alamat lokal/LAN (bukan publik)."""
    try:
        parsed = urlparse(url)
    except (TypeError, ValueError):
        return False
    if parsed.scheme.lower() not in ("rtsp", "rtsps"):
        return False
    host = (parsed.hostname or "").lower()
    if not host:
        return False
    if host == "localhost" or host.endswith(".local"):
        return True
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        # Hostname biasa tidak bisa dipastikan lokal -> tolak, pakai IP LAN.
        return False
    return ip.is_private or ip.is_loopback or ip.is_link_local


class StreamConfig:
    def __init__(self, env=None):
        env = dict(os.environ if env is None else env)
        self.enabled = str(env.get("STREAM_COUNTER_ENABLED") or "0") \
            .strip() in ("1", "true", "True", "yes")
        self.rtsp_url = (env.get("STREAM_COUNTER_RTSP_URL") or "").strip() \
            or None
        self.line = parse_line(env.get("STREAM_COUNTER_LINE")
                               or "0.5,0.1,0.5,0.9")
        entry = (env.get("STREAM_COUNTER_ENTRY_DIRECTION") or "").strip()
        self.entry_direction = entry if entry in ("A->B", "B->A") else None
        kind = (env.get("STREAM_COUNTER_KIND") or "").strip()
        self.kind = kind if kind in ("people", "vehicle") else None
        self.source_camera = (env.get("STREAM_COUNTER_CAMERA")
                              or "stream").strip()
        self.output_path = (env.get("STREAM_COUNTER_OUTPUT") or "").strip() \
            or None
        try:
            self.max_fps = max(0.1, float(
                env.get("STREAM_COUNTER_MAX_FPS") or 5))
        except ValueError:
            self.max_fps = 5.0


# --------------------------------------------------------------------------
# Runner stream (hanya jalan bila diaktifkan + terkonfigurasi lokal)
# --------------------------------------------------------------------------

def run(config=None, detector=None, emit=None):
    """Return exit code. Tidak pernah membuka stream ke publik."""
    config = config or StreamConfig()
    emit = emit or (lambda obj: print(json.dumps(obj), flush=True))

    if not config.enabled:
        emit({"status": "disabled",
              "reason": "STREAM_COUNTER_ENABLED bukan 1 (default mati)"})
        return 0
    if not config.rtsp_url:
        emit({"status": "not_configured",
              "reason": "STREAM_COUNTER_RTSP_URL belum dikonfigurasi"})
        return 78
    if not is_local_rtsp_url(config.rtsp_url):
        emit({"status": "rejected_non_local_url",
              "reason": "RTSP URL harus alamat lokal/LAN "
                        "(IP privat, localhost, atau *.local)"})
        return 78
    if config.line is None:
        emit({"status": "not_configured",
              "reason": "STREAM_COUNTER_LINE tidak valid (x1,y1,x2,y2 0-1)"})
        return 78
    try:
        import cv2
    except Exception:
        emit({"status": "opencv_unavailable",
              "reason": "paket opencv-python (cv2) tidak tersedia; "
                        "stream tidak dibaca"})
        return 78

    detector = detector or worker.SharedDetector(worker.WorkerConfig())
    available, reason = detector._availability()
    if not available:
        emit({"status": "model_unavailable", "reason": reason,
              "modelInfo": detector.model_info()})
        return 78

    from PIL import Image
    counter = StreamCounter(config.line, config.entry_direction,
                            config.kind, config.source_camera)
    out_fh = open(config.output_path, "a", encoding="utf-8") \
        if config.output_path else None
    capture = cv2.VideoCapture(config.rtsp_url)
    if not capture.isOpened():
        emit({"status": "stream_unavailable",
              "reason": "RTSP lokal tidak bisa dibuka (cek LAN/kamera)"})
        if out_fh:
            out_fh.close()
        return 78
    emit({"status": "running", "sourceCamera": config.source_camera,
          "kind": config.kind, "modelInfo": detector.model_info()})
    frame_index = 0
    min_interval = 1.0 / config.max_fps
    last_processed = 0.0
    try:
        while True:
            ok, frame = capture.read()
            if not ok:
                emit({"status": "stream_ended",
                      "reason": "frame RTSP berhenti terbaca"})
                return 1
            now = time.monotonic()
            if now - last_processed < min_interval:
                continue
            last_processed = now
            frame_index += 1
            rgb = cv2.cvtColor(frame, cv2.COLOR_BGR2RGB)
            image = Image.fromarray(rgb)
            detections = detector.detect_image(image)
            for event in counter.process_detections(
                    detections, frame_index, timestamp=time.time()):
                emit(event)
                if out_fh:
                    out_fh.write(json.dumps(event) + "\n")
                    out_fh.flush()
    except KeyboardInterrupt:
        return 0
    finally:
        capture.release()
        if out_fh:
            out_fh.close()


def main():
    return run()


if __name__ == "__main__":
    sys.exit(main())
