/// Pure CCTV counting rules shared by the summary, field-test mode and tests.
///
/// Cameras such as the VIGI C320I may send line-crossing events without a
/// direction, object count or track id. Those events are honest *crossings*,
/// never confirmed entries. Only an explicit direction from the camera (or a
/// relay that mapped the camera direction) counts as in/out.
typedef CameraJson = Map<String, dynamic>;

const cameraAlertRetentionLimit = 20000;
const cameraAlertsReturnedLimit = 500;
const cameraActivityMergeWindow = Duration(seconds: 15);
const cameraTrackMergeWindow = Duration(seconds: 60);
const cameraReidWindow = Duration(hours: 12);

/// Consecutive detections of the same visitor within this gap are one
/// visit/activity row in the app; a later return is a new visit row.
const cameraVisitMergeWindow = Duration(minutes: 30);

/// A detection still waiting for the appearance discriminator folds into
/// the most recent people activity of the same camera inside this gap
/// instead of flooding the list as a new person.
const cameraPendingMergeWindow = Duration(seconds: 30);

String cameraIdentity(CameraJson row) {
  for (final key in ['deviceName', 'deviceIp', 'deviceMac']) {
    final value = row[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return row['source']?.toString().trim() ?? '';
}

bool isCameraLineCrossing(CameraJson row) =>
    (row['eventType']?.toString().toLowerCase() ?? '').contains('line') ||
    (row['eventType']?.toString().toLowerCase() ?? '').contains('tripwire') ||
    row['category'] == 'Garis';

/// Returns 'in', 'out', or null when the camera did not send a usable
/// direction. Unknown/any/both are deliberately null, not a guessed entry.
String? cameraDirectionOf(CameraJson row) {
  final raw = row['direction']?.toString().trim().toLowerCase() ?? '';
  const inbound = {
    'in',
    'masuk',
    'entry',
    'enter',
    'entering',
    'forward',
    'a->b',
    'a_to_b',
    'atob',
  };
  const outbound = {
    'out',
    'keluar',
    'exit',
    'leave',
    'leaving',
    'reverse',
    'b->a',
    'b_to_a',
    'btoa',
  };
  if (inbound.contains(raw)) return 'in';
  if (outbound.contains(raw)) return 'out';
  return null;
}

int? cameraObjectCountKnown(CameraJson row) {
  // Shared-model detection count (VIGI + Dahua) is a known count only
  // when the model actually ran; model_unavailable stays an estimate.
  if (row['detectionStatus'] == 'ok' && row['detectedObjectCount'] is num) {
    return (row['detectedObjectCount'] as num).toInt();
  }
  final value = row['objectCount'] ?? row['obj_num'] ?? row['objNum'];
  final parsed = value is int
      ? value
      : value is num
      ? value.toInt()
      : int.tryParse(value?.toString() ?? '');
  if (parsed == null || parsed < 0 || parsed > 10000000) return null;
  return parsed;
}

/// Count used for totals. Without obj_num one event is a *minimum* of one
/// object; callers must label that as an estimate, not a certain single.
int cameraObjectCount(CameraJson row) => cameraObjectCountKnown(row) ?? 1;

bool cameraObjectCountIsEstimate(CameraJson row) =>
    cameraObjectCountKnown(row) == null;

String _bboxKey(CameraJson row) {
  final bbox = row['bbox'];
  if (bbox is Map) {
    return [
      'x',
      'y',
      'w',
      'h',
      'left',
      'top',
      'width',
      'height',
    ].map((key) => bbox[key]?.toString() ?? '').join(',');
  }
  if (bbox is List) return bbox.map((value) => '$value').join(',');
  return '';
}

String _identityKey(CameraJson row) =>
    (row['deviceMac'] ?? row['deviceIp'] ?? cameraIdentity(row))
        .toString()
        .trim()
        .toLowerCase();

/// Legacy key used before image hashes were stored. Kept only so an exact
/// resend of a pre-upgrade event is still recognised as a duplicate.
String cameraLegacyEventKey(CameraJson row) => [
  _identityKey(row),
  row['occurredAt']?.toString() ?? '',
  row['eventType']?.toString().trim().toUpperCase() ?? '',
  row['category']?.toString().trim().toUpperCase() ?? '',
  row['direction']?.toString().trim().toUpperCase() ?? '',
  row['trackId']?.toString() ?? '',
  row['objectCount']?.toString() ?? '',
].join('|');

/// Specific dedup key: two different people in the same second differ by
/// photo hash / bbox / camera event id, so they are no longer collapsed.
String cameraEventKey(CameraJson row) => [
  cameraLegacyEventKey(row),
  row['imageHash']?.toString() ?? '',
  _bboxKey(row),
  row['cameraChannel']?.toString() ?? '',
  row['cameraEventId']?.toString() ?? '',
].join('|');

bool _compatible(String? a, String? b) =>
    a == null || a.isEmpty || b == null || b.isEmpty || a == b;

/// True when [candidate] is an exact resend of [existing]. Different photo
/// hashes or bounding boxes in the same second are different people.
bool isDuplicateCameraEvent(CameraJson existing, CameraJson candidate) {
  if (existing['id'] != null && existing['id'] == candidate['id']) {
    return true;
  }
  if (cameraEventKey(existing) == cameraEventKey(candidate)) return true;
  if (cameraLegacyEventKey(existing) != cameraLegacyEventKey(candidate)) {
    return false;
  }
  // Legacy rows have no hash/bbox; only treat as duplicate when the richer
  // fields do not prove they are different objects.
  return _compatible(
        existing['imageHash']?.toString(),
        candidate['imageHash']?.toString(),
      ) &&
      _compatible(_bboxKey(existing), _bboxKey(candidate)) &&
      _compatible(
        existing['cameraEventId']?.toString(),
        candidate['cameraEventId']?.toString(),
      );
}

List<CameraJson> uniqueCameraAlerts(Iterable<CameraJson> rows) {
  final kept = <CameraJson>[];
  for (final row in rows) {
    final index = kept.indexWhere(
      (existing) => isDuplicateCameraEvent(existing, row),
    );
    if (index < 0) {
      kept.add(row);
    } else if ((kept[index]['deviceName'] == null &&
            row['deviceName'] != null) ||
        (kept[index]['imagePath'] == null && row['imagePath'] != null)) {
      kept[index] = row;
    }
  }
  return kept;
}

/// Stable non-cryptographic hash of the encoded snapshot, for dedup only.
String cameraImageHash(String? encoded) {
  if (encoded == null || encoded.isEmpty) return '';
  var hash = 0xcbf29ce484222325;
  for (final unit in encoded.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return '${encoded.length}-${hash.toUnsigned(64).toRadixString(16)}';
}

DateTime? cameraOccurredAt(CameraJson row) =>
    DateTime.tryParse(row['occurredAt']?.toString() ?? '')?.toUtc();

/// One detected activity: an area event and the line event of the same
/// crossing merged, without discarding the raw rows.
class CameraActivity {
  CameraActivity(this.metric, this.representative, this.rows);
  final String metric;
  final CameraJson representative;
  final List<CameraJson> rows;
  int get count => rows
      .map(cameraObjectCount)
      .fold(0, (best, value) => value > best ? value : best);
  DateTime? get occurredAt => cameraOccurredAt(representative);
}

/// Groups complementary area+line events (and same-track repeats) of one
/// crossing into a single detected activity. [metricOf] returns
/// 'people'/'vehicles'/null for a row.
List<CameraActivity> groupCameraActivities(
  List<CameraJson> rows,
  String? Function(CameraJson row) metricOf,
) {
  final sorted = rows.where((row) => metricOf(row) != null).toList()
    ..sort((a, b) {
      final at = cameraOccurredAt(a);
      final bt = cameraOccurredAt(b);
      if (at == null || bt == null) return 0;
      return at.compareTo(bt);
    });
  final activities = <CameraActivity>[];
  for (final row in sorted) {
    final metric = metricOf(row)!;
    final at = cameraOccurredAt(row);
    CameraActivity? match;
    for (final activity in activities.reversed) {
      if (activity.metric != metric) continue;
      final lastAt = activity.rows
          .map(cameraOccurredAt)
          .whereType<DateTime>()
          .fold<DateTime?>(
            null,
            (best, value) => best == null || value.isAfter(best) ? value : best,
          );
      if (at == null || lastAt == null) continue;
      final gap = at.difference(lastAt).abs();
      if (gap > cameraTrackMergeWindow) continue;
      final sameCamera =
          _identityKey(activity.representative) == _identityKey(row) ||
          cameraIdentity(activity.representative).toLowerCase() ==
              cameraIdentity(row).toLowerCase();
      if (!sameCamera) continue;
      final trackA = activity.representative['trackId']?.toString();
      final trackB = row['trackId']?.toString();
      final sameTrack = trackA != null && trackA.isNotEmpty && trackA == trackB;
      final complementary =
          isCameraLineCrossing(activity.representative) !=
              isCameraLineCrossing(row) &&
          gap <= cameraActivityMergeWindow;
      // A line event already in the activity plus another line event without
      // a shared track is a new crossing, not a merge.
      if (sameTrack || complementary) {
        match = activity;
        break;
      }
    }
    if (match == null) {
      activities.add(CameraActivity(metric, row, [row]));
    } else {
      match.rows.add(row);
      if (isCameraLineCrossing(row) &&
          !isCameraLineCrossing(match.representative)) {
        activities[activities.indexOf(match)] = CameraActivity(
          metric,
          row,
          match.rows,
        );
      }
    }
  }
  return activities;
}

/// Unique-visitor estimate from people line-crossing rows. Likely-same,
/// uncertain-with-candidate, admin-corrected and no-photo rows merged into a
/// nearby crossing do not create a new visitor. Extra objects from obj_num
/// still add up. This remains an estimate.
int uniquePeopleEstimate(List<CameraJson> lineRows) {
  final sorted = [...lineRows]
    ..sort((a, b) {
      final at = cameraOccurredAt(a);
      final bt = cameraOccurredAt(b);
      if (at == null || bt == null) return 0;
      return at.compareTo(bt);
    });
  final visitorKeys = <String>{};
  var extraObjects = 0;
  CameraJson? previous;
  for (final row in sorted) {
    extraObjects += cameraObjectCount(row) > 1 ? cameraObjectCount(row) - 1 : 0;
    final status = row['reidStatus']?.toString();
    final matched = row['matchedVisitorKey']?.toString();
    final own = row['visitorKey']?.toString() ?? row['id']?.toString() ?? '';
    if ((status == 'likely_same' ||
            status == 'uncertain' ||
            status == 'merged_no_image' ||
            row['reidCorrected'] == 'same') &&
        matched != null &&
        matched.isNotEmpty) {
      visitorKeys.add(matched);
    } else if (status == 'no_image' ||
        status == 'queued' ||
        status == 'uncertain') {
      // Uncertain without a matched candidate (e.g. low-quality photo
      // gate) also must not invent a new unique visitor.
      // Not yet through the appearance discriminator (or no photo to
      // compare): never invent a new unique visitor. Fold into a nearby
      // crossing when there is one, otherwise stay uncounted for now.
      if (previous != null && _nearbySameCamera(previous, row)) {
        final previousKey =
            previous['matchedVisitorKey']?.toString() ??
            previous['visitorKey']?.toString() ??
            previous['id']?.toString() ??
            '';
        if (previousKey.isNotEmpty) visitorKeys.add(previousKey);
      }
    } else if (own.isNotEmpty) {
      visitorKeys.add(own);
    }
    previous = row;
  }
  return visitorKeys.length + extraObjects;
}

bool _nearbySameCamera(CameraJson a, CameraJson b) {
  final at = cameraOccurredAt(a);
  final bt = cameraOccurredAt(b);
  if (at == null || bt == null) return false;
  if (bt.difference(at).abs() > cameraActivityMergeWindow) return false;
  return _identityKey(a) == _identityKey(b) ||
      cameraIdentity(a).toLowerCase() == cameraIdentity(b).toLowerCase();
}

/// ReID candidates: only earlier people line-crossings inside the window.
/// Area detections and future events are never compared.
bool isReidCandidate(CameraJson candidate, CameraJson current) {
  if (candidate['id'] == current['id']) return false;
  if (!isCameraLineCrossing(candidate)) return false;
  final type = candidate['eventType']?.toString().toUpperCase() ?? '';
  if (type.contains('VEHICLE') || type.contains('CAR')) return false;
  if (candidate['appearanceFingerprint'] is! List) return false;
  final candidateAt = cameraOccurredAt(candidate);
  final currentAt = cameraOccurredAt(current);
  if (candidateAt == null || currentAt == null) return false;
  if (candidateAt.isAfter(currentAt)) return false;
  return currentAt.difference(candidateAt) <= cameraReidWindow;
}

/// Counting rule shared by summary and field test: explicit entries plus
/// unknown-direction crossings; explicit exits excluded.
({int counted, int confirmedIn, int unknownDirection, int out})
countLineCrossings(List<CameraJson> lineRows) {
  var confirmedIn = 0;
  var unknown = 0;
  var out = 0;
  // Same-track line repeats are one crossing.
  final seenTracks = <String>{};
  for (final row in lineRows) {
    final track = row['trackId']?.toString();
    if (track != null && track.isNotEmpty) {
      final key =
          '${_identityKey(row)}|$track|${cameraDirectionOf(row) ?? 'unknown'}';
      // Only collapse repeats close in time; track ids can be reused later.
      final at = cameraOccurredAt(row);
      final bucket = at == null
          ? ''
          : '${at.millisecondsSinceEpoch ~/ cameraTrackMergeWindow.inMilliseconds}';
      if (!seenTracks.add('$key|$bucket')) continue;
    }
    switch (cameraDirectionOf(row)) {
      case 'in':
        confirmedIn += cameraObjectCount(row);
      case 'out':
        out += cameraObjectCount(row);
      default:
        unknown += cameraObjectCount(row);
    }
  }
  return (
    counted: confirmedIn + unknown,
    confirmedIn: confirmedIn,
    unknownDirection: unknown,
    out: out,
  );
}

/// Visitor key that counts for the unique estimate and activity grouping.
/// Uncertain matches count as the matched visitor (still flagged
/// uncertain), never as an extra unique person.
String? effectiveVisitorKey(CameraJson row) {
  final status = row['reidStatus']?.toString();
  final matched = row['matchedVisitorKey']?.toString();
  if ((status == 'likely_same' ||
          status == 'uncertain' ||
          status == 'merged_no_image' ||
          row['reidCorrected'] == 'same') &&
      matched != null &&
      matched.isNotEmpty) {
    return matched;
  }
  final own = row['visitorKey']?.toString();
  return own != null && own.isNotEmpty ? own : null;
}

bool _isPendingReid(CameraJson row) {
  final status = row['reidStatus']?.toString();
  return status == 'queued' || status == 'no_image';
}

/// One person (or vehicle track) visit: every detection the discriminator
/// attributed to the same visitor inside [cameraVisitMergeWindow] gaps,
/// shown as a single activity row. Raw rows stay available for audit.
class VisitorActivity {
  VisitorActivity(this.metric, this.visitorKey, this.rows);
  final String metric;
  final String? visitorKey;
  final List<CameraJson> rows;

  DateTime? get firstAt => rows
      .map(cameraOccurredAt)
      .whereType<DateTime>()
      .fold<DateTime?>(
        null,
        (best, v) => best == null || v.isBefore(best) ? v : best,
      );
  DateTime? get lastAt => rows
      .map(cameraOccurredAt)
      .whereType<DateTime>()
      .fold<DateTime?>(
        null,
        (best, v) => best == null || v.isAfter(best) ? v : best,
      );
  int get detectionCount => rows.length;
  int get lineCrossingCount => rows.where(isCameraLineCrossing).length;
  int get pendingCount => rows.where(_isPendingReid).length;
  bool get hasUncertain => rows.any((row) => row['reidStatus'] == 'uncertain');
  bool get isRepeat => rows.any(
    (row) =>
        row['reidStatus'] == 'likely_same' || row['reidCorrected'] == 'same',
  );

  /// Latest row with a photo proof, else the latest row.
  CameraJson get representative {
    final sorted = [...rows]
      ..sort((a, b) {
        final at = cameraOccurredAt(a);
        final bt = cameraOccurredAt(b);
        if (at == null || bt == null) return 0;
        return at.compareTo(bt);
      });
    for (final row in sorted.reversed) {
      if (row['imagePath'] is String || row['hasImage'] == true) return row;
    }
    return sorted.last;
  }

  /// 'same' | 'new' | 'uncertain' | 'pending'
  String get personStatus {
    if (hasUncertain && !isRepeat) return 'uncertain';
    if (isRepeat) return 'same';
    if (rows.every(_isPendingReid)) return 'pending';
    return 'new';
  }
}

/// Groups detections per visitor so the app shows one row per person
/// instead of every area/line event of the same person. Different
/// visitors stay separate; pending detections fold into the most recent
/// same-camera people activity inside [cameraPendingMergeWindow].
List<VisitorActivity> groupVisitorActivities(
  List<CameraJson> rows,
  String? Function(CameraJson row) metricOf,
) {
  final sorted = rows.where((row) => metricOf(row) != null).toList()
    ..sort((a, b) {
      final at = cameraOccurredAt(a);
      final bt = cameraOccurredAt(b);
      if (at == null || bt == null) return 0;
      return at.compareTo(bt);
    });
  final groups = <VisitorActivity>[];
  for (final row in sorted) {
    final metric = metricOf(row)!;
    final at = cameraOccurredAt(row);
    VisitorActivity? match;
    if (metric == 'people' && _isPendingReid(row)) {
      // Not yet through the discriminator: attach to the freshest people
      // activity of the same camera, marked pending, not a new person.
      for (final group in groups.reversed) {
        if (group.metric != 'people') continue;
        final lastAt = group.lastAt;
        if (at == null || lastAt == null) continue;
        if (at.difference(lastAt).abs() > cameraPendingMergeWindow) continue;
        if (_identityKey(group.representative) != _identityKey(row) &&
            cameraIdentity(group.representative).toLowerCase() !=
                cameraIdentity(row).toLowerCase()) {
          continue;
        }
        match = group;
        break;
      }
      match ??= VisitorActivity(metric, null, []);
    } else {
      final key = metric == 'people'
          ? effectiveVisitorKey(row)
          : (row['trackId']?.toString().isNotEmpty ?? false)
          ? 'track-${_identityKey(row)}-${row['trackId']}'
          : null;
      if (key != null) {
        for (final group in groups.reversed) {
          if (group.metric != metric || group.visitorKey != key) continue;
          final lastAt = group.lastAt;
          if (at != null &&
              lastAt != null &&
              at.difference(lastAt).abs() > cameraVisitMergeWindow) {
            continue;
          }
          match = group;
          break;
        }
      }
      match ??= VisitorActivity(metric, key, []);
    }
    if (!groups.contains(match)) groups.add(match);
    match.rows.add(row);
  }
  groups.sort((a, b) {
    final at = a.lastAt;
    final bt = b.lastAt;
    if (at == null || bt == null) return 0;
    return bt.compareTo(at);
  });
  return groups;
}
