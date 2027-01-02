#!/usr/bin/env python3
"""Tes stream_counter: crossing dua arah, tracking, default mati, URL lokal."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__),
                                "..", "deploy", "camera-ai"))
import stream_counter as sc  # noqa: E402

# Garis vertikal di tengah, berarah dari bawah ke atas (P1 -> P2).
LINE = ((0.5, 0.9), (0.5, 0.1))


def det(x, y, category="people", label="person"):
    return {"label": label, "category": category, "score": 0.9,
            "bbox": {"x": x - 0.05, "y": y - 0.2, "w": 0.1, "h": 0.2},
            "center": {"x": x, "y": y - 0.1},
            "bottomCenter": {"x": x, "y": y}}


class CrossingTest(unittest.TestCase):
    def test_crossing_dua_arah(self):
        # Garis berarah ke atas: kiri (x<0.5) sisi negatif, kanan positif.
        self.assertEqual(
            sc.crossing_direction((0.4, 0.5), (0.6, 0.5), LINE), "A->B")
        self.assertEqual(
            sc.crossing_direction((0.6, 0.5), (0.4, 0.5), LINE), "B->A")

    def test_tidak_crossing_sisi_sama_dan_di_luar_segmen(self):
        self.assertIsNone(
            sc.crossing_direction((0.3, 0.5), (0.4, 0.5), LINE))
        # Memotong perpanjangan garis di bawah segmen (y=0.95 > 0.9).
        self.assertIsNone(
            sc.crossing_direction((0.4, 0.95), (0.6, 0.95), LINE))
        # Diam di garis.
        self.assertIsNone(
            sc.crossing_direction((0.5, 0.5), (0.6, 0.5), LINE))

    def test_arah_belum_dipetakan_unknown(self):
        self.assertEqual(sc.map_direction("A->B", None), "unknown")
        self.assertEqual(sc.map_direction("A->B", "A->B"), "in")
        self.assertEqual(sc.map_direction("B->A", "A->B"), "out")


class TrackerCounterTest(unittest.TestCase):
    def test_tracking_centroid_id_bertahan_dan_baru(self):
        tracker = sc.CentroidTracker(max_distance=0.15)
        first = tracker.update([det(0.40, 0.5)], frame_index=1)
        second = tracker.update([det(0.45, 0.5)], frame_index=2)
        third = tracker.update(
            [det(0.50, 0.5), det(0.10, 0.8)], frame_index=3)
        self.assertEqual(first[0][0], second[0][0])       # orang sama
        self.assertEqual(third[0][0], first[0][0])
        self.assertNotEqual(third[1][0], first[0][0])     # orang baru
        self.assertIsNone(third[1][2])                    # tanpa prev point

    def test_counter_event_masuk_keluar_dan_anti_dobel(self):
        counter = sc.StreamCounter(LINE, entry_direction="A->B",
                                   kind="people", source_camera="vigi")
        events = []
        events += counter.process_detections([det(0.44, 0.5)], 1)
        events += counter.process_detections([det(0.56, 0.5)], 2)  # masuk
        events += counter.process_detections([det(0.60, 0.5)], 3)
        events += counter.process_detections([det(0.54, 0.5)], 4)
        events += counter.process_detections([det(0.44, 0.5)], 5)  # keluar
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0]["direction"], "in")
        self.assertEqual(events[0]["crossing"], "A->B")
        self.assertEqual(events[1]["direction"], "out")
        self.assertEqual(events[0]["sourceCamera"], "vigi")
        self.assertEqual(events[0]["kind"], "people")
        self.assertEqual(counter.counts, {"A->B": 1, "B->A": 1})

    def test_counter_kind_filter_dan_direction_unknown(self):
        counter = sc.StreamCounter(LINE, entry_direction=None,
                                   kind="vehicle", source_camera="dahua")
        car = lambda x: det(x, 0.5, category="vehicle", label="car")
        counter.process_detections([det(0.44, 0.5), car(0.44)], 1)
        events = counter.process_detections([det(0.56, 0.5), car(0.56)], 2)
        self.assertEqual(len(events), 1)  # orang terfilter keluar
        self.assertEqual(events[0]["label"], "car")
        self.assertEqual(events[0]["direction"], "unknown")


class ConfigTest(unittest.TestCase):
    def test_default_mati(self):
        config = sc.StreamConfig({})
        self.assertFalse(config.enabled)
        emitted = []
        code = sc.run(config, emit=emitted.append)
        self.assertEqual(code, 0)
        self.assertEqual(emitted[0]["status"], "disabled")

    def test_url_hanya_lokal(self):
        self.assertTrue(sc.is_local_rtsp_url("rtsp://192.168.1.10:554/s"))
        self.assertTrue(sc.is_local_rtsp_url("rtsp://10.0.0.5/s"))
        self.assertTrue(sc.is_local_rtsp_url("rtsp://localhost/s"))
        self.assertTrue(sc.is_local_rtsp_url("rtsp://kamera.local/s"))
        self.assertFalse(sc.is_local_rtsp_url("rtsp://8.8.8.8/s"))
        self.assertFalse(sc.is_local_rtsp_url("rtsp://kamera.example.com/s"))
        self.assertFalse(sc.is_local_rtsp_url("http://192.168.1.10/s"))

    def test_aktif_tanpa_url_atau_url_publik_ditolak(self):
        emitted = []
        code = sc.run(sc.StreamConfig({"STREAM_COUNTER_ENABLED": "1"}),
                      emit=emitted.append)
        self.assertEqual(code, 78)
        self.assertEqual(emitted[0]["status"], "not_configured")

        emitted = []
        code = sc.run(sc.StreamConfig({
            "STREAM_COUNTER_ENABLED": "1",
            "STREAM_COUNTER_RTSP_URL": "rtsp://8.8.8.8/stream"}),
            emit=emitted.append)
        self.assertEqual(code, 78)
        self.assertEqual(emitted[0]["status"], "rejected_non_local_url")

    def test_parse_line(self):
        self.assertEqual(sc.parse_line("0.5,0.1,0.5,0.9"),
                         ((0.5, 0.1), (0.5, 0.9)))
        self.assertIsNone(sc.parse_line("0.5,0.1,1.5,0.9"))
        self.assertIsNone(sc.parse_line("bukan-angka"))
        self.assertIsNone(sc.parse_line("0.5,0.5,0.5,0.5"))


if __name__ == "__main__":
    unittest.main()
