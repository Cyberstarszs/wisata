import 'package:flutter_test/flutter_test.dart';

// ignore: avoid_relative_lib_imports
import '../server/camera_ai_logic.dart';
// ignore: avoid_relative_lib_imports
import '../server/camera_logic.dart';

void main() {
  group('tahap 1 data berlabel + kalibrasi', () {
    test('kalibrasi menolak data kurang', () {
      final result = calibrateThresholds(const [
        LabelledPair(0.99, true),
        LabelledPair(0.5, false),
      ]);
      expect(result['ready'], isFalse);
    });

    test('kalibrasi menemukan ambang dari pasangan berlabel', () {
      final pairs = <LabelledPair>[
        for (var i = 0; i < 10; i++) LabelledPair(0.93 + i * 0.005, true),
        for (var i = 0; i < 10; i++) LabelledPair(0.55 + i * 0.02, false),
      ];
      final result = calibrateThresholds(pairs);
      expect(result['ready'], isTrue);
      expect(result['accuracy'], 1.0);
      expect(
        (result['sameThreshold'] as double),
        greaterThan(result['uncertainThreshold'] as double),
      );
    });

    test('akurasi hitungan vs manual', () {
      expect(countingAccuracy(manual: 10, counted: 10)['accuracy'], 1.0);
      expect(countingAccuracy(manual: 10, counted: 12)['accuracy'], 0.8);
    });
  });

  group('tahap 2+3 satu model bersama VIGI + Dahua, crop kotak', () {
    test('event orang VIGI dan kendaraan Dahua jalur yang sama', () {
      final vigi = parseSharedDetection(
        {
          'status': 'ok',
          'detections': [
            {
              'label': 'person',
              'score': 0.9,
              'bbox': {'x': 0.1, 'y': 0.2, 'w': 0.3, 'h': 0.6},
            },
            {
              'label': 'person',
              'score': 0.8,
              'bbox': {'x': 0.5, 'y': 0.2, 'w': 0.2, 'h': 0.6},
            },
          ],
        },
        sourceCamera: 'VIGI C320I',
        kind: 'people',
      );
      final dahua = parseSharedDetection(
        {
          'status': 'ok',
          'detections': [
            {
              'label': 'car',
              'score': 0.95,
              'bbox': {'x': 0.2, 'y': 0.3, 'w': 0.5, 'h': 0.4},
            },
          ],
        },
        sourceCamera: 'Dahua',
        kind: 'vehicles',
      );
      expect(vigi['sharedModel'], isTrue);
      expect(dahua['sharedModel'], isTrue);
      expect(vigi['count'], 2); // dua orang bersamaan terhitung
      expect(dahua['count'], 1);
      expect((vigi['cropBox'] as Map)['x'], 0.1); // kotak terbesar
      expect((dahua['cropBox'] as Map)['w'], 0.5);
    });

    test('tanpa model status jujur, count tidak dikarang', () {
      final result = parseSharedDetection(
        null,
        sourceCamera: 'VIGI C320I',
        kind: 'people',
      );
      expect(result['status'], 'model_unavailable');
      expect(result['count'], isNull);
      expect(result['cropBox'], isNull);
    });

    test('detectedObjectCount hanya dikenal bila model jalan', () {
      expect(
        cameraObjectCountKnown({
          'detectionStatus': 'ok',
          'detectedObjectCount': 2,
        }),
        2,
      );
      expect(
        cameraObjectCountKnown({
          'detectionStatus': 'model_unavailable',
          'detectedObjectCount': 2,
        }),
        isNull,
      );
    });
  });

  group('tahap 4 pembeda penampilan HSV + kualitas + skor gabungan', () {
    test('HSV membedakan warna, abu-abu stabil', () {
      expect(hsvBin(255, 0, 0), isNot(hsvBin(0, 0, 255)));
      expect(hsvBin(128, 128, 128), hsvBin(130, 130, 130));
      expect(hsvFingerprintLength, 162);
    });

    test('gerbang kualitas menolak foto buruk', () {
      expect(cameraQualityGate({'status': 'too_dark', 'brightness': 10}).gate,
          'reject');
      expect(cameraQualityGate({'status': 'ok', 'brightness': 120}).gate,
          'ok');
      expect(
        cameraQualityGate({'status': 'person_too_small'}).gate,
        'low',
      );
    });

    test('skor gabungan: baru lewat lebih mirip daripada lama', () {
      final recent = combinedReidScore(
        appearance: 0.9,
        timeGap: const Duration(seconds: 10),
        sameCamera: true,
        qualityWeight: 1,
      );
      final old = combinedReidScore(
        appearance: 0.9,
        timeGap: const Duration(hours: 11),
        sameCamera: false,
        qualityWeight: 1,
      );
      expect(recent, greaterThan(old));
    });

    test('uncertain tanpa kandidat tidak menambah pengunjung unik', () {
      final rows = <Map<String, dynamic>>[
        {
          'id': '1',
          'eventType': 'LINECROSS, PEOPLE',
          'category': 'Garis',
          'occurredAt': '2027-01-02T12:00:00Z',
          'visitorKey': 'v1',
          'reidStatus': 'new',
        },
        {
          'id': '2',
          'eventType': 'LINECROSS, PEOPLE',
          'category': 'Garis',
          'occurredAt': '2027-01-02T12:05:00Z',
          'visitorKey': 'v2',
          'reidStatus': 'uncertain',
        },
      ];
      expect(uniquePeopleEstimate(rows), 1);
    });
  });

  group('tahap 5 arah perkiraan dari posisi', () {
    test('posisi bawah ke atas garis = perkiraan masuk', () {
      final result = estimateDirectionFromPositions([
        (x: 0.5, y: 0.8),
        (x: 0.5, y: 0.3),
      ]);
      expect(result.direction, 'in');
      expect(result.confidence, lessThan(1)); // bukan arah pasti
    });

    test('diam sebelum garis = tidak terhitung arah', () {
      final result = estimateDirectionFromPositions([
        (x: 0.5, y: 0.8),
        (x: 0.5, y: 0.75),
      ]);
      expect(result.direction, isNull);
    });
  });
}
