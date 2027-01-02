#!/usr/bin/env python3
"""Relay event Tripwire Dahua ke penerima Dahua Wisata API.

Kamera Dahua seri ini tidak punya Send Command/HTTP Push, jadi relay yang
terhubung ke kamera (satu LAN) lewat event stream HTTP Digest Auth:
  /cgi-bin/eventManager.cgi?action=attach&codes=[CrossLineDetection]
Hanya CrossLineDetection action=Start yang diteruskan sebagai kendaraan
Line Crossing, lengkap snapshot bila berhasil diambil. Token penerima
dibaca dari environment (WISATA_CAMERA_TOKEN) dan tidak pernah dicetak.
Konfigurasi kamera dibaca dari environment (systemd EnvironmentFile
/etc/wisata/dahua-relay.env). Tanpa dependensi di luar stdlib Python 3.

Perbaikan dari versi sebelumnya:
1. Arah jujur: bila DAHUA_ENTRY_DIRECTION belum dipetakan ke
   LeftToRight/RightToLeft, direction = "unknown" — TIDAK lagi dianggap
   semua kendaraan masuk. Arah mentah kamera yang tidak dikenal/kosong
   juga "unknown" walau pemetaan sudah diisi.
2. Cooldown tidak membuang kendaraan berbeda: kunci cooldown =
   ObjectID + posisi bbox. Kendaraan lain (ObjectID beda) selalu lolos;
   ObjectID sama tapi posisi bbox jauh berbeda juga lolos. Tanpa
   ObjectID, cooldown hanya memakai bucket posisi bbox; tanpa ObjectID
   dan tanpa bbox tidak ada cooldown buta (event diteruskan).
3. objectCount/obj_num diambil dari payload kamera bila ada
   (ObjectCount/objectCount/Count atau panjang daftar Objects),
   bukan tetap 1.
4. bbox diverifikasi formatnya dan dikonversi ke ternormalisasi 0-1:
   koordinat Dahua 0-8192 dibagi 8192 bila ada nilai > 1. bbox mentah
   tetap disertakan sebagai bbox_raw untuk audit.
"""
import base64
import json
import math
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

REQUIRED = ("DAHUA_HOST", "DAHUA_USER", "DAHUA_PASSWORD", "WISATA_CAMERA_TOKEN")
DAHUA_COORD_MAX = 8192.0
# ObjectID sama dianggap kendaraan/posisi berbeda bila pusat bbox bergeser
# lebih dari ini (ternormalisasi) dari event terakhir yang diteruskan.
BBOX_MOVE_THRESHOLD = 0.25
# Bucket posisi untuk cooldown tanpa ObjectID (grid ternormalisasi).
BBOX_BUCKET_SIZE = 0.05


def log(msg):
    print(f"[{datetime.now(timezone.utc).isoformat()}] {msg}", flush=True)


def parse_event_line(line):
    """Parse 'Code=CrossLineDetection;action=Start;index=0;data={...}'."""
    line = line.strip()
    if not line or "=" not in line:
        return None
    head, _, data_raw = line.partition(";data=")
    fields = {}
    for part in head.split(";"):
        if "=" in part:
            k, v = part.split("=", 1)
            fields[k.strip()] = v.strip()
    if "Code" not in fields:
        return None
    data = {}
    if data_raw:
        try:
            data = json.loads(data_raw)
        except ValueError:
            data = {}
    fields["data"] = data if isinstance(data, dict) else {}
    return fields


def event_direction(data, entry_direction):
    """Petakan arah Dahua ke in/out/unknown.

    entry_direction harus LeftToRight atau RightToLeft (arah yang berarti
    masuk, sesuai posisi kamera). Bila belum dipetakan (kosong/Any/lainnya)
    atau arah mentah kamera tidak dikenal, hasilnya "unknown" — relay
    tidak mengarang arah masuk.
    """
    raw = str(data.get("Direction") or data.get("direction") or "")
    if entry_direction not in ("LeftToRight", "RightToLeft"):
        return "unknown"
    if raw == entry_direction:
        return "in"
    if raw in ("LeftToRight", "RightToLeft"):
        return "out"
    return "unknown"


def _first_object(data):
    obj = data.get("Object") if isinstance(data.get("Object"), dict) else None
    if obj is not None:
        return obj
    objects = data.get("Objects")
    if isinstance(objects, list) and objects and isinstance(objects[0], dict):
        return objects[0]
    return {}


def object_count(data):
    """Jumlah objek dari payload kamera bila ada; default 1."""
    for key in ("ObjectCount", "objectCount", "Count", "count",
                "ObjNum", "obj_num"):
        value = data.get(key)
        try:
            count = int(value)
        except (TypeError, ValueError):
            continue
        if count > 0:
            return count
    objects = data.get("Objects")
    if isinstance(objects, list) and objects:
        return len(objects)
    return 1


def normalize_bbox(bbox):
    """Verifikasi bbox [x1,y1,x2,y2] -> ternormalisasi 0-1, atau None.

    Koordinat Dahua memakai skala 0-8192; bila ada nilai > 1, semua nilai
    dibagi 8192. Bbox yang sudah ternormalisasi dibiarkan (dijepit 0-1,
    urutan sudut dibetulkan). Format rusak -> None.
    """
    if not isinstance(bbox, (list, tuple)) or len(bbox) != 4:
        return None
    try:
        values = [float(v) for v in bbox]
    except (TypeError, ValueError):
        return None
    if any(math.isnan(v) or math.isinf(v) for v in values):
        return None
    if any(v > 1.0 for v in values):
        values = [v / DAHUA_COORD_MAX for v in values]
    clamp = lambda v: max(0.0, min(1.0, v))
    x1, y1, x2, y2 = (clamp(v) for v in values)
    x1, x2 = sorted((x1, x2))
    y1, y2 = sorted((y1, y2))
    if x2 - x1 <= 0 or y2 - y1 <= 0:
        return None
    return [round(x1, 6), round(y1, 6), round(x2, 6), round(y2, 6)]


def bbox_center(bbox_norm):
    if not bbox_norm:
        return None
    return ((bbox_norm[0] + bbox_norm[2]) / 2.0,
            (bbox_norm[1] + bbox_norm[3]) / 2.0)


def cooldown_key(event):
    """Kunci cooldown: ObjectID + bucket posisi bbox.

    Return None bila tidak ada ObjectID dan tidak ada bbox valid —
    artinya jangan cooldown buta, event diteruskan.
    """
    data = event.get("data") or {}
    obj = _first_object(data)
    track = obj.get("ObjectID") or data.get("ObjectID") or data.get("TrackID")
    center = bbox_center(normalize_bbox(obj.get("BoundingBox")))
    if track is not None:
        if center is None:
            return f"obj-{track}"
        bucket = (int(center[0] / BBOX_BUCKET_SIZE),
                  int(center[1] / BBOX_BUCKET_SIZE))
        return f"obj-{track}@{bucket[0]},{bucket[1]}"
    if center is not None:
        bucket = (int(center[0] / BBOX_BUCKET_SIZE),
                  int(center[1] / BBOX_BUCKET_SIZE))
        return f"pos@{bucket[0]},{bucket[1]}"
    return None


def build_payload(event, cfg, snapshot_b64=None):
    data = event.get("data") or {}
    obj = _first_object(data)
    track = obj.get("ObjectID") or data.get("ObjectID") or data.get("TrackID")
    direction = event_direction(data, cfg.get("DAHUA_ENTRY_DIRECTION"))
    count = object_count(data)
    payload = {
        "device_name": cfg.get("DAHUA_NAME") or "Dahua Kendaraan",
        "event_type": "Tripwire Vehicle",
        "direction": direction,
        "direction_known": direction in ("in", "out"),
        "dateTime": datetime.now(timezone.utc).isoformat(),
        "obj_num": count,
        "object_count": count,
    }
    raw_direction = data.get("Direction") or data.get("direction")
    if raw_direction:
        payload["direction_raw"] = str(raw_direction)
    if track is not None:
        payload["track_id"] = str(track)
    bbox_raw = obj.get("BoundingBox")
    bbox_norm = normalize_bbox(bbox_raw)
    if bbox_norm is not None:
        payload["bbox"] = bbox_norm
        payload["bbox_raw"] = bbox_raw
    if snapshot_b64:
        payload["image"] = snapshot_b64
    return payload


class Relay:
    def __init__(self, cfg):
        self.cfg = cfg
        self.host = cfg["DAHUA_HOST"]
        self.port = int(cfg.get("DAHUA_PORT") or 80)
        self.channel = int(cfg.get("DAHUA_CHANNEL") or 1)
        self.cooldown = float(cfg.get("DAHUA_COOLDOWN_SECONDS") or 5)
        self.api_base = (cfg.get("WISATA_API_BASE") or "http://127.0.0.1:8787").rstrip("/")
        self._seen = {}  # kunci cooldown -> (waktu monotonic, pusat bbox|None)
        mgr = urllib.request.HTTPPasswordMgrWithDefaultRealm()
        mgr.add_password(None, f"http://{self.host}:{self.port}/",
                         cfg["DAHUA_USER"], cfg["DAHUA_PASSWORD"])
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPDigestAuthHandler(mgr),
            urllib.request.HTTPBasicAuthHandler(mgr))

    def snapshot_b64(self):
        url = (f"http://{self.host}:{self.port}"
               f"/cgi-bin/snapshot.cgi?channel={self.channel}")
        try:
            with self.opener.open(url, timeout=10) as resp:
                raw = resp.read(4_000_000)
            if raw[:2] == b"\xff\xd8":  # JPEG
                return base64.b64encode(raw).decode()
            log("snapshot bukan JPEG, event dikirim tanpa foto")
        except Exception as exc:  # foto gagal tidak boleh menggagalkan hitungan
            log(f"snapshot gagal ({type(exc).__name__}), event dikirim tanpa foto")
        return None

    def send(self, payload):
        token = urllib.parse.quote(self.cfg["WISATA_CAMERA_TOKEN"], safe="")
        req = urllib.request.Request(
            f"{self.api_base}/api/camera/dahua/{token}",
            data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json"}, method="POST")
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status

    def _is_cooldown_duplicate(self, event, now=None):
        """True hanya untuk event yang benar-benar dobel.

        Kendaraan berbeda (ObjectID beda, atau posisi bbox jauh) tidak
        dibuang. Tanpa ObjectID+bbox tidak ada cooldown buta.
        """
        now = time.monotonic() if now is None else now
        key = cooldown_key(event)
        if key is None:
            return False
        data = event.get("data") or {}
        obj = _first_object(data)
        center = bbox_center(normalize_bbox(obj.get("BoundingBox")))
        # Bersihkan entri basi agar dict tidak tumbuh tanpa batas.
        stale = [k for k, (seen_at, _) in self._seen.items()
                 if now - seen_at >= self.cooldown]
        for k in stale:
            del self._seen[k]
        previous = self._seen.get(key)
        if previous is not None:
            seen_at, prev_center = previous
            if now - seen_at < self.cooldown:
                if center is not None and prev_center is not None:
                    moved = math.hypot(center[0] - prev_center[0],
                                       center[1] - prev_center[1])
                    if moved > BBOX_MOVE_THRESHOLD:
                        self._seen[key] = (now, center)
                        return False
                return True
        self._seen[key] = (now, center)
        return False

    def handle(self, event):
        if event.get("Code") != "CrossLineDetection":
            return False
        if (event.get("action") or "").lower() != "start":
            return False
        if self._is_cooldown_duplicate(event):
            log("event dobel/cooldown diabaikan "
                f"(kunci {cooldown_key(event)})")
            return False
        payload = build_payload(event, self.cfg, self.snapshot_b64())
        status = self.send(payload)
        log(f"kendaraan {payload['direction']} terkirim ke Wisata API (HTTP {status})")
        return True

    def stream_once(self):
        codes = urllib.parse.quote("[CrossLineDetection]", safe="[]")
        url = (f"http://{self.host}:{self.port}/cgi-bin/eventManager.cgi"
               f"?action=attach&heartbeat=10&codes={codes}")
        with self.opener.open(url, timeout=30) as resp:
            for raw in resp:
                line = raw.decode("utf-8", "replace")
                if line.lower().startswith("heartbeat"):
                    continue
                event = parse_event_line(line)
                if event:
                    try:
                        self.handle(event)
                    except Exception as exc:
                        log(f"gagal meneruskan event: {type(exc).__name__}: {exc}")

    def run(self, max_reconnects=None):
        delay, attempts = 2, 0
        while True:
            try:
                log(f"terhubung ke event stream Dahua {self.host}:{self.port}")
                self.stream_once()
                log("event stream Dahua tertutup")
                delay = 2
            except Exception as exc:
                log(f"koneksi Dahua gagal: {type(exc).__name__}: {exc}")
            attempts += 1
            if max_reconnects is not None and attempts > max_reconnects:
                return attempts
            log(f"sambung ulang dalam {delay} detik")
            time.sleep(delay)
            delay = min(delay * 2, 60)


def main():
    cfg = dict(os.environ)
    missing = [k for k in REQUIRED if not cfg.get(k)]
    if missing:
        print("Relay Dahua belum dikonfigurasi, kurang: " + ", ".join(missing)
              + ". Isi /etc/wisata/dahua-relay.env lalu aktifkan service.",
              file=sys.stderr)
        return 78  # EX_CONFIG; unit systemd tidak me-restart exit ini
    Relay(cfg).run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
