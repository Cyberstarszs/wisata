/// Shared camera-AI rules for BOTH cameras (VIGI people, Dahua vehicles).
///
/// One detection model recognises people and vehicles for alarm photos
/// from either camera; crop, appearance fingerprint and scoring follow
/// the same path, results are separated by camera/category. When no
/// model is configured the status is honestly `model_unavailable` and
/// the legacy centre-crop histogram remains the fallback — detection is
/// never claimed to have run.
library;

import 'dart:math';

typedef CameraAiJson = Map<String, dynamic>;

// ---------------------------------------------------------------- quality

/// Photo-quality gate. Bad photos must not decide "new visitor".
/// Returns status ok|low|reject and a 0..1 weight for scoring.
({String gate, double weight, String reason}) cameraQualityGate(
  CameraAiJson? quality,
) {
  final status = quality?['status']?.toString() ?? 'unknown';
  final brightness = (quality?['brightness'] as num?)?.toDouble();
  final widthRatio = (quality?['personWidthRatio'] as num?)?.toDouble();
  if (status == 'unreadable' || status == 'blank' || status == 'too_small') {
    return (gate: 'reject', weight: 0, reason: status);
  }
  if (brightness != null && (brightness < 25 || brightness > 238)) {
    return (gate: 'reject', weight: 0, reason: 'brightness_extreme');
  }
  if (widthRatio != null && widthRatio < 0.05) {
    return (gate: 'reject', weight: 0, reason: 'person_too_small');
  }
  if (status == 'too_dark' ||
      status == 'too_bright' ||
      status == 'person_too_small') {
    return (gate: 'low', weight: 0.45, reason: status);
  }
  if (brightness != null && (brightness < 45 || brightness > 215)) {
    return (gate: 'low', weight: 0.6, reason: 'brightness_low');
  }
  return (gate: 'ok', weight: 1, reason: 'ok');
}

// ------------------------------------------------------------------- HSV

/// RGB (0..255) -> HSV (h 0..360, s/v 0..1). HSV histograms tolerate
/// lighting changes better than raw RGB.
({double h, double s, double v}) rgbToHsv(num r, num g, num b) {
  final rn = r / 255, gn = g / 255, bn = b / 255;
  final maxC = [rn, gn, bn].reduce(max);
  final minC = [rn, gn, bn].reduce(min);
  final delta = maxC - minC;
  var h = 0.0;
  if (delta > 0) {
    if (maxC == rn) {
      h = 60 * (((gn - bn) / delta) % 6);
    } else if (maxC == gn) {
      h = 60 * ((bn - rn) / delta + 2);
    } else {
      h = 60 * ((rn - gn) / delta + 4);
    }
  }
  if (h < 0) h += 360;
  final s = maxC == 0 ? 0.0 : delta / maxC;
  return (h: h, s: s, v: maxC);
}

/// Bin index inside one body band: 6 hue x 3 saturation x 3 value = 54.
/// Low-saturation pixels (grey/black/white clothing) ignore hue noise.
int hsvBin(num r, num g, num b) {
  final hsv = rgbToHsv(r, g, b);
  final hBin = hsv.s < 0.12 ? 0 : min(5, (hsv.h / 60).floor());
  final sBin = min(2, (hsv.s * 3).floor());
  final vBin = min(2, (hsv.v * 3).floor());
  return hBin * 9 + sBin * 3 + vBin;
}

const hsvFingerprintLength = 3 * 54;

double cosineSimilarity(Object? a, Object? b) {
  if (a is! List || b is! List || a.length != b.length || a.isEmpty) return 0;
  var dot = 0.0, na = 0.0, nb = 0.0;
  for (var i = 0; i < a.length; i++) {
    final x = (a[i] as num).toDouble();
    final y = (b[i] as num).toDouble();
    dot += x * y;
    na += x * x;
    nb += y * y;
  }
  if (na == 0 || nb == 0) return 0;
  return (dot / (sqrt(na) * sqrt(nb))).clamp(0, 1).toDouble();
}

/// Combined ReID score: appearance dominates, recency/camera/quality
/// adjust. Same person seconds ago beats similar clothing hours ago.
double combinedReidScore({
  required double appearance,
  required Duration timeGap,
  required bool sameCamera,
  required double qualityWeight,
}) {
  final hours = timeGap.inSeconds / 3600;
  final recency = exp(-hours / 3); // 1 now, ~0.37 at 3h, ~0.02 at 12h
  var score = appearance * 0.82 + recency * 0.10 + (sameCamera ? 0.04 : 0);
  score *= 0.75 + 0.25 * qualityWeight.clamp(0, 1);
  return score.clamp(0, 1).toDouble();
}

// ------------------------------------------------------- labelled dataset

/// One labelled pair from field tests: same person or different people,
/// with the similarity the system measured.
class LabelledPair {
  const LabelledPair(this.similarity, this.samePerson);
  final double similarity;
  final bool samePerson;
}

/// Threshold calibration from labelled pairs (ROC sweep). Returns the
/// best same-threshold by Youden's J, an uncertain band below it, and
/// error rates. With too little data it refuses to invent thresholds.
CameraAiJson calibrateThresholds(List<LabelledPair> pairs) {
  final same = pairs.where((p) => p.samePerson).length;
  final different = pairs.length - same;
  if (same < 5 || different < 5) {
    return {
      'ready': false,
      'pairs': pairs.length,
      'samePairs': same,
      'differentPairs': different,
      'reason': 'Butuh minimal 5 pasangan orang sama dan 5 orang berbeda.',
    };
  }
  var bestT = 0.92, bestJ = -2.0;
  Map<String, double>? best;
  for (var t = 0.50; t <= 0.995; t += 0.005) {
    final tp = pairs.where((p) => p.samePerson && p.similarity >= t).length;
    final fp = pairs.where((p) => !p.samePerson && p.similarity >= t).length;
    final tpr = tp / same;
    final fpr = fp / different;
    final j = tpr - fpr;
    if (j > bestJ) {
      bestJ = j;
      bestT = t;
      best = {'tpr': tpr, 'fpr': fpr};
    }
  }
  double r(double v) => double.parse(v.toStringAsFixed(4));
  return {
    'ready': true,
    'pairs': pairs.length,
    'samePairs': same,
    'differentPairs': different,
    'sameThreshold': r(bestT),
    'uncertainThreshold': r(max(0.5, bestT - 0.10)),
    'truePositiveRate': r(best!['tpr']!),
    'falsePositiveRate': r(best['fpr']!),
    'accuracy': r(
      pairs
              .where(
                (p) => (p.similarity >= bestT) == p.samePerson,
              )
              .length /
          pairs.length,
    ),
  };
}

/// Counting accuracy vs manual count, for lecturer field tests.
CameraAiJson countingAccuracy({
  required int manual,
  required int counted,
  int duplicates = 0,
  int missed = 0,
}) {
  final accuracy = manual <= 0
      ? null
      : (1 - (counted - manual).abs() / manual).clamp(0, 1).toDouble();
  return {
    'manual': manual,
    'counted': counted,
    'duplicates': duplicates,
    'missed': missed,
    'accuracy': accuracy == null
        ? null
        : double.parse(accuracy.toStringAsFixed(4)),
  };
}

// ------------------------------------------- shared detection model path

const sharedModelClasses = {
  'person': 'people',
  'people': 'people',
  'car': 'vehicles',
  'motorcycle': 'vehicles',
  'bus': 'vehicles',
  'truck': 'vehicles',
  'vehicle': 'vehicles',
};

/// Parses one shared-model result for either camera. [sourceCamera]
/// separates results (VIGI/Dahua); [kind] is people|vehicles.
/// Without a configured model the worker reports model_unavailable and
/// count stays null (unknown), never a fabricated detection.
CameraAiJson parseSharedDetection(
  CameraAiJson? result, {
  required String sourceCamera,
  required String kind,
}) {
  final status = result?['status']?.toString() ?? 'model_unavailable';
  final raw = (result?['detections'] as List?) ?? const [];
  final detections = <CameraAiJson>[];
  for (final item in raw) {
    if (item is! Map) continue;
    final label = item['label']?.toString().toLowerCase() ?? '';
    final metric = sharedModelClasses[label];
    if (metric == null) continue;
    final bbox = item['bbox'];
    detections.add({
      'label': label,
      'metric': metric,
      'score': (item['score'] as num?)?.toDouble() ?? 0,
      if (bbox is Map) 'bbox': Map<String, dynamic>.from(bbox),
    });
  }
  final mine = detections.where((d) => d['metric'] == kind).toList();
  return {
    'status': status,
    'sourceCamera': sourceCamera,
    'kind': kind,
    'sharedModel': true,
    'detections': detections,
    'count': status == 'ok' ? mine.length : null,
    'cropBox': status == 'ok' ? chooseCropBox(mine) : null,
  };
}

/// Crop box from real detections: largest confident box of the kind,
/// not the photo centre. Null when no detection.
CameraAiJson? chooseCropBox(List<CameraAiJson> detections) {
  CameraAiJson? best;
  var bestArea = -1.0;
  for (final d in detections) {
    final bbox = d['bbox'];
    if (bbox is! Map) continue;
    final w = (bbox['w'] ?? bbox['width']) as num?;
    final h = (bbox['h'] ?? bbox['height']) as num?;
    if (w == null || h == null) continue;
    final area = w.toDouble() * h.toDouble();
    if (area > bestArea) {
      bestArea = area;
      best = Map<String, dynamic>.from(bbox);
    }
  }
  return best;
}

// ------------------------------------------------- position-based direction

/// Direction *estimate* from ordered bbox centres crossing a virtual
/// line. Alarm photos are sparse, so this is an estimate with
/// confidence, never a confirmed direction. Axis 'y': centres moving
/// from below lineY to above = 'in' (A below, B above, as configured
/// on the VIGI); reverse = 'out'; no crossing = unknown.
({String? direction, double confidence, String basis})
estimateDirectionFromPositions(
  List<({double x, double y})> centres, {
  double line = 0.5,
  String axis = 'y',
}) {
  if (centres.length < 2) {
    return (direction: null, confidence: 0, basis: 'posisi kurang dari 2');
  }
  double pos(({double x, double y}) c) => axis == 'x' ? c.x : c.y;
  final first = pos(centres.first);
  final last = pos(centres.last);
  final crossedDown = first > line && last <= line;
  final crossedUp = first <= line && last > line;
  if (!crossedDown && !crossedUp) {
    return (
      direction: null,
      confidence: 0,
      basis: 'belum melewati garis virtual',
    );
  }
  final travel = (last - first).abs();
  final confidence = (0.4 + travel).clamp(0, 0.85).toDouble();
  return (
    direction: crossedDown ? 'in' : 'out',
    confidence: double.parse(confidence.toStringAsFixed(2)),
    basis: 'perkiraan urutan posisi foto alarm, bukan arah kamera',
  );
}

/// Bbox centre (normalised) from a row, or null without a real box.
({double x, double y})? bboxCentre(CameraAiJson row) {
  final bbox = row['bbox'];
  if (bbox is! Map) return null;
  double? n(Object? v) =>
      v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '');
  final x = n(bbox['x'] ?? bbox['left']);
  final y = n(bbox['y'] ?? bbox['top']);
  final w = n(bbox['w'] ?? bbox['width']);
  final h = n(bbox['h'] ?? bbox['height']);
  if (x == null || y == null || w == null || h == null) return null;
  double norm(double v) => v > 1 ? v / 1000 : v;
  return (x: norm(x) + norm(w) / 2, y: norm(y) + norm(h) / 2);
}
