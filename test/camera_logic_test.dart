import 'package:flutter_test/flutter_test.dart';

import '../server/camera_logic.dart';

Map<String, dynamic> row({
  String id = 'a',
  String type = 'LINECROSS, PEOPLE',
  String category = 'Garis',
  String at = '2027-01-02T10:00:00.000Z',
  String? direction,
  int? objectCount,
  String? trackId,
  String? imageHash,
  String? visitorKey,
  String? matchedVisitorKey,
  String? reidStatus,
}) => {
  'id': id,
  'source': 'VIGI C320I',
  'deviceName': 'VIGI C320I',
  'eventType': type,
  'category': category,
  'occurredAt': at,
  if (direction != null) 'direction': direction,
  if (objectCount != null) 'objectCount': objectCount,
  if (trackId != null) 'trackId': trackId,
  if (imageHash != null) 'imageHash': imageHash,
  if (visitorKey != null) 'visitorKey': visitorKey,
  if (matchedVisitorKey != null) 'matchedVisitorKey': matchedVisitorKey,
  if (reidStatus != null) 'reidStatus': reidStatus,
};

String? metric(Map<String, dynamic> r) =>
    (r['eventType'] as String).contains('VEHICLE') ||
        r['category'] == 'Kendaraan'
    ? 'vehicles'
    : 'people';

void main() {
  test('arah tidak ditebak: tanpa arah adalah lintasan, bukan masuk', () {
    expect(cameraDirectionOf(row()), isNull);
    expect(cameraDirectionOf(row(direction: 'Any')), isNull);
    expect(cameraDirectionOf(row(direction: 'in')), 'in');
    expect(cameraDirectionOf(row(direction: 'keluar')), 'out');
    final counts = countLineCrossings([
      row(id: '1'),
      row(id: '2', direction: 'in'),
      row(id: '3', direction: 'out'),
    ]);
    expect(counts.counted, 2);
    expect(counts.confirmedIn, 1);
    expect(counts.unknownDirection, 1);
    expect(counts.out, 1);
  });

  test('obj_num dipakai bila kamera mengirim, termasuk string', () {
    expect(cameraObjectCountKnown({'obj_num': '2'}), 2);
    expect(cameraObjectCount(row(objectCount: 3)), 3);
    expect(cameraObjectCountIsEstimate(row()), isTrue);
    expect(countLineCrossings([row(objectCount: 2)]).counted, 2);
  });

  test('area dan garis orang sama menjadi satu aktivitas terdeteksi', () {
    final activities = groupCameraActivities([
      row(
        id: 'area',
        type: 'MOTION, PEOPLE',
        category: 'Orang',
        at: '2027-01-02T10:00:00.000Z',
      ),
      row(id: 'line', at: '2027-01-02T10:00:05.000Z'),
      row(id: 'line2', at: '2027-01-02T10:01:00.000Z'),
    ], metric);
    expect(activities, hasLength(2));
    expect(activities.first.rows, hasLength(2));
    expect(activities.first.representative['id'], 'line');
  });

  test(
    'dedup: foto berbeda detik sama tetap dua orang, kiriman ulang satu',
    () {
      final a = row(id: 'a', imageHash: 'hash-a');
      final b = row(id: 'b', imageHash: 'hash-b');
      expect(isDuplicateCameraEvent(a, b), isFalse);
      expect(uniqueCameraAlerts([a, b]), hasLength(2));
      expect(isDuplicateCameraEvent(a, {...a}), isTrue);
      expect(
        uniqueCameraAlerts([
          a,
          {...a},
        ]),
        hasLength(1),
      );
      // Legacy row without hash still dedups an exact resend.
      final legacy = row(id: 'legacy');
      expect(isDuplicateCameraEvent(legacy, {...legacy, 'id': 'x'}), isTrue);
    },
  );

  test('unik: likely_same, uncertain, koreksi admin, tanpa foto digabung', () {
    final rows = [
      row(id: '1', visitorKey: 'v1', reidStatus: 'new'),
      row(
        id: '2',
        at: '2027-01-02T10:05:00.000Z',
        visitorKey: 'v1',
        matchedVisitorKey: 'v1',
        reidStatus: 'likely_same',
      ),
      row(
        id: '3',
        at: '2027-01-02T10:10:00.000Z',
        visitorKey: 'v3',
        matchedVisitorKey: 'v1',
        reidStatus: 'uncertain',
      ),
      row(
        id: '4',
        at: '2027-01-02T10:10:05.000Z',
        visitorKey: 'v4',
        reidStatus: 'no_image',
      ),
      row(
        id: '5',
        at: '2027-01-02T11:00:00.000Z',
        visitorKey: 'v5',
        reidStatus: 'new',
        objectCount: 2,
      ),
    ];
    // v1 (+uncertain +no-photo nearby) and v5 group of 2 => 3.
    expect(uniquePeopleEstimate(rows), 3);
  });

  test('ReID hanya lintasan orang sebelumnya, bukan area/masa depan', () {
    final current = row(id: 'cur', at: '2027-01-02T12:00:00.000Z');
    final earlier = row(id: 'old', at: '2027-01-02T11:00:00.000Z')
      ..['appearanceFingerprint'] = [1.0];
    final area = row(
      id: 'area',
      type: 'MOTION, PEOPLE',
      category: 'Orang',
      at: '2027-01-02T11:30:00.000Z',
    )..['appearanceFingerprint'] = [1.0];
    final future = row(id: 'future', at: '2027-01-02T13:00:00.000Z')
      ..['appearanceFingerprint'] = [1.0];
    final vehicle = row(
      id: 'veh',
      type: 'Line Crossing Vehicle',
      at: '2027-01-02T11:30:00.000Z',
    )..['appearanceFingerprint'] = [1.0];
    expect(isReidCandidate(earlier, current), isTrue);
    expect(isReidCandidate(area, current), isFalse);
    expect(isReidCandidate(future, current), isFalse);
    expect(isReidCandidate(vehicle, current), isFalse);
  });

  test('batas simpan dan daftar API dinaikkan dari 5000/100', () {
    expect(cameraAlertRetentionLimit, greaterThan(5000));
    expect(cameraAlertsReturnedLimit, greaterThan(100));
  });

  test('mondar-mandir: 15 event orang sama tampil 1 aktivitas, unik +1', () {
    final rows = <Map<String, dynamic>>[
      for (var i = 0; i < 15; i++)
        row(
          id: 'e$i',
          type: i.isEven ? 'LINECROSS, PEOPLE' : 'MOTION, PEOPLE',
          category: i.isEven ? 'Garis' : 'Orang',
          at: DateTime.utc(
            2027,
            1,
            2,
            12,
            59,
          ).add(Duration(seconds: i * 12)).toIso8601String(),
          visitorKey: 'v-sohibul',
          matchedVisitorKey: i == 0 ? null : 'v-sohibul',
          reidStatus: i == 0 ? 'new' : 'likely_same',
        ),
    ];
    final groups = groupVisitorActivities(rows, metric);
    expect(groups, hasLength(1));
    expect(groups.single.detectionCount, 15);
    expect(groups.single.lineCrossingCount, 8);
    expect(groups.single.personStatus, 'same');
    final lineRows = rows.where(isCameraLineCrossing).toList();
    expect(uniquePeopleEstimate(lineRows), 1);
  });

  test('uncertain memakai visitorKey cocok, tidak menambah unik', () {
    final rows = [
      row(id: '1', visitorKey: 'v1', reidStatus: 'new'),
      row(
        id: '2',
        at: '2027-01-02T10:20:00.000Z',
        visitorKey: 'v1',
        matchedVisitorKey: 'v1',
        reidStatus: 'uncertain',
      ),
    ];
    expect(effectiveVisitorKey(rows[1]), 'v1');
    expect(uniquePeopleEstimate(rows), 1);
    final groups = groupVisitorActivities(rows, metric);
    expect(groups, hasLength(1));
    expect(groups.single.personStatus, 'uncertain');
  });

  test('queued/no_image tidak menambah unik sementara', () {
    final rows = [
      row(id: '1', visitorKey: 'v1', reidStatus: 'new'),
      // Far from any crossing: still waiting, must not invent a visitor.
      row(
        id: '2',
        at: '2027-01-02T11:00:00.000Z',
        visitorKey: 'v-queued',
        reidStatus: 'queued',
      ),
      row(
        id: '3',
        at: '2027-01-02T12:00:00.000Z',
        visitorKey: 'v-noimg',
        reidStatus: 'no_image',
      ),
    ];
    expect(uniquePeopleEstimate(rows), 1);
    // A queued detection right after a crossing folds into that activity.
    final folded = groupVisitorActivities([
      row(id: 'a', visitorKey: 'v1', reidStatus: 'new'),
      row(
        id: 'b',
        type: 'MOTION, PEOPLE',
        category: 'Orang',
        at: '2027-01-02T10:00:10.000Z',
        visitorKey: 'v-queued',
        reidStatus: 'queued',
      ),
    ], metric);
    expect(folded, hasLength(1));
    expect(folded.single.pendingCount, 1);
  });

  test('orang berbeda tetap terpisah, kunjungan lama jadi baris baru', () {
    final groups = groupVisitorActivities([
      row(id: '1', visitorKey: 'v1', reidStatus: 'new'),
      row(
        id: '2',
        at: '2027-01-02T10:02:00.000Z',
        visitorKey: 'v2',
        reidStatus: 'new',
      ),
      row(
        id: '3',
        at: '2027-01-02T12:00:00.000Z',
        visitorKey: 'v1',
        matchedVisitorKey: 'v1',
        reidStatus: 'likely_same',
      ),
    ], metric);
    expect(groups, hasLength(3));
    expect(
      uniquePeopleEstimate([
        row(id: '1', visitorKey: 'v1', reidStatus: 'new'),
        row(
          id: '2',
          at: '2027-01-02T10:02:00.000Z',
          visitorKey: 'v2',
          reidStatus: 'new',
        ),
      ]),
      2,
    );
  });
}
