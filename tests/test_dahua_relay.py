#!/usr/bin/env python3
"""Tes perbaikan relay Dahua: arah unknown, cooldown, objectCount, bbox."""
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__),
                                "..", "deploy", "dahua-relay"))
import dahua_relay as relay  # noqa: E402

CFG = {
    "DAHUA_HOST": "127.0.0.1", "DAHUA_USER": "mock",
    "DAHUA_PASSWORD": "mock", "WISATA_CAMERA_TOKEN": "token-mock",
    "DAHUA_COOLDOWN_SECONDS": "5",
}


def event(data, index=0):
    return {"Code": "CrossLineDetection", "action": "Start",
            "index": str(index), "data": data}


def vehicle(object_id=None, bbox=None, direction="LeftToRight", **extra):
    obj = {}
    if object_id is not None:
        obj["ObjectID"] = object_id
    if bbox is not None:
        obj["BoundingBox"] = bbox
    data = {"Direction": direction, "Object": obj}
    data.update(extra)
    return event(data)


class DirectionTest(unittest.TestCase):
    def test_arah_belum_dipetakan_unknown_bukan_masuk(self):
        data = {"Direction": "LeftToRight"}
        for entry in (None, "", "Any", "ngawur"):
            self.assertEqual(relay.event_direction(data, entry), "unknown")
        payload = relay.build_payload(vehicle(1), dict(CFG))
        self.assertEqual(payload["direction"], "unknown")
        self.assertFalse(payload["direction_known"])
        self.assertEqual(payload["direction_raw"], "LeftToRight")

    def test_arah_terpetakan_in_out(self):
        self.assertEqual(relay.event_direction(
            {"Direction": "LeftToRight"}, "LeftToRight"), "in")
        self.assertEqual(relay.event_direction(
            {"Direction": "RightToLeft"}, "LeftToRight"), "out")
        # Arah mentah kosong/tidak dikenal tetap unknown walau terpetakan.
        self.assertEqual(relay.event_direction({}, "LeftToRight"), "unknown")
        self.assertEqual(relay.event_direction(
            {"Direction": "Both"}, "LeftToRight"), "unknown")


class CooldownTest(unittest.TestCase):
    def setUp(self):
        self.relay = relay.Relay(dict(CFG))

    def test_kendaraan_berbeda_tidak_dibuang_cooldown(self):
        now = 1000.0
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(1, [100, 100, 500, 500]), now=now))
        # ObjectID beda pada detik yang sama: kendaraan lain, harus lolos.
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(2, [100, 100, 500, 500]), now=now + 0.1))
        # ObjectID sama, posisi sama, masih cooldown: dobel.
        self.assertTrue(self.relay._is_cooldown_duplicate(
            vehicle(1, [100, 100, 500, 500]), now=now + 0.2))
        # Sesudah cooldown lewat: lolos lagi.
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(1, [100, 100, 500, 500]), now=now + 6))

    def test_objectid_sama_posisi_jauh_lolos(self):
        now = 2000.0
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(7, [0, 0, 800, 800]), now=now))
        # Pusat bbox pindah jauh (kiri-atas -> kanan-bawah): bukan dobel.
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(7, [7000, 7000, 8000, 8000]), now=now + 0.5))

    def test_tanpa_objectid_tidak_cooldown_buta(self):
        now = 3000.0
        # Tanpa ObjectID dan tanpa bbox: selalu diteruskan.
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(), now=now))
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(), now=now + 0.1))
        # Tanpa ObjectID tapi posisi bbox beda jauh: kendaraan berbeda.
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(bbox=[0, 0, 800, 800]), now=now + 0.2))
        self.assertFalse(self.relay._is_cooldown_duplicate(
            vehicle(bbox=[7000, 7000, 8000, 8000]), now=now + 0.3))
        # Tanpa ObjectID, posisi sama persis dalam cooldown: dobel.
        self.assertTrue(self.relay._is_cooldown_duplicate(
            vehicle(bbox=[0, 0, 800, 800]), now=now + 0.4))


class PayloadTest(unittest.TestCase):
    def test_object_count_dari_payload(self):
        payload = relay.build_payload(
            vehicle(1, ObjectCount=3), dict(CFG))
        self.assertEqual(payload["obj_num"], 3)
        self.assertEqual(payload["object_count"], 3)

        payload = relay.build_payload(event({
            "Direction": "LeftToRight",
            "Objects": [{"ObjectID": 1}, {"ObjectID": 2}]}), dict(CFG))
        self.assertEqual(payload["obj_num"], 2)
        self.assertEqual(payload["track_id"], "1")

        payload = relay.build_payload(vehicle(1), dict(CFG))
        self.assertEqual(payload["obj_num"], 1)  # default bila tidak ada

    def test_bbox_8192_dikonversi_ternormalisasi(self):
        payload = relay.build_payload(
            vehicle(1, [819, 1638, 4096, 6553]), dict(CFG))
        self.assertEqual(payload["bbox"][0], round(819 / 8192, 6))
        self.assertEqual(payload["bbox"][2], 0.5)
        self.assertTrue(all(0.0 <= v <= 1.0 for v in payload["bbox"]))
        self.assertEqual(payload["bbox_raw"], [819, 1638, 4096, 6553])

    def test_bbox_sudah_ternormalisasi_dan_format_rusak(self):
        self.assertEqual(relay.normalize_bbox([0.1, 0.2, 0.3, 0.4]),
                         [0.1, 0.2, 0.3, 0.4])
        # Sudut terbalik dibetulkan, nilai di luar rentang dijepit.
        self.assertEqual(relay.normalize_bbox([0.4, 0.3, 0.1, 0.2]),
                         [0.1, 0.2, 0.4, 0.3])
        for rusak in ([1, 2, 3], "bukan-list", [0, 0, "x", 1],
                      [100, 100, 100, 500], None):
            self.assertIsNone(relay.normalize_bbox(rusak))
        payload = relay.build_payload(vehicle(1, [1, 2, 3]), dict(CFG))
        self.assertNotIn("bbox", payload)

    def test_parse_event_line_tetap(self):
        line = ('Code=CrossLineDetection;action=Start;index=0;data='
                + json.dumps({"Direction": "LeftToRight",
                              "Object": {"ObjectID": 42,
                                         "BoundingBox": [100, 200, 300, 400]}}))
        ev = relay.parse_event_line(line)
        self.assertEqual(ev["Code"], "CrossLineDetection")
        self.assertEqual(ev["data"]["Object"]["ObjectID"], 42)
        self.assertIsNone(relay.parse_event_line("Heartbeat"))


if __name__ == "__main__":
    unittest.main()
