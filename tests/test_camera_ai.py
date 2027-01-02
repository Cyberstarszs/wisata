#!/usr/bin/env python3
"""Tes worker camera-ai: satu model bersama VIGI (orang) + Dahua (kendaraan)."""
import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__),
                                "..", "deploy", "camera-ai"))
import camera_ai_worker as worker  # noqa: E402

try:
    import numpy as np
    from PIL import Image
    HAS_IMAGE_STACK = True
except Exception:
    HAS_IMAGE_STACK = False


def make_photo(path, width=640, height=480):
    image = Image.new("RGB", (width, height), (90, 120, 60))
    image.save(path, format="JPEG")
    return path


class FakeInput:
    name = "images"


class FakeSession:
    """Sesi ONNX palsu: satu model mengeluarkan person + car sekaligus."""

    def __init__(self):
        self.calls = 0

    def get_inputs(self):
        return [FakeInput()]

    def run(self, _outputs, feeds):
        self.calls += 1
        # Output mentah YOLO [1, 4+80, N=4], koordinat piksel letterbox 640.
        # Gambar 640x480 -> scale 1, padY 80.
        boxes = [
            # cx, cy, w, h, kelas, skor
            (160, 240, 80, 160, 0, 0.90),    # person
            (165, 245, 80, 160, 0, 0.80),    # person dobel (kena NMS)
            (480, 320, 160, 100, 2, 0.85),   # car
            (320, 200, 60, 60, 7, 0.20),     # truck di bawah threshold
        ]
        arr = np.zeros((1, 84, len(boxes)), dtype=np.float32)
        for i, (cx, cy, w, h, class_id, score) in enumerate(boxes):
            arr[0, 0, i], arr[0, 1, i] = cx, cy
            arr[0, 2, i], arr[0, 3, i] = w, h
            arr[0, 4 + class_id, i] = score
        return [arr]


def fake_detector():
    config = worker.WorkerConfig({"CAMERA_AI_MODEL": "/tmp/model-bersama.onnx"})
    return worker.SharedDetector(config, session=FakeSession()), config


class FallbackTest(unittest.TestCase):
    def test_model_unavailable_untuk_vigi_dan_dahua(self):
        config = worker.WorkerConfig({})  # CAMERA_AI_MODEL tidak diisi
        detector = worker.SharedDetector(config)
        for job in (
                {"eventId": "vigi-1", "imagePath": "/tidak/ada.jpg",
                 "kind": "people", "sourceCamera": "vigi"},
                {"eventId": "dahua-1", "imagePath": "/tidak/ada.jpg",
                 "kind": "vehicle", "sourceCamera": "dahua"}):
            result = worker.analyze_job(job, detector, config)
            self.assertEqual(result["status"], "model_unavailable")
            self.assertEqual(result["detections"], [])
            self.assertEqual(result["count"], 0)
            self.assertEqual(result["sourceCamera"], job["sourceCamera"])
            self.assertTrue(result["modelInfo"]["shared"])
            self.assertFalse(result["modelInfo"]["available"])

    def test_file_model_tidak_ada_juga_unavailable(self):
        config = worker.WorkerConfig(
            {"CAMERA_AI_MODEL": "/tmp/model-yang-tidak-ada-xyz.onnx"})
        detector = worker.SharedDetector(config)
        result = worker.analyze_job(
            {"eventId": "e1", "imagePath": "/x.jpg", "kind": "people",
             "sourceCamera": "vigi"}, detector, config)
        self.assertEqual(result["status"], "model_unavailable")
        self.assertIn("tidak ditemukan", result["error"])

    def test_kind_tidak_valid(self):
        detector, config = fake_detector()
        result = worker.analyze_job(
            {"eventId": "e1", "imagePath": "/x.jpg", "kind": "kucing"},
            detector, config)
        self.assertEqual(result["status"], "invalid_job")


class GeometryTest(unittest.TestCase):
    def test_letterbox_dan_unletterbox(self):
        params = worker.letterbox_params(640, 480, 640)
        self.assertEqual(params["scale"], 1.0)
        self.assertEqual(params["padY"], 80)
        bbox = worker.unletterbox_box((120, 160, 200, 320), params, 640, 480)
        self.assertAlmostEqual(bbox["x"], 120 / 640)
        self.assertAlmostEqual(bbox["y"], 80 / 480)
        self.assertAlmostEqual(bbox["w"], 80 / 640)
        self.assertAlmostEqual(bbox["h"], 160 / 480)

    def test_nms_membuang_dobel_sekelas_saja(self):
        dets = [
            {"label": "person", "score": 0.9,
             "bbox": {"x": 0.10, "y": 0.10, "w": 0.20, "h": 0.40}},
            {"label": "person", "score": 0.8,
             "bbox": {"x": 0.11, "y": 0.11, "w": 0.20, "h": 0.40}},
            {"label": "car", "score": 0.85,
             "bbox": {"x": 0.10, "y": 0.10, "w": 0.20, "h": 0.40}},
            {"label": "person", "score": 0.7,
             "bbox": {"x": 0.70, "y": 0.10, "w": 0.20, "h": 0.40}},
        ]
        kept = worker.nms(dets, 0.45)
        self.assertEqual(len(kept), 3)
        self.assertEqual([d["score"] for d in kept], [0.9, 0.85, 0.7])


@unittest.skipUnless(HAS_IMAGE_STACK, "butuh numpy+Pillow")
class SharedModelPathTest(unittest.TestCase):
    def test_vigi_orang_dan_dahua_kendaraan_jalur_sama(self):
        """Satu detector/model yang sama menganalisis kedua kamera."""
        detector, config = fake_detector()
        with tempfile.TemporaryDirectory() as tmp:
            photo = make_photo(os.path.join(tmp, "foto.jpg"))
            vigi = worker.analyze_job(
                {"eventId": "vigi-1", "imagePath": photo,
                 "kind": "people", "sourceCamera": "vigi"},
                detector, config)
            dahua = worker.analyze_job(
                {"eventId": "dahua-1", "imagePath": photo,
                 "kind": "vehicle", "sourceCamera": "dahua"},
                detector, config)

        for result, kind in ((vigi, "people"), (dahua, "vehicle")):
            self.assertEqual(result["status"], "ok")
            # Model yang sama melihat orang DAN kendaraan di kedua event.
            self.assertEqual(result["countByKind"],
                             {"people": 1, "vehicle": 1})
            self.assertEqual(result["count"], 1)  # sesuai kind masing-masing
            self.assertEqual(result["kind"], kind)
            self.assertTrue(result["modelInfo"]["shared"])
            self.assertEqual(result["modelInfo"]["modelFile"],
                             "model-bersama.onnx")
            labels = {d["label"] for d in result["detections"]}
            self.assertEqual(labels, {"person", "car"})
            for det in result["detections"]:
                self.assertIn(det["category"], ("people", "vehicle"))
                for key in ("x", "y", "w", "h"):
                    self.assertGreaterEqual(det["bbox"][key], 0.0)
                    self.assertLessEqual(det["bbox"][key], 1.0)
                self.assertIn("center", det)
                self.assertIn("bottomCenter", det)
                self.assertIn("pixelBox", det["crop"])
                self.assertEqual(det["appearance"]["type"],
                                 "grid-luminance-v1")
                self.assertEqual(len(det["appearance"]["vector"]), 16)
        self.assertEqual(vigi["sourceCamera"], "vigi")
        self.assertEqual(dahua["sourceCamera"], "dahua")
        # Sesi yang sama dipakai dua kali, bukan dua model.
        self.assertEqual(detector._session.calls, 2)

    def test_decode_end_to_end_enam_kolom(self):
        params = worker.letterbox_params(640, 480, 640)
        output = np.array([[[120, 160, 200, 320, 0.9, 0],
                            [400, 270, 560, 370, 0.85, 3]]], dtype=np.float32)
        dets = worker.decode_yolo_output(
            output, worker.DEFAULT_CLASS_MAP, 0.35, params, 640, 480)
        self.assertEqual({d["label"] for d in dets}, {"person", "motorcycle"})

    def test_foto_terlalu_besar_ditolak(self):
        detector, _ = fake_detector()
        config = worker.WorkerConfig(
            {"CAMERA_AI_MODEL": "/tmp/model-bersama.onnx",
             "CAMERA_AI_MAX_IMAGE_BYTES": "10"})
        detector.config = config
        with tempfile.TemporaryDirectory() as tmp:
            photo = make_photo(os.path.join(tmp, "foto.jpg"))
            result = worker.analyze_job(
                {"eventId": "e1", "imagePath": photo, "kind": "people",
                 "sourceCamera": "vigi"}, detector, config)
        self.assertEqual(result["status"], "image_too_large")

    def test_antrean_terbatas_queue_full(self):
        detector, _ = fake_detector()
        config = worker.WorkerConfig(
            {"CAMERA_AI_MODEL": "/tmp/model-bersama.onnx",
             "CAMERA_AI_QUEUE_MAX": "1", "CAMERA_AI_WORKERS": "1"})
        results = []
        original = worker.analyze_job
        worker.analyze_job = lambda job, det, cfg=None: (
            time.sleep(0.3), {"eventId": job.get("eventId")})[1]
        try:
            queue = worker.BoundedJobQueue(detector, config, results.append)
            accepted = [queue.submit({"eventId": f"e{i}"}) for i in range(5)]
            queue.close()
        finally:
            worker.analyze_job = original
        self.assertIn(False, accepted)  # antrean penuh menolak, tidak menumpuk
        self.assertEqual(len(results), sum(accepted))

    def test_serve_stdin_json_per_baris(self):
        config = worker.WorkerConfig({})
        detector = worker.SharedDetector(config)
        jobs = "\n".join(json.dumps(job) for job in (
            {"eventId": "vigi-1", "imagePath": "/x.jpg",
             "kind": "people", "sourceCamera": "vigi"},
            {"eventId": "dahua-1", "imagePath": "/y.jpg",
             "kind": "vehicle", "sourceCamera": "dahua"})) + "\n"
        out = io.StringIO()
        worker.serve_stdin(detector, config, io.StringIO(jobs), out)
        lines = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual(len(lines), 2)
        self.assertTrue(all(r["status"] == "model_unavailable"
                            for r in lines))


if __name__ == "__main__":
    unittest.main()
