#!/usr/bin/env python3
"""Tes relay Dahua dengan mock kamera + mock penerima Wisata API."""
import base64
import json
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import dahua_relay

JPEG = b"\xff\xd8\xff\xe0mock-jpeg\xff\xd9"
START = ('Code=CrossLineDetection;action=Start;index=0;data='
         '{"Direction":"LeftToRight","Object":{"ObjectID":42,'
         '"BoundingBox":[100,200,300,400]}}')
STOP = 'Code=CrossLineDetection;action=Stop;index=0;data={"Object":{"ObjectID":42}}'
MOTION = 'Code=VideoMotion;action=Start;index=0'


class MockDahua(BaseHTTPRequestHandler):
    hits = 0

    def log_message(self, *a):
        pass

    def do_GET(self):
        if "eventManager" in self.path:
            MockDahua.hits += 1
            body = ("\r\n".join(
                ["Heartbeat", START, START, STOP, MOTION]) + "\r\n").encode()
        elif "snapshot" in self.path:
            body = JPEG
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class MockApi(BaseHTTPRequestHandler):
    received = []

    def log_message(self, *a):
        pass

    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        MockApi.received.append((self.path, json.loads(raw)))
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")


def serve(handler):
    srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


class RelayTest(unittest.TestCase):
    def test_start_once_with_snapshot_stop_ignored_reconnect(self):
        dahua = serve(MockDahua)
        api = serve(MockApi)
        cfg = {
            "DAHUA_HOST": "127.0.0.1", "DAHUA_PORT": str(dahua.server_port),
            "DAHUA_USER": "mock", "DAHUA_PASSWORD": "mock",
            "DAHUA_ENTRY_DIRECTION": "LeftToRight",
            "WISATA_CAMERA_TOKEN": "token-mock",
            "WISATA_API_BASE": f"http://127.0.0.1:{api.server_port}",
        }
        relay = dahua_relay.Relay(cfg)
        relay.run(max_reconnects=1)  # stream tutup -> sambung ulang sekali
        self.assertEqual(MockDahua.hits, 2)  # reconnect terbukti
        # Start dobel kena cooldown, Stop & VideoMotion diabaikan;
        # sesudah reconnect cooldown masih berlaku jadi tetap 1 kiriman.
        self.assertEqual(len(MockApi.received), 1)
        path, payload = MockApi.received[0]
        self.assertTrue(path.startswith("/api/camera/dahua/"))
        self.assertEqual(payload["event_type"], "Tripwire Vehicle")
        self.assertEqual(payload["direction"], "in")
        self.assertEqual(payload["track_id"], "42")
        self.assertEqual(base64.b64decode(payload["image"]), JPEG)
        dahua.shutdown(); api.shutdown()

    def test_parse_and_direction(self):
        ev = dahua_relay.parse_event_line(START)
        self.assertEqual(ev["Code"], "CrossLineDetection")
        self.assertEqual(
            dahua_relay.event_direction(ev["data"], "RightToLeft"), "out")
        self.assertIsNone(dahua_relay.parse_event_line("Heartbeat"))


if __name__ == "__main__":
    unittest.main()
