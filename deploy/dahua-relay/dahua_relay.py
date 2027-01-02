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
"""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

REQUIRED = ("DAHUA_HOST", "DAHUA_USER", "DAHUA_PASSWORD", "WISATA_CAMERA_TOKEN")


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
    """Petakan arah Dahua ke in/out. entry_direction: LeftToRight,
    RightToLeft, atau Any (semua dianggap masuk)."""
    raw = str(data.get("Direction") or data.get("direction") or "")
    if entry_direction in ("LeftToRight", "RightToLeft"):
        if raw == entry_direction:
            return "in"
        if raw in ("LeftToRight", "RightToLeft"):
            return "out"
    return "in"


def build_payload(event, cfg, snapshot_b64=None):
    data = event.get("data") or {}
    obj = data.get("Object") if isinstance(data.get("Object"), dict) else {}
    track = obj.get("ObjectID") or data.get("ObjectID") or data.get("TrackID")
    payload = {
        "device_name": cfg.get("DAHUA_NAME") or "Dahua Kendaraan",
        "event_type": "Tripwire Vehicle",
        "direction": event_direction(data, cfg.get("DAHUA_ENTRY_DIRECTION", "Any")),
        "dateTime": datetime.now(timezone.utc).isoformat(),
        "obj_num": 1,
    }
    if track is not None:
        payload["track_id"] = str(track)
    bbox = obj.get("BoundingBox")
    if isinstance(bbox, list) and len(bbox) == 4:
        payload["bbox"] = bbox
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
        self._seen = {}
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

    def handle(self, event):
        if event.get("Code") != "CrossLineDetection":
            return False
        if (event.get("action") or "").lower() != "start":
            return False
        data = event.get("data") or {}
        obj = data.get("Object") if isinstance(data.get("Object"), dict) else {}
        key = str(obj.get("ObjectID") or data.get("ObjectID")
                  or f"rule-{event.get('index', 0)}")
        now = time.monotonic()
        if now - self._seen.get(key, -1e9) < self.cooldown:
            log(f"event dobel/cooldown diabaikan (objek {key})")
            return False
        self._seen[key] = now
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
