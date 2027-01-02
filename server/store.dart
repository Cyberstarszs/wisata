import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'camera_ai_logic.dart';
import 'camera_logic.dart';
import 'mysql_persistence.dart';

typedef Json = Map<String, dynamic>;

class ApiError implements Exception {
  const ApiError(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
}

final _random = Random.secure();

String newToken() => base64Url
    .encode(List.generate(32, (_) => _random.nextInt(256)))
    .replaceAll('=', '');

class TicketStore {
  TicketStore._mysql(
    Directory dataDirectory, {
    this.staticQris,
    required MySqlPersistence persistence,
  }) : _dataDirectory = dataDirectory,
       _persistence = persistence {
    _openLock('${dataDirectory.path}/mysql-server');
    _revision = 1;
  }

  /// Creates an isolated, non-persistent store for API integration tests.
  TicketStore.forTesting(Directory dataDirectory, {Json? initialState})
    : staticQris = null,
      _dataDirectory = dataDirectory,
      _persistence = null {
    dataDirectory.createSync(recursive: true);
    _openLock('${dataDirectory.path}/test-store');
    if (initialState != null) _loadState(initialState);
  }

  static Future<TicketStore> openMySql(
    Directory dataDirectory, {
    String? staticQris,
    required MySqlPersistence persistence,
  }) async {
    TicketStore? opened;
    try {
      final store = TicketStore._mysql(
        dataDirectory,
        staticQris: staticQris,
        persistence: persistence,
      );
      opened = store;
      final storedState = await persistence.loadState();
      final state = storedState ?? <String, dynamic>{};
      final cameraBefore = ((state['camera'] as List?) ?? []).cast<Json>();
      final alertsBefore = ((state['cameraAlerts'] as List?) ?? [])
          .cast<Json>();
      store._loadState(state);
      if (storedState == null) {
        store._queueFullState();
        await store.flush();
      } else {
        store._captureListChanges('camera', cameraBefore, store._camera);
        store._captureListChanges(
          'cameraAlerts',
          alertsBefore,
          store._cameraAlerts,
        );
        if (store._pendingChanges.isNotEmpty) {
          await persistence.saveChanges(store._pendingChanges.values.toList());
          store._pendingChanges.clear();
        }
        store._persistedRevision = store._revision;
      }
      return store;
    } catch (_) {
      if (opened == null) {
        await persistence.close();
      } else {
        await opened.close();
      }
      rethrow;
    }
  }

  void _openLock(String path) {
    Directory(path).parent.createSync(recursive: true);
    _lock = File('$path.lock').openSync(mode: FileMode.append);
    // One LAN server owns the store. Mutations run synchronously within that
    // process, so concurrent confirmation requests cannot admit twice.
    _lock.lockSync(FileLock.exclusive);
  }

  void _loadState(Json state, {bool normalizeTickets = true}) {
    final tickets = ((state['tickets'] as List?) ?? []).cast<Json>();
    _tickets = normalizeTickets
        ? tickets.map(_normalizeTicket).toList()
        : tickets.toList();
    _camera = ((state['camera'] as List?) ?? [])
        .cast<Json>()
        .where(
          (row) =>
              row['source']?.toString().trim().toLowerCase() != 'kamera pantai',
        )
        .toList();
    _cameraAlerts = uniqueCameraAlerts(
      ((state['cameraAlerts'] as List?) ?? [])
          .cast<Json>()
          .where(
            (row) =>
                row['source']?.toString().trim().toLowerCase() !=
                'kamera pantai',
          )
          .map(
            (row) => row['source'] == 'VIGI C320I'
                ? <String, dynamic>{...row, 'source': cameraIdentity(row)}
                : row,
          ),
    );
    _settings = {..._settings, ...((state['settings'] as Json?) ?? {})};
    _users = ((state['users'] as List?) ?? []).cast<Json>();
    _audit = ((state['audit'] as List?) ?? []).cast<Json>();
    _scans = ((state['scans'] as List?) ?? []).cast<Json>();
    _corrections = ((state['corrections'] as List?) ?? []).cast<Json>();
    _tariffHistory = ((state['tariffHistory'] as List?) ?? []).cast<Json>();
    _shifts = ((state['shifts'] as List?) ?? []).cast<Json>();
    scheduleMicrotask(_processReidQueue);
    scheduleMicrotask(_cleanupCameraImages);
    Timer.periodic(const Duration(hours: 24), (_) => _cleanupCameraImages());
  }

  final String? staticQris;
  final MySqlPersistence? _persistence;
  final Map<String, MySqlRecordChange> _pendingChanges = {};
  int _revision = 0;
  int _persistedRevision = 0;
  bool _reidQueueRunning = false;

  static String _crc16(String value) {
    var crc = 0xFFFF;
    for (final byte in utf8.encode(value)) {
      crc ^= byte << 8;
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc & 0x8000) != 0 ? ((crc << 1) ^ 0x1021) : (crc << 1);
        crc &= 0xFFFF;
      }
    }
    return crc.toRadixString(16).toUpperCase().padLeft(4, '0');
  }

  static String _dynamicQris(String payload, int amount) {
    final clean = payload.trim();
    if (!clean.startsWith('000201') || amount < 1) {
      throw const ApiError(
        503,
        'qris_unconfigured',
        'Payload QRIS statis belum valid.',
      );
    }
    final tags = <(String, String)>[];
    var offset = 0;
    while (offset < clean.length) {
      if (offset + 4 > clean.length) {
        throw const ApiError(
          503,
          'qris_unconfigured',
          'Payload QRIS statis tidak lengkap.',
        );
      }
      final tag = clean.substring(offset, offset + 2);
      final length = int.tryParse(clean.substring(offset + 2, offset + 4));
      if (length == null || offset + 4 + length > clean.length) {
        throw const ApiError(
          503,
          'qris_unconfigured',
          'Payload QRIS statis tidak valid.',
        );
      }
      final value = clean.substring(offset + 4, offset + 4 + length);
      if (tag != '63') tags.add((tag, value));
      offset += 4 + length;
    }
    var has01 = false;
    var has54 = false;
    final updated = <(String, String)>[];
    for (final (tag, value) in tags) {
      if (tag == '01') {
        updated.add(('01', '12'));
        has01 = true;
      } else if (tag == '54') {
        updated.add(('54', '$amount'));
        has54 = true;
      } else if (!has54 && int.tryParse(tag) != null && int.parse(tag) >= 55) {
        updated.add(('54', '$amount'));
        has54 = true;
        updated.add((tag, value));
      } else {
        updated.add((tag, value));
      }
    }
    if (!has01) updated.insert(1, ('01', '12'));
    if (!has54) updated.add(('54', '$amount'));
    final raw =
        '${updated.map((entry) => '${entry.$1}${entry.$2.length.toString().padLeft(2, '0')}${entry.$2}').join()}6304';
    return '$raw${_crc16(raw)}';
  }

  static Json _normalizeTicket(Json row) {
    final copy = Map<String, dynamic>.of(row);
    copy['paymentStatus'] ??= copy['paidAt'] != null ? 'paid' : 'pending';
    copy['paymentHistory'] ??= [
      {
        'at': copy['createdAt'],
        'by': copy['cashier'],
        'action': copy['paidAt'] == null || copy['verifiedBy'] != null
            ? 'pending'
            : 'paid',
        'note': copy['paidAt'] == null
            ? 'Menunggu verifikasi Owner'
            : copy['verifiedBy'] != null
            ? 'Menunggu verifikasi Owner melalui kanal resmi'
            : 'Pembayaran tunai diterima di loket',
      },
      if (copy['paidAt'] != null && copy['verifiedBy'] != null)
        {
          'at': copy['paidAt'],
          'by': copy['verifiedBy'],
          'action': 'paid',
          'note': copy['verificationEvidence'] ?? 'Pembayaran terverifikasi',
        },
    ];
    return copy;
  }

  static String _payStatus(Json row) =>
      row['paymentStatus'] as String? ??
      (row['paidAt'] != null ? 'paid' : 'pending');

  static bool _qrisPendingActive(Json row, DateTime now) {
    if (_payStatus(row) != 'pending') return _payStatus(row) == 'paid';
    final expiresAt = DateTime.tryParse(row['qrisExpiresAt'] as String? ?? '');
    return expiresAt == null || now.isBefore(expiresAt);
  }

  static bool _qrisAmountReserved(Json row, DateTime now) {
    if (row['method'] != 'qris' || row['qrisAmount'] is! int) return false;
    final status = _payStatus(row);
    if (!['pending', 'paid', 'failed', 'cancelled'].contains(status)) {
      return false;
    }
    final createdAt = DateTime.tryParse(row['createdAt'] as String? ?? '');
    return createdAt == null ||
        now.difference(createdAt) < const Duration(hours: 12);
  }

  static String _rupiah(int value) {
    final digits = '$value';
    final result = StringBuffer('Rp');
    for (var i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) result.write('.');
      result.write(digits[i]);
    }
    return result.toString();
  }

  static const unitPrice = 10000;
  final Directory _dataDirectory;
  late final RandomAccessFile _lock;
  List<Json> _tickets = [];
  List<Json> _camera = [];
  List<Json> _cameraAlerts = [];
  Json _settings = {
    'name': 'Tiket Wisata',
    'address': '',
    'admissionRate': unitPrice,
    'revision': 0,
    'parkingRates': <Json>[],
    'methods': ['tunai', 'qris', 'transfer'],
    'cashVarianceTolerance': 5000,
    'qrisAutoEnabled': false,
    'transferAccounts': <Json>[],
    'cameraSources': <Json>[],
    'shiftSchedules': <Json>[],
    'stations': [
      {'name': 'Loket Utama', 'kind': 'loket', 'active': true},
      {'name': 'Pintu Utama', 'kind': 'validasi', 'active': true},
    ],
  };
  List<Json> _users = [];
  List<Json> _audit = [];
  List<Json> _scans = [];
  List<Json> _corrections = [];
  List<Json> _tariffHistory = [];
  List<Json> _shifts = [];

  static String _now() => DateTime.now().toUtc().toIso8601String();

  void _commit(
    List<Json> next, {
    List<Json>? camera,
    List<Json>? cameraAlerts,
    Json? settings,
    List<Json>? users,
    List<Json>? audit,
    List<Json>? scans,
    List<Json>? corrections,
    List<Json>? tariffHistory,
    List<Json>? shifts,
  }) {
    _revision++;
    if (_persistence != null) {
      _captureListChanges('tickets', _tickets, next);
      if (camera != null) _captureListChanges('camera', _camera, camera);
      if (cameraAlerts != null) {
        _captureListChanges('cameraAlerts', _cameraAlerts, cameraAlerts);
      }
      if (settings != null) {
        _captureChange(MySqlRecordChange('settings', 'main', 0, settings));
      }
      if (users != null) _captureListChanges('users', _users, users);
      if (audit != null) _captureListChanges('audit', _audit, audit);
      if (scans != null) _captureListChanges('scans', _scans, scans);
      if (corrections != null) {
        _captureListChanges('corrections', _corrections, corrections);
      }
      if (tariffHistory != null) {
        _captureListChanges('tariffHistory', _tariffHistory, tariffHistory);
      }
      if (shifts != null) _captureListChanges('shifts', _shifts, shifts);
    }
    _tickets = next;
    if (camera != null) _camera = camera;
    if (cameraAlerts != null) _cameraAlerts = cameraAlerts;
    if (settings != null) _settings = settings;
    if (users != null) _users = users;
    if (audit != null) _audit = audit;
    if (scans != null) _scans = scans;
    if (corrections != null) _corrections = corrections;
    if (tariffHistory != null) _tariffHistory = tariffHistory;
    if (shifts != null) _shifts = shifts;
  }

  Future<void> flush() async {
    final persistence = _persistence;
    if (persistence == null || _revision == _persistedRevision) return;
    final version = _revision;
    final changes = _pendingChanges.values.toList();
    _pendingChanges.clear();
    try {
      await persistence.saveChanges(changes);
    } catch (_) {
      for (final change in changes) {
        _pendingChanges.putIfAbsent(change.compoundKey, () => change);
      }
      rethrow;
    }
    _persistedRevision = version;
  }

  void _queueFullState() {
    _captureListChanges('tickets', const [], _tickets);
    _captureListChanges('camera', const [], _camera);
    _captureListChanges('cameraAlerts', const [], _cameraAlerts);
    _captureChange(MySqlRecordChange('settings', 'main', 0, _settings));
    _captureListChanges('users', const [], _users);
    _captureListChanges('audit', const [], _audit);
    _captureListChanges('scans', const [], _scans);
    _captureListChanges('corrections', const [], _corrections);
    _captureListChanges('tariffHistory', const [], _tariffHistory);
    _captureListChanges('shifts', const [], _shifts);
  }

  void _captureChange(MySqlRecordChange change) =>
      _pendingChanges[change.compoundKey] = change;

  void _captureListChanges(String type, List<Json> previous, List<Json> next) {
    if (identical(previous, next)) return;
    final sharedPrefix = min(previous.length, next.length);
    var index = 0;
    while (index < sharedPrefix && identical(previous[index], next[index])) {
      index++;
    }
    if (index == previous.length && next.length >= previous.length) {
      for (; index < next.length; index++) {
        final row = next[index];
        _captureChange(
          MySqlRecordChange(type, mysqlRecordKey(type, row, index), index, row),
        );
      }
      return;
    }
    for (index = 0; index < previous.length; index++) {
      if (index < next.length && identical(previous[index], next[index])) {
        continue;
      }
      final oldRow = previous[index];
      final oldKey = mysqlRecordKey(type, oldRow, index);
      if (index >= next.length ||
          mysqlRecordKey(type, next[index], index) != oldKey) {
        _captureChange(MySqlRecordChange(type, oldKey, index, null));
      }
    }
    for (index = 0; index < next.length; index++) {
      if (index < previous.length && identical(previous[index], next[index])) {
        continue;
      }
      final row = next[index];
      _captureChange(
        MySqlRecordChange(type, mysqlRecordKey(type, row, index), index, row),
      );
    }
  }

  List<Json> _log(String user, String action, String reference) => [
    ..._audit,
    {'at': _now(), 'user': user, 'action': action, 'reference': reference},
  ];

  Json settings() => Map.of(_settings);

  Json? currentShift(String station) => _shifts
      .where((row) => row['station'] == station && row['status'] == 'open')
      .firstOrNull;

  Json? cashierShiftSummary(Json? shift) {
    if (shift == null) return null;
    final paid = _tickets
        .where(
          (ticket) =>
              ticket['shiftId'] == shift['id'] && _payStatus(ticket) == 'paid',
        )
        .toList();
    int income([String? method]) => paid
        .where((ticket) => method == null || ticket['method'] == method)
        .fold<int>(0, (sum, ticket) => sum + (ticket['total'] as int? ?? 0));
    final expected =
        shift['expectedClosingCash'] as int? ??
        (shift['status'] == 'open'
            ? expectedShiftCash(
                shift['cashier'] as String,
                shift['station'] as String,
              )
            : 0);
    return {
      'id': shift['id'],
      'station': shift['station'],
      'cashier': shift['cashier'],
      if (shift['scheduleId'] is String) 'scheduleId': shift['scheduleId'],
      if (shift['scheduleName'] is String)
        'scheduleName': shift['scheduleName'],
      if (shift['scheduledStartTime'] is String)
        'scheduledStartTime': shift['scheduledStartTime'],
      if (shift['scheduledEndTimeLabel'] is String)
        'scheduledEndTime': shift['scheduledEndTimeLabel'],
      if (shift['scheduledEndAt'] is String)
        'scheduledEndAt': shift['scheduledEndAt'],
      'status': shift['status'],
      'openedAt': shift['openedAt'],
      if (shift['closedAt'] is String) 'closedAt': shift['closedAt'],
      'openingCash': shift['openingCash'] ?? 0,
      'expectedClosingCash': expected,
      if (shift['closingCash'] is int) 'closingCash': shift['closingCash'],
      if (shift['closingVariance'] is int)
        'closingVariance': shift['closingVariance'],
      'paidSales': paid
          .map(
            (row) =>
                row['orderNo'] ??
                row['orderId'] ??
                row['requestId'] ??
                row['number'],
          )
          .toSet()
          .length,
      'ticketCount': paid.fold<int>(
        0,
        (sum, row) => sum + (row['quantity'] as int? ?? 0),
      ),
      'cashIncome': income('tunai'),
      'qrisIncome': income('qris'),
      'transferIncome': income('transfer'),
      'totalIncome': income(),
    };
  }

  List<Json> shiftAlerts() => _shifts
      .where(
        (row) =>
            row['openingVariance'] != null && row['openingVariance'] != 0 ||
            row['closingVariance'] is int &&
                (row['closingVariance'] as int).abs() >
                    (row['closingTolerance'] as int? ?? 0) ||
            _shiftScheduleOverdue(row),
      )
      .toList()
      .reversed
      .take(100)
      .map(
        (row) => {
          ...row,
          'alertType': _shiftScheduleOverdue(row)
              ? 'schedule_overdue'
              : row['closingVariance'] is int
              ? 'closing_variance'
              : 'opening_variance',
        },
      )
      .toList();

  bool _shiftScheduleOverdue(Json shift) {
    if (shift['status'] != 'open' || shift['scheduledEndAt'] is! String) {
      return false;
    }
    final scheduledEnd = DateTime.tryParse(shift['scheduledEndAt'] as String);
    return scheduledEnd != null && DateTime.now().toUtc().isAfter(scheduledEnd);
  }

  static int _minute(String value) {
    final parts = value.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  static bool shiftScheduleIsActive(Json schedule, DateTime nowWib) {
    if (schedule['active'] != true ||
        schedule['startTime'] is! String ||
        schedule['endTime'] is! String ||
        schedule['days'] is! List ||
        !RegExp(
          r'^([01]\d|2[0-3]):[0-5]\d$',
        ).hasMatch(schedule['startTime'] as String) ||
        !RegExp(
          r'^([01]\d|2[0-3]):[0-5]\d$',
        ).hasMatch(schedule['endTime'] as String)) {
      return false;
    }
    final start = _minute(schedule['startTime'] as String);
    final end = _minute(schedule['endTime'] as String);
    final minuteOfDay = nowWib.hour * 60 + nowWib.minute;
    final days = (schedule['days'] as List).whereType<int>().toSet();
    if (start < end) {
      return days.contains(nowWib.weekday) &&
          minuteOfDay >= start &&
          minuteOfDay < end;
    }
    if (minuteOfDay >= start) return days.contains(nowWib.weekday);
    if (minuteOfDay < end) {
      return days.contains(nowWib.subtract(const Duration(days: 1)).weekday);
    }
    return false;
  }

  static Set<int> _shiftScheduleSlots(Json schedule) {
    final slots = <int>{};
    final monday = DateTime.utc(2024, 1, 1);
    for (var minute = 0; minute < 7 * 24 * 60; minute++) {
      if (shiftScheduleIsActive(
        schedule,
        monday.add(Duration(minutes: minute)),
      )) {
        slots.add(minute);
      }
    }
    return slots;
  }

  static DateTime _scheduledEnd(Json schedule, DateTime nowWib) {
    final end = (schedule['endTime'] as String).split(':');
    var value = DateTime.utc(
      nowWib.year,
      nowWib.month,
      nowWib.day,
      int.parse(end[0]),
      int.parse(end[1]),
    );
    if (_minute(schedule['startTime'] as String) >=
            _minute(schedule['endTime'] as String) &&
        nowWib.hour * 60 + nowWib.minute >=
            _minute(schedule['startTime'] as String)) {
      value = value.add(const Duration(days: 1));
    }
    return value.subtract(const Duration(hours: 7));
  }

  Json openShift(Json input, String cashier, String station) {
    final requestId = input['requestId'];
    final openingCash = input['openingCash'];
    if (requestId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{16,80}$').hasMatch(requestId) ||
        openingCash is! int ||
        openingCash < 0 ||
        openingCash > 99999999999) {
      throw const ApiError(422, 'invalid_shift', 'Periksa nominal kas awal.');
    }
    final repeated = _shifts
        .where((row) => row['openRequestId'] == requestId)
        .firstOrNull;
    if (repeated != null) return repeated;
    final active = _shifts
        .where((row) => row['status'] == 'open' && row['station'] == station)
        .firstOrNull;
    if (active != null) {
      throw ApiError(
        409,
        'shift_already_open',
        'Shift ${active['cashier']} di ${active['station']} masih aktif. Tutup shift itu sebelum membuka shift baru.',
      );
    }
    final previous = _shifts
        .where((row) => row['station'] == station && row['status'] == 'closed')
        .toList();
    previous.sort(
      (a, b) => (b['closedAt'] as String).compareTo(a['closedAt'] as String),
    );
    final expected = previous.isEmpty
        ? null
        : previous.first['closingCash'] as int;
    final variance = expected == null ? 0 : openingCash - expected;
    final nowWib = DateTime.now().toUtc().add(const Duration(hours: 7));
    final schedules = ((_settings['shiftSchedules'] as List?) ?? const [])
        .cast<Json>()
        .where((schedule) {
          final assignedStations = (schedule['stations'] as List? ?? const [])
              .cast<String>();
          final assignedUsers = (schedule['users'] as List? ?? const [])
              .cast<String>();
          return schedule['active'] == true &&
              (assignedStations.isEmpty ||
                  assignedStations.contains(station)) &&
              (assignedUsers.isEmpty || assignedUsers.contains(cashier));
        })
        .where((schedule) => shiftScheduleIsActive(schedule, nowWib))
        .toList();
    final hasActiveSchedules =
        ((_settings['shiftSchedules'] as List?) ?? const [])
            .whereType<Json>()
            .any((schedule) => schedule['active'] == true);
    if (hasActiveSchedules && schedules.isEmpty) {
      throw const ApiError(
        403,
        'shift_schedule_unavailable',
        'Tidak ada jadwal shift aktif untuk akun dan stasiun ini.',
      );
    }
    if (schedules.length > 1) {
      throw const ApiError(
        409,
        'shift_schedule_ambiguous',
        'Jadwal shift bertumpuk. Minta Owner memperbaiki jadwal.',
      );
    }
    final schedule = schedules.firstOrNull;
    final row = <String, dynamic>{
      'id': 'SHIFT-${(_shifts.length + 1).toString().padLeft(6, '0')}',
      'station': station,
      'cashier': cashier,
      if (schedule != null) ...{
        'scheduleId': schedule['id'],
        'scheduleName': schedule['name'],
        'scheduledStartTime': schedule['startTime'],
        'scheduledEndTimeLabel': schedule['endTime'],
        'scheduledEndAt': _scheduledEnd(schedule, nowWib).toIso8601String(),
      },
      'status': 'open',
      'openRequestId': requestId,
      'openedAt': _now(),
      'openingCash': openingCash,
      'expectedOpeningCash': expected,
      'openingVariance': expected == null ? null : variance,
    };
    _commit(
      _tickets,
      shifts: [..._shifts, row],
      audit: _log(
        cashier,
        'Shift dibuka',
        '$station · ${_rupiah(openingCash)}${variance == 0 ? '' : ' · Selisih ${_rupiah(variance)}'}',
      ),
    );
    return row;
  }

  int expectedShiftCash(String cashier, String station) {
    final shift = currentShift(station);
    if (shift == null || shift['cashier'] != cashier) {
      throw const ApiError(
        409,
        'shift_required',
        'Buka shift sebelum melanjutkan.',
      );
    }
    return (shift['openingCash'] as int) +
        _tickets
            .where(
              (ticket) =>
                  ticket['shiftId'] == shift['id'] &&
                  ticket['method'] == 'tunai' &&
                  _payStatus(ticket) == 'paid',
            )
            .fold<int>(0, (sum, ticket) => sum + (ticket['total'] as int));
  }

  Json closeShift(Json input, String cashier, String station) {
    final requestId = input['requestId'];
    final closingCash = input['closingCash'];
    if (requestId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{16,80}$').hasMatch(requestId) ||
        closingCash is! int ||
        closingCash < 0 ||
        closingCash > 99999999999) {
      throw const ApiError(422, 'invalid_shift', 'Periksa nominal kas akhir.');
    }
    final repeated = _shifts
        .where((row) => row['closeRequestId'] == requestId)
        .firstOrNull;
    if (repeated != null) return repeated;
    final shift = currentShift(station);
    if (shift == null || shift['cashier'] != cashier) {
      throw const ApiError(
        409,
        'shift_required',
        'Shift aktif tidak ditemukan.',
      );
    }
    final expected = expectedShiftCash(cashier, station);
    final variance = closingCash - expected;
    final tolerance = _settings['cashVarianceTolerance'] as int? ?? 5000;
    final closed = <String, dynamic>{
      ...shift,
      'status': 'closed',
      'closedAt': _now(),
      'closeRequestId': requestId,
      'expectedClosingCash': expected,
      'closingCash': closingCash,
      'closingVariance': variance,
      'closingTolerance': tolerance,
    };
    final updated = [
      for (final row in _shifts) row['id'] == shift['id'] ? closed : row,
    ];
    _commit(
      _tickets,
      shifts: updated,
      audit: _log(
        cashier,
        'Shift ditutup',
        '$station · ${_rupiah(closingCash)}${variance == 0 ? '' : ' · Selisih ${_rupiah(variance)}'}',
      ),
    );
    return closed;
  }

  List<Json> shifts() => List.of(_shifts.reversed);

  List<Json> shiftReports(String from, String to) => _shifts
      .where((shift) {
        if (shift['status'] != 'closed' || shift['closedAt'] is! String) {
          return false;
        }
        final date = DateTime.parse(shift['closedAt'] as String)
            .toUtc()
            .add(const Duration(hours: 7))
            .toIso8601String()
            .substring(0, 10);
        return date.compareTo(from) >= 0 && date.compareTo(to) <= 0;
      })
      .toList()
      .reversed
      .take(500)
      .map((shift) => cashierShiftSummary(shift)!)
      .toList();

  List<Json> audit() => _audit.reversed.take(250).toList();
  List<Json> credentials() => List.of(_users);
  void recordActivity(String actor, String action, String reference) =>
      _commit(_tickets, audit: _log(actor, action, reference));

  Future<String> backup(String actor) async {
    final name = 'wisata-${_now().replaceAll(RegExp(r'[^0-9]'), '')}.sql';
    recordActivity(actor, 'Cadangan data dibuat', name);
    await flush();
    final directory = Directory('${_dataDirectory.path}/backup')
      ..createSync(recursive: true);
    await _persistence!.backupTo('${directory.path}/$name');
    return name;
  }

  List<Json> backups() {
    final directory = Directory('${_dataDirectory.path}/backup');
    if (!directory.existsSync()) return [];
    final rows = <Json>[];
    for (final entity in directory.listSync()) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.last;
      if (!RegExp(r'^wisata-[0-9]+\.sql$').hasMatch(name)) continue;
      final stat = entity.statSync();
      rows.add({
        'name': name,
        'bytes': stat.size,
        'modifiedAt': stat.modified.toUtc().toIso8601String(),
      });
    }
    rows.sort(
      (a, b) =>
          (b['modifiedAt'] as String).compareTo(a['modifiedAt'] as String),
    );
    return rows;
  }

  Json requestCorrection(String number, String actor, String reason) {
    if (!_tickets.any((row) => row['number'] == number)) {
      throw const ApiError(404, 'not_found', 'Transaksi tidak ditemukan.');
    }
    final record = <String, dynamic>{
      'id': 'KOR-${(_corrections.length + 1).toString().padLeft(4, '0')}',
      'number': number,
      'requestedBy': actor,
      'reason': reason.trim(),
      'status': 'dicatat',
      'at': _now(),
    };
    _commit(
      _tickets,
      corrections: [..._corrections, record],
      audit: _log(actor, 'Permintaan koreksi · $number', reason.trim()),
    );
    return record;
  }

  List<Json> corrections() => _corrections.reversed.toList();

  List<Json> tariffHistory() => _tariffHistory.reversed.toList();

  Json recordPrint(
    String number,
    String cashier,
    String result, {
    String? requestKey,
  }) {
    if (!['sent', 'downloaded', 'cancelled', 'failed'].contains(result)) {
      throw const ApiError(
        422,
        'invalid_print_result',
        'Hasil cetak tidak dikenal.',
      );
    }
    final ticket = _tickets
        .where((t) => t['number'] == number && t['cashier'] == cashier)
        .firstOrNull;
    if (ticket == null) {
      throw const ApiError(404, 'not_found', 'Transaksi tidak ditemukan.');
    }
    final printRequestIds = (ticket['printRequestIds'] as List? ?? const [])
        .cast<String>();
    if (requestKey != null && printRequestIds.contains(requestKey)) {
      return _public(ticket, receipt: true);
    }
    if (_payStatus(ticket) != 'paid' || ticket['paidAt'] == null) {
      throw const ApiError(
        422,
        'not_paid',
        'Struk hanya dapat dicetak untuk transaksi lunas.',
      );
    }
    final issued = result == 'sent' || result == 'downloaded';
    final previous = ticket['printCount'] as int? ?? 0;
    final updated = {
      ...ticket,
      'printCount': previous + (issued ? 1 : 0),
      'lastPrintAt': _now(),
      'lastPrintResult': result,
      if (requestKey != null)
        'printRequestIds': [...printRequestIds, requestKey],
    };
    final action = issued
        ? (previous > 0 ? 'Cetak ulang struk' : 'Cetak struk')
        : result == 'cancelled'
        ? 'Cetak struk dibatalkan'
        : 'Cetak struk gagal';
    final channel = result == 'downloaded'
        ? 'PDF diunduh'
        : 'dikirim ke printer';
    _commit([
      for (final row in _tickets)
        if (row == ticket) updated else row,
    ], audit: _log(cashier, action, issued ? '$number · $channel' : number));
    return _public(updated, receipt: true);
  }

  void saveUser(Json user, String actor) {
    final existing = _users
        .where((row) => row['user'] == user['user'])
        .firstOrNull;
    final activeScheduleAssignment =
        ((_settings['shiftSchedules'] as List?) ?? const [])
            .whereType<Json>()
            .any(
              (schedule) =>
                  schedule['active'] == true &&
                  ((schedule['users'] as List?) ?? const []).contains(
                    user['user'],
                  ),
            );
    if (activeScheduleAssignment &&
        (user['role'] != 'loket' || user['active'] != true)) {
      throw const ApiError(
        409,
        'account_in_shift_schedule',
        'Lepas akun dari jadwal shift aktif sebelum mengubah peran atau menonaktifkannya.',
      );
    }
    final activeShift = _shifts
        .where(
          (shift) =>
              shift['cashier'] == user['user'] && shift['status'] == 'open',
        )
        .firstOrNull;
    final effectiveStation =
        user['station'] ??
        (_settings['stations'] as List)
            .cast<Json>()
            .where(
              (station) =>
                  station['kind'] == 'loket' && station['active'] == true,
            )
            .firstOrNull?['name'];
    if (activeShift != null &&
        (user['role'] != 'loket' ||
            user['active'] != true ||
            effectiveStation != activeShift['station'])) {
      throw const ApiError(
        409,
        'account_has_open_shift',
        'Tutup shift aktif sebelum mengubah peran, stasiun, atau status akun.',
      );
    }
    final stamp = _now();
    final updated = {
      ...?existing,
      ...user,
      'updatedAt': stamp,
      'createdAt': existing?['createdAt'] ?? stamp,
    };
    _commit(
      _tickets,
      users: [..._users.where((row) => row['user'] != user['user']), updated],
      audit: _log(actor, 'Perubahan akun', user['user'] as String),
    );
  }

  Json saveSettings(Json body, String owner) {
    if (body['revision'] != _settings['revision']) {
      throw const ApiError(
        409,
        'settings_conflict',
        'Pengaturan berubah. Muat ulang sebelum menyimpan.',
      );
    }
    final rate = body['admissionRate'];
    final name = body['name'];
    final address = body['address'];
    final parking = body['parkingRates'];
    final methods = body['methods'];
    final cashVarianceTolerance = body['cashVarianceTolerance'] ?? 5000;
    final stations = body['stations'];
    final qrisAutoEnabled = body['qrisAutoEnabled'] ?? false;
    final transferAccounts = body['transferAccounts'] ?? <Json>[];
    if (rate is! int ||
        rate < 1 ||
        rate > 1000000 ||
        name is! String ||
        name.trim().isEmpty ||
        name.length > 80 ||
        address is! String ||
        address.length > 200 ||
        parking is! List ||
        parking.length > 50 ||
        stations is! List ||
        stations.length > 50 ||
        methods is! List ||
        methods.isEmpty ||
        methods.toSet().length != methods.length ||
        methods.any((m) => !['tunai', 'qris', 'transfer'].contains(m)) ||
        cashVarianceTolerance is! int ||
        cashVarianceTolerance < 0 ||
        cashVarianceTolerance > 1000000000 ||
        qrisAutoEnabled is! bool ||
        transferAccounts is! List ||
        transferAccounts.length > 10 ||
        (body['shiftSchedules'] is List &&
            (body['shiftSchedules'] as List).length > 30)) {
      throw const ApiError(
        422,
        'invalid_settings',
        'Periksa nama lokasi, tarif, metode pembayaran, dan toleransi kas.',
      );
    }
    final categories = <String>{};
    final cleanParking = <Json>[];
    for (final item in parking) {
      if (item is! Json ||
          item['name'] is! String ||
          (item['name'] as String).trim().isEmpty ||
          (item['name'] as String).length > 45 ||
          !categories.add((item['name'] as String).trim().toLowerCase()) ||
          item['price'] is! int ||
          (item['price'] as int) < 0 ||
          (item['price'] as int) > 1000000 ||
          item['active'] is! bool) {
        throw const ApiError(
          422,
          'invalid_parking',
          'Nama kategori parkir harus unik dan tarifnya valid.',
        );
      }
      cleanParking.add({
        'name': (item['name'] as String).trim(),
        'price': item['price'] as int,
        'active': item['active'] as bool,
      });
    }
    final stationNames = <String>{};
    final cleanStations = <Json>[];
    for (final station in stations) {
      if (station is! Json ||
          station['name'] is! String ||
          (station['name'] as String).trim().isEmpty ||
          (station['name'] as String).length > 60 ||
          !stationNames.add((station['name'] as String).trim().toLowerCase()) ||
          !['loket', 'validasi'].contains(station['kind']) ||
          station['active'] is! bool) {
        throw const ApiError(
          422,
          'invalid_station',
          'Periksa identitas dan jenis stasiun.',
        );
      }
      cleanStations.add({
        'name': (station['name'] as String).trim(),
        'kind': station['kind'] as String,
        'active': station['active'] as bool,
      });
    }
    final shiftSchedules =
        body['shiftSchedules'] ?? _settings['shiftSchedules'] ?? <Json>[];
    final scheduleIds = <String>{};
    final cleanShiftSchedules = <Json>[];
    if (shiftSchedules is! List || shiftSchedules.length > 30) {
      throw const ApiError(
        422,
        'invalid_shift_schedule',
        'Periksa jadwal shift yang disimpan.',
      );
    }
    final activeLoketNames = cleanStations
        .where((row) => row['kind'] == 'loket' && row['active'] == true)
        .map((row) => row['name'] as String)
        .toSet();
    final activeLoketUsers = _users
        .where((row) => row['role'] == 'loket' && row['active'] == true)
        .map((row) => row['user'] as String)
        .toSet();
    if (!_users.any((row) => row['user'] == 'loket')) {
      activeLoketUsers.add('loket');
    }
    for (final schedule in shiftSchedules) {
      if (schedule is! Json ||
          schedule['id'] is! String ||
          !RegExp(
            r'^[A-Za-z0-9_-]{8,80}$',
          ).hasMatch(schedule['id'] as String) ||
          !scheduleIds.add(schedule['id'] as String) ||
          schedule['name'] is! String ||
          (schedule['name'] as String).trim().isEmpty ||
          (schedule['name'] as String).trim().length > 50 ||
          schedule['startTime'] is! String ||
          !RegExp(
            r'^([01]\d|2[0-3]):[0-5]\d$',
          ).hasMatch(schedule['startTime'] as String) ||
          schedule['endTime'] is! String ||
          !RegExp(
            r'^([01]\d|2[0-3]):[0-5]\d$',
          ).hasMatch(schedule['endTime'] as String) ||
          schedule['startTime'] == schedule['endTime'] ||
          schedule['days'] is! List ||
          (schedule['days'] as List).isEmpty ||
          (schedule['days'] as List).any(
            (day) => day is! int || day < 1 || day > 7,
          ) ||
          (schedule['days'] as List).toSet().length !=
              (schedule['days'] as List).length ||
          schedule['stations'] is! List ||
          schedule['users'] is! List ||
          (schedule['stations'] as List).any((item) => item is! String) ||
          (schedule['users'] as List).any((item) => item is! String) ||
          schedule['active'] is! bool) {
        throw const ApiError(
          422,
          'invalid_shift_schedule',
          'Periksa nama, waktu, hari, dan penugasan jadwal shift.',
        );
      }
      final assignedStations = (schedule['stations'] as List).cast<String>();
      final assignedUsers = (schedule['users'] as List).cast<String>();
      if (assignedStations.toSet().length != assignedStations.length ||
          assignedUsers.toSet().length != assignedUsers.length ||
          assignedStations.any((item) => !activeLoketNames.contains(item)) ||
          assignedUsers.any((item) => !activeLoketUsers.contains(item)) ||
          assignedUsers.any((user) {
            final account = _users
                .where((row) => row['user'] == user)
                .firstOrNull;
            final assigned = account?['station'];
            return assigned is String &&
                assignedStations.isNotEmpty &&
                !assignedStations.contains(assigned);
          })) {
        throw const ApiError(
          422,
          'invalid_shift_assignment',
          'Jadwal hanya dapat ditugaskan ke loket dan akun Loket aktif.',
        );
      }
      cleanShiftSchedules.add({
        'id': schedule['id'],
        'name': (schedule['name'] as String).trim(),
        'startTime': schedule['startTime'],
        'endTime': schedule['endTime'],
        'days': (schedule['days'] as List).cast<int>()..sort(),
        'stations': List<String>.of(assignedStations),
        'users': List<String>.of(assignedUsers),
        'active': schedule['active'],
      });
    }
    final activeSchedules = cleanShiftSchedules
        .where((schedule) => schedule['active'] == true)
        .toList();
    final slotSets = [
      for (final schedule in activeSchedules) _shiftScheduleSlots(schedule),
    ];
    for (var left = 0; left < activeSchedules.length; left++) {
      final a = activeSchedules[left];
      final aStations = (a['stations'] as List).cast<String>();
      for (var right = left + 1; right < activeSchedules.length; right++) {
        final b = activeSchedules[right];
        final bStations = (b['stations'] as List).cast<String>();
        final stationOverlap =
            aStations.isEmpty ||
            bStations.isEmpty ||
            aStations.any(bStations.contains);
        if (stationOverlap && slotSets[left].any(slotSets[right].contains)) {
          throw const ApiError(
            409,
            'shift_schedule_conflict',
            'Jadwal shift aktif bertumpuk pada stasiun yang sama.',
          );
        }
      }
    }
    if (!(cleanStations.any(
          (s) => s['kind'] == 'loket' && s['active'] == true,
        ) &&
        cleanStations.any(
          (s) => s['kind'] == 'validasi' && s['active'] == true,
        ))) {
      throw const ApiError(
        422,
        'active_station_required',
        'Pertahankan setidaknya satu loket dan satu pintu masuk aktif.',
      );
    }
    final cleanMethods = [
      for (final key in ['tunai', 'qris', 'transfer'])
        if (methods.contains(key)) key,
    ];
    final accountIds = <String>{};
    final cleanTransferAccounts = <Json>[];
    for (final account in transferAccounts) {
      if (account is! Json ||
          account['id'] is! String ||
          (account['id'] as String).isEmpty ||
          !accountIds.add(account['id'] as String) ||
          account['bank'] is! String ||
          (account['bank'] as String).trim().isEmpty ||
          (account['bank'] as String).length > 40 ||
          account['number'] is! String ||
          (account['number'] as String).trim().isEmpty ||
          (account['number'] as String).length > 40 ||
          account['name'] is! String ||
          (account['name'] as String).trim().isEmpty ||
          (account['name'] as String).length > 80 ||
          account['active'] is! bool) {
        throw const ApiError(
          422,
          'invalid_transfer_account',
          'Periksa rekening transfer yang disimpan.',
        );
      }
      cleanTransferAccounts.add({
        'id': account['id'],
        'bank': (account['bank'] as String).trim(),
        'number': (account['number'] as String).trim(),
        'name': (account['name'] as String).trim(),
        'active': account['active'],
      });
    }
    final oldParking = {
      for (final item in (_settings['parkingRates'] as List).cast<Json>())
        item['name'] as String: item,
    };
    final newParking = {
      for (final item in cleanParking) item['name'] as String: item,
    };
    final oldStations = {
      for (final item in (_settings['stations'] as List).cast<Json>())
        item['name'] as String: item,
    };
    final newStations = {
      for (final item in cleanStations) item['name'] as String: item,
    };
    for (final oldName in oldParking.keys) {
      if (!newParking.containsKey(oldName) &&
          _tickets.any((t) => t['category'] == oldName)) {
        throw ApiError(
          422,
          'category_in_use',
          'Kategori $oldName masih dipakai transaksi. Nonaktifkan kategori tersebut, jangan dihapus.',
        );
      }
    }
    for (final oldName in oldStations.keys) {
      final old = oldStations[oldName]!;
      final nextStation = newStations[oldName];
      final stationHasActiveShift = _shifts.any(
        (shift) => shift['station'] == oldName && shift['status'] == 'open',
      );
      final stationHasAssignedUsers = _users.any(
        (user) =>
            user['active'] == true &&
            user['station'] == oldName &&
            user['role'] == old['kind'],
      );
      if (nextStation != null &&
          old['kind'] != nextStation['kind'] &&
          (_tickets.any((ticket) => ticket['station'] == oldName) ||
              _users.any((user) => user['station'] == oldName) ||
              _shifts.any((shift) => shift['station'] == oldName))) {
        throw ApiError(
          422,
          'station_kind_in_use',
          'Jenis stasiun $oldName sudah dipakai data. Buat stasiun baru untuk jenis yang berbeda.',
        );
      }
      if (stationHasActiveShift &&
          (nextStation == null || nextStation['active'] != true)) {
        throw ApiError(
          409,
          'station_has_open_shift',
          'Tutup shift aktif di $oldName sebelum menonaktifkan atau menghapus stasiun.',
        );
      }
      if (stationHasAssignedUsers &&
          (nextStation == null || nextStation['active'] != true)) {
        throw ApiError(
          409,
          'station_has_active_users',
          'Pindahkan akun aktif dari $oldName sebelum menonaktifkan atau menghapus stasiun.',
        );
      }
      if (!newStations.containsKey(oldName) &&
          (_tickets.any((t) => t['station'] == oldName) ||
              _users.any((u) => u['station'] == oldName) ||
              _shifts.any((shift) => shift['station'] == oldName))) {
        throw ApiError(
          422,
          'station_in_use',
          'Stasiun $oldName masih dipakai transaksi atau akun. Nonaktifkan stasiun tersebut, jangan dihapus.',
        );
      }
    }
    final next = {
      ..._settings,
      'name': name.trim(),
      'address': address.trim(),
      'admissionRate': rate,
      'parkingRates': cleanParking,
      'methods': cleanMethods,
      'cashVarianceTolerance': cashVarianceTolerance,
      'qrisAutoEnabled': qrisAutoEnabled,
      'transferAccounts': cleanTransferAccounts,
      'cameraSources': _settings['cameraSources'] ?? <Json>[],
      'shiftSchedules': cleanShiftSchedules,
      'stations': cleanStations,
      'revision': (_settings['revision'] as int) + 1,
    };
    final entries = <(String, String)>[];
    final tariffs = <Json>[];
    final at = _now();
    void log(String action, String reference) =>
        entries.add((action, reference));
    void tariff(String kind, String name, int? before, int? after) =>
        tariffs.add({
          'at': at,
          'by': owner,
          'kind': kind,
          'name': name,
          'before': before == null ? null : _rupiah(before),
          'after': after == null ? null : _rupiah(after),
        });
    if (_settings['name'] != next['name']) {
      log('Nama lokasi diubah', '${_settings['name']} → ${next['name']}');
    }
    if (_settings['address'] != next['address']) {
      final text = next['address'] as String;
      log('Alamat lokasi diubah', text.isEmpty ? '(dikosongkan)' : text);
    }
    final oldRate = _settings['admissionRate'] as int;
    if (oldRate != rate) {
      log('Tarif tiket masuk diubah', '${_rupiah(oldRate)} → ${_rupiah(rate)}');
      tariff('admission', 'Tiket masuk', oldRate, rate);
    }
    for (final entry in newParking.entries) {
      final old = oldParking[entry.key];
      final item = entry.value;
      final price = item['price'] as int;
      final active = item['active'] as bool;
      if (old == null) {
        log('Kategori parkir ditambah', '${entry.key} · ${_rupiah(price)}');
        tariff('parking', entry.key, null, price);
        continue;
      }
      final oldPrice = old['price'] as int;
      if (oldPrice != price) {
        log(
          'Tarif parkir diubah',
          '${entry.key}: ${_rupiah(oldPrice)} → ${_rupiah(price)}',
        );
        tariff('parking', entry.key, oldPrice, price);
      }
      if (old['active'] != active) {
        log(
          'Status kategori parkir diubah',
          '${entry.key}: ${old['active'] == true ? 'Aktif' : 'Nonaktif'} → ${active ? 'Aktif' : 'Nonaktif'}',
        );
      }
    }
    for (final oldName in oldParking.keys) {
      if (!newParking.containsKey(oldName)) {
        log('Kategori parkir dihapus', oldName);
      }
    }
    for (final entry in newStations.entries) {
      final old = oldStations[entry.key];
      final item = entry.value;
      final kindLabel = item['kind'] == 'loket' ? 'Loket' : 'Pintu masuk';
      final active = item['active'] as bool;
      if (old == null) {
        log('Stasiun ditambah', '${entry.key} · $kindLabel');
        continue;
      }
      if (old['kind'] != item['kind']) {
        log(
          'Jenis stasiun diubah',
          '${entry.key}: ${old['kind'] == 'loket' ? 'Loket' : 'Pintu masuk'} → $kindLabel',
        );
      }
      if (old['active'] != active) {
        log(
          'Status stasiun diubah',
          '${entry.key}: ${old['active'] == true ? 'Aktif' : 'Nonaktif'} → ${active ? 'Aktif' : 'Nonaktif'}',
        );
      }
    }
    for (final oldName in oldStations.keys) {
      if (!newStations.containsKey(oldName)) {
        log('Stasiun dihapus', oldName);
      }
    }
    final oldMethods = (_settings['methods'] as List).cast<String>();
    if (oldMethods.length != cleanMethods.length ||
        !oldMethods.every(cleanMethods.contains)) {
      const labels = {'tunai': 'Tunai', 'qris': 'QRIS', 'transfer': 'Transfer'};
      log(
        'Metode pembayaran diubah',
        'Aktif: ${cleanMethods.map((key) => labels[key]).join(', ')}',
      );
    }
    if (_settings['qrisAutoEnabled'] != qrisAutoEnabled) {
      log(
        'Mode QRIS diubah',
        qrisAutoEnabled
            ? 'Validasi QRIS otomatis aktif'
            : 'QRIS statis, validasi loket',
      );
    }
    if ((_settings['cashVarianceTolerance'] as int? ?? 5000) !=
        cashVarianceTolerance) {
      log(
        'Toleransi selisih kas diubah',
        '${_rupiah(_settings['cashVarianceTolerance'] as int? ?? 5000)} → ${_rupiah(cashVarianceTolerance)}',
      );
    }
    if (jsonEncode(_settings['transferAccounts'] ?? []) !=
        jsonEncode(cleanTransferAccounts)) {
      log(
        'Rekening transfer diubah',
        '${cleanTransferAccounts.length} rekening tersimpan',
      );
    }
    if (jsonEncode(_settings['shiftSchedules'] ?? []) !=
        jsonEncode(cleanShiftSchedules)) {
      log(
        'Jadwal shift diperbarui',
        '${cleanShiftSchedules.where((row) => row['active'] == true).length} jadwal aktif',
      );
    }
    final auditEntries = entries.isEmpty
        ? <(String, String)>[
            ('Pengaturan operasional disimpan', 'Tanpa perubahan nilai'),
          ]
        : entries;
    _commit(
      _tickets,
      settings: next,
      audit: [
        ..._audit,
        for (final (action, reference) in auditEntries)
          {'at': at, 'user': owner, 'action': action, 'reference': reference},
      ],
      tariffHistory: [..._tariffHistory, ...tariffs],
    );
    return next;
  }

  Json saveCameraSources(Json body, String owner) {
    final submitted = body['sources'];
    if (submitted is! List || submitted.length > 16) {
      throw const ApiError(
        422,
        'invalid_camera_sources',
        'Daftar kamera tidak valid.',
      );
    }
    final identities = <String>{};
    final names = <String>{};
    final clean = <Json>[];
    for (final item in submitted) {
      if (item is! Json ||
          item['source'] is! String ||
          item['name'] is! String ||
          item['location'] is! String ||
          !['people', 'vehicles'].contains(item['role'])) {
        throw const ApiError(
          422,
          'invalid_camera_source',
          'Periksa identitas, nama, lokasi, dan peran kamera.',
        );
      }
      final source = (item['source'] as String).trim();
      final name = (item['name'] as String).trim();
      final location = (item['location'] as String).trim();
      if (source.isEmpty ||
          source.length > 100 ||
          name.isEmpty ||
          name.length > 60 ||
          location.isEmpty ||
          location.length > 100 ||
          !identities.add(source.toLowerCase()) ||
          !names.add(name.toLowerCase())) {
        throw const ApiError(
          422,
          'invalid_camera_source',
          'Nama dan identitas kamera harus unik dan lengkap.',
        );
      }
      clean.add({
        'source': source,
        'name': name,
        'location': location,
        'role': item['role'],
        'activeFrom':
            item['activeFrom'] is int &&
                item['activeFrom'] >= 0 &&
                item['activeFrom'] <= 23
            ? item['activeFrom']
            : 6,
        'activeUntil':
            item['activeUntil'] is int &&
                item['activeUntil'] >= 1 &&
                item['activeUntil'] <= 24
            ? item['activeUntil']
            : 22,
      });
    }
    final next = {
      ..._settings,
      'cameraSources': clean,
      'revision': (_settings['revision'] as int? ?? 0) + 1,
    };
    _commit(
      _tickets,
      settings: next,
      audit: [
        ..._audit,
        {
          'at': _now(),
          'user': owner,
          'action': 'Sumber kamera diperbarui',
          'reference': '${clean.length} kamera',
        },
      ],
    );
    return {'sources': clean, 'revision': next['revision']};
  }

  List<Json> cameraTestRuns() =>
      ((_settings['cameraTestRuns'] as List?) ?? const [])
          .whereType<Json>()
          .toList(growable: false);

  Json startCameraTest(Json input, String owner) {
    final name = input['name'];
    final source = input['source'];
    final target = input['target'];
    final note = input['note'] is String ? input['note'] as String : '';
    if (name is! String ||
        name.trim().isEmpty ||
        name.length > 120 ||
        source is! String ||
        source.isEmpty ||
        source.length > 100 ||
        target is! int ||
        target < 0 ||
        target > 100000 ||
        note.length > 240) {
      throw const ApiError(
        422,
        'invalid_camera_test',
        'Periksa uji, kamera, dan target.',
      );
    }
    final cameras = ((_settings['cameraSources'] as List?) ?? const [])
        .whereType<Json>();
    if (!cameras.any((row) => row['source'] == source)) {
      throw const ApiError(
        422,
        'camera_test_source_missing',
        'Pilih kamera yang sudah dipetakan.',
      );
    }
    final runs = cameraTestRuns();
    if (runs.any((row) => row['finishedAt'] == null)) {
      throw const ApiError(
        409,
        'camera_test_already_running',
        'Selesaikan uji aktif terlebih dahulu.',
      );
    }
    final run = <String, dynamic>{
      'id': 'ct-${newToken()}',
      'name': name.trim(),
      'source': source,
      'target': target,
      'startedAt': _now(),
      'finishedAt': null,
      'status': 'running',
      'result': null,
      'difference': null,
      'note': note.trim(),
      'startedBy': owner,
    };
    final boundedRuns = runs.length < 200
        ? runs
        : runs.sublist(runs.length - 199);
    _commit(
      _tickets,
      settings: {
        ..._settings,
        'cameraTestRuns': [...boundedRuns, run],
      },
    );
    return run;
  }

  Json finishCameraTest(Json input, String owner) {
    final id = input['id'];
    if (id is! String || id.isEmpty) {
      throw const ApiError(422, 'invalid_camera_test', 'Uji tidak valid.');
    }
    final runs = cameraTestRuns();
    final index = runs.indexWhere((row) => row['id'] == id);
    if (index < 0 || runs[index]['finishedAt'] != null) {
      throw const ApiError(
        404,
        'camera_test_not_running',
        'Uji aktif tidak ditemukan.',
      );
    }
    final run = runs[index];
    final startedAt = DateTime.parse(run['startedAt'] as String).toUtc();
    final finishedAt = DateTime.parse(_now()).toUtc();
    final source = run['source'] as String;
    bool belongs(Json row) {
      final identity = cameraIdentity(row).toLowerCase();
      return identity == source.toLowerCase() ||
          row['deviceName']?.toString().toLowerCase() == source.toLowerCase() ||
          row['deviceIp']?.toString().toLowerCase() == source.toLowerCase() ||
          row['deviceMac']?.toString().toLowerCase() == source.toLowerCase();
    }

    // Same counting rule as the summary: explicit entries plus
    // unknown-direction crossings inside the test window; explicit exits
    // are excluded. Unknown direction is reported, never guessed as entry.
    final windowRows = _cameraAlerts.where((row) {
      if (!belongs(row) || !isCameraLineCrossing(row)) return false;
      final at = cameraOccurredAt(row);
      return at != null && !at.isBefore(startedAt) && !at.isAfter(finishedAt);
    }).toList();
    final counts = countLineCrossings(windowRows);
    final result = counts.counted;
    final note = input['note'] is String
        ? (input['note'] as String).trim()
        : '';
    if (note.length > 240) {
      throw const ApiError(
        422,
        'invalid_camera_test',
        'Catatan terlalu panjang.',
      );
    }
    final updated = <String, dynamic>{
      ...run,
      'finishedAt': finishedAt.toIso8601String(),
      'status': 'finished',
      'result': result,
      'confirmedIn': counts.confirmedIn,
      'unknownDirection': counts.unknownDirection,
      'out': counts.out,
      'countingRule':
          'Lintasan garis dalam jendela uji: masuk terkonfirmasi + arah '
          'belum diketahui; keluar terkonfirmasi tidak dihitung.',
      'directionLimitation': counts.unknownDirection > 0
          ? 'Kamera tidak mengirim arah pada sebagian lintasan, jadi hasil '
                'adalah jumlah lintasan, bukan bukti semua masuk.'
          : null,
      'difference': result - (run['target'] as int),
      if (note.isNotEmpty) 'note': note,
      'finishedBy': owner,
    };
    runs[index] = updated;
    _commit(_tickets, settings: {..._settings, 'cameraTestRuns': runs});
    return updated;
  }

  Json cancelCameraTest(Json input, String owner) {
    final id = input['id'];
    if (id is! String || id.isEmpty) {
      throw const ApiError(422, 'invalid_camera_test', 'Uji tidak valid.');
    }
    final runs = cameraTestRuns();
    final index = runs.indexWhere((row) => row['id'] == id);
    if (index < 0 || runs[index]['finishedAt'] != null) {
      throw const ApiError(
        404,
        'camera_test_not_running',
        'Uji aktif tidak ditemukan.',
      );
    }
    final updated = <String, dynamic>{
      ...runs[index],
      'finishedAt': _now(),
      'status': 'cancelled',
      'result': null,
      'difference': null,
      'finishedBy': owner,
    };
    runs[index] = updated;
    _commit(_tickets, settings: {..._settings, 'cameraTestRuns': runs});
    return updated;
  }

  Json _public(Json ticket, {bool receipt = false}) => {
    for (final entry in ticket.entries)
      if (!{
        'requestId',
        'validatedRequest',
        'cartSignature',
        'token',
        'offlineToken',
        'printRequestIds',
        'paymentProofImage',
      }.contains(entry.key))
        entry.key: entry.value,
    if (receipt && ticket['token'] != null) 'token': ticket['token'],
    if (receipt) ...{
      'siteName': ticket['siteName'] ?? _settings['name'],
      'siteAddress': ticket['siteAddress'] ?? _settings['address'],
    },
  };

  List<Json> list(String role, String user) => [
    for (final ticket in _tickets.reversed)
      if (role == 'owner' ||
          (role == 'loket' && ticket['cashier'] == user) ||
          (role == 'validasi' && ticket['validator'] == user))
        _public(ticket),
  ];

  Json? saleStatus(String requestId, String cashier) {
    for (final ticket in _tickets) {
      if (ticket['requestId'] == requestId && ticket['cashier'] == cashier) {
        return _public(ticket, receipt: true);
      }
    }
    return null;
  }

  Json? saleCartStatus(String orderId, String cashier) {
    if (orderId.isEmpty || orderId.length > 80) return null;
    final group = _tickets
        .where((row) => row['cartId'] == orderId && row['cashier'] == cashier)
        .toList();
    if (group.isEmpty) return null;
    return {
      'orderId': orderId,
      'orderNo': group.first['orderNo'],
      'method': group.first['method'],
      'paymentStatus': group.every((row) => _payStatus(row) == 'paid')
          ? 'paid'
          : 'pending',
      'tickets': [for (final row in group) _public(row, receipt: true)],
    };
  }

  Json receipt(String number, String cashier) {
    for (final ticket in _tickets) {
      if (ticket['number'] == number && ticket['cashier'] == cashier) {
        return _public(ticket, receipt: true);
      }
    }
    throw const ApiError(404, 'not_found', 'Transaksi tidak ditemukan.');
  }

  Future<Json?> paymentProof(String number) async {
    final ticket = _tickets.where((row) => row['number'] == number).firstOrNull;
    if (ticket == null) return null;
    final cartId = ticket['cartId'] as String?;
    final group = cartId == null
        ? [ticket]
        : _tickets.where((row) => row['cartId'] == cartId).toList();
    if (_persistence != null) {
      for (final row in group) {
        final proof = await _persistence.paymentProof(row['number'] as String);
        if (proof != null) return proof;
      }
      return null;
    }
    final proof = group
        .where((row) => row['paymentProofImage'] is String)
        .firstOrNull;
    if (proof == null) return null;
    return {
      'number': number,
      'image': proof['paymentProofImage'],
      'at': proof['paymentProofAt'],
      'by': proof['paymentProofBy'],
    };
  }

  Json create(Json input, String cashier, {String? station}) {
    final requestId = input['requestId'];
    final quantity = input['quantity'];
    final method = input['method'];
    final received = input['received'];
    final reference = input['reference'];
    final category = input['category'];
    if (requestId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{16,80}$').hasMatch(requestId) ||
        quantity is! int ||
        quantity < 1 ||
        quantity > 100000 ||
        !['tunai', 'qris', 'transfer'].contains(method)) {
      throw const ApiError(
        422,
        'invalid_sale',
        'Periksa jumlah orang dan metode bayar.',
      );
    }
    final normalizedRef = reference is String ? reference.trim() : null;
    final old = saleStatus(requestId, cashier);
    if (old != null) {
      if (old['quantity'] != quantity ||
          old['method'] != method ||
          old['received'] != received ||
          old['reference'] != normalizedRef ||
          old['category'] != category ||
          (input['quote'] != null && old['unitPrice'] != input['quote'])) {
        throw const ApiError(
          409,
          'request_conflict',
          'Draf ini sudah disimpan dengan rincian yang berbeda.',
        );
      }
      return old;
    }
    final shift = station == null ? null : currentShift(station);
    if (shift == null || shift['cashier'] != cashier) {
      throw const ApiError(
        409,
        'shift_required',
        'Buka shift sebelum mencatat transaksi.',
      );
    }
    if (!(_settings['methods'] as List).contains(method)) {
      throw const ApiError(
        422,
        'method_inactive',
        'Metode pembayaran tidak aktif.',
      );
    }
    if (method == 'qris' &&
        (staticQris == null || staticQris!.trim().isEmpty)) {
      throw const ApiError(
        503,
        'qris_unconfigured',
        'QRIS otomatis belum dikonfigurasi. Pilih Tunai atau Transfer.',
      );
    }
    var price = _settings['admissionRate'] as int;
    if (category != null) {
      final row = (_settings['parkingRates'] as List)
          .cast<Json>()
          .where((r) => r['name'] == category && r['active'] == true)
          .firstOrNull;
      if (row == null) {
        throw const ApiError(
          422,
          'invalid_parking',
          'Kategori parkir belum tersedia.',
        );
      }
      price = row['price'] as int;
    }
    if (input['quote'] != price) {
      throw const ApiError(
        422,
        'rate_changed',
        'Tarif berubah. Kembali ke loket untuk memuat tarif terbaru.',
      );
    }
    final total = quantity * price;
    if (method == 'tunai' &&
        (received is! int || received < total || received > 99999999999)) {
      throw const ApiError(
        422,
        'insufficient_cash',
        'Nominal tunai tidak mencukupi atau tidak valid.',
      );
    }
    if (method != 'tunai' &&
        (reference is! String ||
            reference.trim().isEmpty ||
            reference.length > 100)) {
      throw const ApiError(
        422,
        'reference_required',
        'Isi referensi pembayaran.',
      );
    }
    if (method != 'tunai') {
      final key = normalizedRef!.toUpperCase();
      final duplicate = _tickets.any((t) {
        final status = _payStatus(t);
        return t['method'] == method &&
            status != 'failed' &&
            status != 'cancelled' &&
            (t['reference'] as String?)?.trim().toUpperCase() == key;
      });
      if (duplicate) {
        throw const ApiError(
          409,
          'duplicate_reference',
          'Referensi pembayaran ini sudah tercatat pada transaksi lain.',
        );
      }
    }
    final paid = method == 'tunai';
    final now = _now();
    final record = <String, dynamic>{
      'requestId': requestId,
      'number': 'TRX-${(_tickets.length + 1).toString().padLeft(6, '0')}',
      'quantity': quantity,
      'category': category,
      'unitPrice': price,
      'total': total,
      'method': method,
      'reference': normalizedRef,
      'received': received,
      'change': paid ? (received as int) - total : null,
      'cashier': cashier,
      'station': station,
      'shiftId': shift['id'],
      'createdAt': now,
      'paidAt': paid ? now : null,
      'paymentStatus': paid ? 'paid' : 'pending',
      'paymentHistory': [
        {
          'at': now,
          'by': cashier,
          'action': paid ? 'paid' : 'pending',
          'note': paid
              ? 'Pembayaran tunai diterima di loket'
              : 'Menunggu verifikasi Owner melalui kanal resmi',
        },
      ],
      'token': paid && category == null ? 'wisata:${newToken()}' : null,
    };
    _commit(
      [..._tickets, record],
      audit: _log(
        cashier,
        paid ? 'Pembayaran tunai' : 'Pembayaran tertunda',
        record['number'] as String,
      ),
    );
    return _public(record, receipt: true);
  }

  Json createCart(Json input, String cashier, {String? station}) {
    final orderId = input['orderId'];
    final method = input['method'];
    final rawLines = input['lines'];
    final rawClientTickets = input['clientTickets'];
    final clientOrderNo = input['clientOrderNo'];
    final received = input['received'];
    final rawReference = input['reference'];
    final proofImage = input['proofImage'];
    final transferAccountId = input['transferAccountId'];
    if (orderId is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{16,80}$').hasMatch(orderId) ||
        !['tunai', 'qris', 'transfer'].contains(method) ||
        rawLines is! List ||
        rawLines.isEmpty ||
        rawLines.length > 20) {
      throw const ApiError(422, 'invalid_cart', 'Periksa keranjang transaksi.');
    }
    final normalizedReference = rawReference is String
        ? rawReference.trim()
        : null;
    final lines = <({String? category, int quantity, int price, int total})>[];
    final uniqueCategories = <String?>{};
    for (final raw in rawLines) {
      if (raw is! Json) {
        throw const ApiError(422, 'invalid_cart', 'Periksa isi keranjang.');
      }
      final category = raw['category'];
      final quantity = raw['quantity'];
      final quote = raw['quote'];
      if ((category != null && category is! String) ||
          quantity is! int ||
          quantity < 1 ||
          quantity > 100000 ||
          quote is! int ||
          !uniqueCategories.add(category as String?)) {
        throw const ApiError(
          422,
          'invalid_cart',
          'Periksa jumlah dan jenis tiket.',
        );
      }
      var price = _settings['admissionRate'] as int;
      if (category != null) {
        final parking = (_settings['parkingRates'] as List)
            .cast<Json>()
            .where((row) => row['name'] == category && row['active'] == true)
            .firstOrNull;
        if (parking == null) {
          throw const ApiError(
            422,
            'invalid_parking',
            'Kategori parkir tidak tersedia.',
          );
        }
        price = parking['price'] as int;
      }
      if (quote != price) {
        throw const ApiError(
          422,
          'rate_changed',
          'Tarif berubah. Periksa keranjang.',
        );
      }
      final total = quantity * price;
      if (total > 99999999999) {
        throw const ApiError(
          422,
          'invalid_cart',
          'Total transaksi terlalu besar.',
        );
      }
      lines.add((
        category: category,
        quantity: quantity,
        price: price,
        total: total,
      ));
    }
    final total = lines.fold<int>(0, (sum, line) => sum + line.total);
    if (total > 99999999999) {
      throw const ApiError(
        422,
        'invalid_cart',
        'Total transaksi terlalu besar.',
      );
    }
    List<Json>? clientTickets;
    if (rawClientTickets != null) {
      if (rawClientTickets is! List ||
          rawClientTickets.length != lines.length ||
          clientOrderNo is! String ||
          !RegExp(r'^ORD-[A-Z0-9_-]{8,48}$').hasMatch(clientOrderNo)) {
        throw const ApiError(
          422,
          'invalid_cart_identity',
          'Identitas transaksi offline tidak valid.',
        );
      }
      clientTickets = [];
      final numbers = <String>{};
      final tokens = <String>{};
      for (var index = 0; index < lines.length; index++) {
        final item = rawClientTickets[index];
        if (item is! Json) {
          throw const ApiError(
            422,
            'invalid_cart_identity',
            'Identitas tiket tidak valid.',
          );
        }
        final number = item['number'];
        final token = item['token'];
        final needsToken = lines[index].category == null;
        if (number is! String ||
            !RegExp(r'^TRX-[A-Z0-9_-]{8,48}$').hasMatch(number) ||
            !numbers.add(number) ||
            (needsToken &&
                (token is! String ||
                    !RegExp(r'^wisata:[A-Za-z0-9_-]{32,64}$').hasMatch(token) ||
                    !tokens.add(token))) ||
            (!needsToken && token != null)) {
          throw const ApiError(
            422,
            'invalid_cart_identity',
            'Identitas tiket atau QR tidak valid.',
          );
        }
        clientTickets.add({'number': number, 'token': token});
      }
    }
    final signature = jsonEncode({
      'method': method,
      'lines': [
        for (final line in lines)
          {
            'category': line.category,
            'quantity': line.quantity,
            'quote': line.price,
          },
      ],
      'received': received,
      'reference': normalizedReference,
      'transferAccountId': transferAccountId,
      'clientOrderNo': clientOrderNo,
      'clientTickets': clientTickets,
    });
    final existing = _tickets.where((row) => row['cartId'] == orderId).toList();
    if (existing.isNotEmpty) {
      if (existing.any((row) => row['cartSignature'] != signature)) {
        throw const ApiError(
          409,
          'request_conflict',
          'Keranjang ini sudah tersimpan dengan rincian berbeda.',
        );
      }
      return {
        'orderId': orderId,
        'orderNo': existing.first['orderNo'],
        'total': total,
        'method': method,
        'receivedTotal': method == 'tunai'
            ? existing.fold<int>(
                0,
                (sum, row) => sum + (row['received'] as int),
              )
            : null,
        'change': method == 'tunai'
            ? existing.fold<int>(
                0,
                (sum, row) => sum + ((row['change'] as int?) ?? 0),
              )
            : null,
        'tickets': [for (final row in existing) _public(row, receipt: true)],
      };
    }
    if (station == null || currentShift(station)?['cashier'] != cashier) {
      throw const ApiError(
        409,
        'shift_required',
        'Buka shift sebelum mencatat transaksi.',
      );
    }
    if (clientOrderNo != null &&
        (_tickets.any((row) => row['orderNo'] == clientOrderNo) ||
            clientTickets!.any(
              (identity) => _tickets.any(
                (row) =>
                    row['number'] == identity['number'] ||
                    row['token'] == identity['token'] ||
                    row['offlineToken'] == identity['token'],
              ),
            ))) {
      throw const ApiError(
        409,
        'client_ticket_conflict',
        'Identitas tiket sudah pernah dipakai. Periksa order yang sama.',
      );
    }
    if (!(_settings['methods'] as List).contains(method)) {
      throw const ApiError(
        422,
        'method_inactive',
        'Metode pembayaran tidak aktif.',
      );
    }
    final dynamicQris =
        method == 'qris' && _settings['qrisAutoEnabled'] == true;
    if (method == 'qris' &&
        (staticQris == null || staticQris!.trim().isEmpty)) {
      throw const ApiError(
        503,
        'qris_unconfigured',
        'Payload QRIS statis belum dipasang di server.',
      );
    }
    Json? transferAccount;
    if (method == 'transfer') {
      transferAccount = (_settings['transferAccounts'] as List)
          .cast<Json>()
          .where(
            (row) => row['id'] == transferAccountId && row['active'] == true,
          )
          .firstOrNull;
      if (transferAccount == null) {
        throw const ApiError(
          422,
          'transfer_account_required',
          'Pilih rekening transfer aktif milik Owner.',
        );
      }
    }
    final needsProof =
        method == 'transfer' || (method == 'qris' && !dynamicQris);
    if (needsProof) {
      if (proofImage is! String || proofImage.length > 1400000) {
        throw const ApiError(
          422,
          'payment_proof_required',
          'Foto bukti pembayaran wajib diambil dari kamera.',
        );
      }
      try {
        final bytes = base64Decode(proofImage);
        if (bytes.length < 100 ||
            bytes.length > 1000000 ||
            !(bytes.length > 3 && bytes[0] == 0xff && bytes[1] == 0xd8 ||
                bytes.length > 8 && bytes[0] == 0x89 && bytes[1] == 0x50)) {
          throw const FormatException();
        }
      } on FormatException {
        throw const ApiError(
          422,
          'payment_proof_invalid',
          'Foto bukti tidak valid atau terlalu besar.',
        );
      }
    }
    if (method == 'tunai' &&
        (received is! int || received < total || received > 99999999999)) {
      throw const ApiError(
        422,
        'insufficient_cash',
        'Nominal tunai tidak mencukupi.',
      );
    }
    if (method == 'transfer' &&
        (normalizedReference == null ||
            normalizedReference.isEmpty ||
            normalizedReference.length > 100)) {
      throw const ApiError(
        422,
        'reference_required',
        'Isi referensi pembayaran.',
      );
    }
    if (method == 'transfer') {
      final referenceKey = normalizedReference!.toUpperCase();
      final duplicate = _tickets.any((row) {
        final status = _payStatus(row);
        return row['method'] == method &&
            status != 'failed' &&
            status != 'cancelled' &&
            (row['reference'] as String?)?.trim().toUpperCase() == referenceKey;
      });
      if (duplicate) {
        throw const ApiError(
          409,
          'duplicate_reference',
          'Referensi pembayaran sudah tercatat.',
        );
      }
    }
    final paid = method == 'tunai' || (method == 'qris' && !dynamicQris);
    int? qrisAmount;
    String? qrisPayload;
    int? qrisUniqueCode;
    if (method == 'qris' && dynamicQris) {
      final reserved = _tickets
          .where((row) => _qrisAmountReserved(row, DateTime.now().toUtc()))
          .map((row) => row['qrisAmount'])
          .whereType<int>()
          .toSet();
      for (var code = 1; code <= 999; code++) {
        if (total + code <= 99999999999 && !reserved.contains(total + code)) {
          qrisUniqueCode = code;
          qrisAmount = total + code;
          break;
        }
      }
      if (qrisAmount == null) {
        throw const ApiError(
          409,
          'qris_queue_full',
          'Antrean QRIS untuk nominal ini penuh. Coba lagi sebentar.',
        );
      }
      qrisPayload = _dynamicQris(staticQris!, qrisAmount);
    } else if (method == 'qris') {
      qrisAmount = total;
      qrisPayload = staticQris;
    }
    final now = _now();
    final qrisExpiresAt = dynamicQris
        ? DateTime.now()
              .toUtc()
              .add(const Duration(minutes: 60))
              .toIso8601String()
        : null;
    final orderNo =
        clientOrderNo ??
        'ORD-${(_tickets.length + 1).toString().padLeft(6, '0')}';
    var remainingCash = paid ? received as int : 0;
    final created = <Json>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index];
      final clientTicket = clientTickets == null ? null : clientTickets[index];
      final last = index == lines.length - 1;
      final lineReceived = paid ? (last ? remainingCash : line.total) : null;
      if (paid && !last) remainingCash -= line.total;
      final record = <String, dynamic>{
        'requestId': '$orderId-${index + 1}',
        'cartId': orderId,
        'orderNo': orderNo,
        'cartIndex': index + 1,
        'cartSize': lines.length,
        'cartSignature': signature,
        'number':
            clientTicket?['number'] ??
            'TRX-${(_tickets.length + index + 1).toString().padLeft(6, '0')}',
        'quantity': line.quantity,
        'category': line.category,
        'unitPrice': line.price,
        'total': line.total,
        'method': method,
        'reference': normalizedReference,
        if (transferAccount != null) 'transferAccount': transferAccount,
        if (index == 0 && needsProof && proofImage is String) ...{
          'paymentProofImage': proofImage,
          'paymentProofBy': cashier,
          'paymentProofAt': now,
        },
        if (method == 'qris') ...{
          'qrisAmount': qrisAmount,
          'qrisUniqueCode': qrisUniqueCode,
          'qrisPayload': qrisPayload,
          'qrisExpiresAt': qrisExpiresAt,
        },
        'received': lineReceived,
        'change': paid && last ? lineReceived! - line.total : (paid ? 0 : null),
        'cashier': cashier,
        'station': station,
        'shiftId': currentShift(station)!['id'],
        'createdAt': now,
        'paidAt': paid ? now : null,
        'paymentStatus': paid ? 'paid' : 'pending',
        'paymentHistory': [
          {
            'at': now,
            'by': cashier,
            'action': paid ? 'paid' : 'pending',
            'note': paid
                ? method == 'tunai'
                      ? 'Pembayaran tunai diterima di loket'
                      : 'QRIS statis diperiksa loket; foto bukti tersimpan'
                : 'Menunggu verifikasi Owner melalui kanal resmi',
          },
        ],
        if (line.category == null && clientTicket?['token'] is String)
          'offlineToken': clientTicket!['token'],
        'token': paid && line.category == null
            ? (clientTicket?['token'] as String? ?? 'wisata:${newToken()}')
            : null,
      };
      created.add(record);
    }
    _commit(
      [..._tickets, ...created],
      audit: _log(
        cashier,
        paid ? 'Keranjang dibayar tunai' : 'Keranjang menunggu pembayaran',
        '$orderId · ${created.length} item · ${_rupiah(total)}',
      ),
    );
    return {
      'orderId': orderId,
      'orderNo': orderNo,
      'total': total,
      'method': method,
      if (method == 'qris') ...{
        'paymentAmount': qrisAmount,
        'qrisUniqueCode': qrisUniqueCode,
        'qrisPayload': qrisPayload,
      },
      'receivedTotal': paid ? received : null,
      'change': paid ? (received as int) - total : null,
      'tickets': [for (final row in created) _public(row, receipt: true)],
    };
  }

  Json settleQrisNotification(int amount, String source) {
    if (amount < 1 || amount > 99999999999) {
      throw const ApiError(
        422,
        'invalid_amount',
        'Nominal notifikasi tidak valid.',
      );
    }
    final nowUtc = DateTime.now().toUtc();
    final candidates = _tickets
        .where(
          (row) =>
              row['method'] == 'qris' &&
              row['qrisAmount'] == amount &&
              _payStatus(row) == 'pending' &&
              _qrisPendingActive(row, nowUtc),
        )
        .toList();
    final groups = <String, List<Json>>{};
    for (final row in candidates) {
      final id = row['cartId'] as String? ?? row['number'] as String;
      groups.putIfAbsent(id, () => []).add(row);
    }
    if (groups.length != 1) {
      if (groups.isEmpty) {
        final paid = _tickets
            .where(
              (row) =>
                  row['method'] == 'qris' &&
                  row['qrisAmount'] == amount &&
                  _payStatus(row) == 'paid',
            )
            .toList();
        if (paid.isNotEmpty) {
          return {
            'ok': true,
            'alreadyPaid': true,
            'orderId': paid.first['cartId'],
            'amount': amount,
          };
        }
      }
      throw ApiError(
        groups.isEmpty ? 404 : 409,
        groups.isEmpty ? 'qris_order_not_found' : 'qris_amount_ambiguous',
        groups.isEmpty
            ? 'Tidak ada order QRIS menunggu dengan nominal ini.'
            : 'Nominal cocok ke beberapa order. Perlu cek manual.',
      );
    }
    final cartId = groups.keys.single;
    final group = _tickets
        .where(
          (row) =>
              (row['cartId'] as String? ?? row['number'] as String) == cartId,
        )
        .toList();
    if (group.any(
      (row) => _payStatus(row) != 'pending' || row['method'] != 'qris',
    )) {
      throw const ApiError(
        409,
        'qris_order_changed',
        'Status order berubah. Periksa transaksi.',
      );
    }
    final now = _now();
    final settled = <String, Json>{
      for (final row in group)
        row['number'] as String: {
          ...row,
          'paidAt': now,
          'paymentStatus': 'paid',
          'verifiedBy': source,
          'verificationEvidence': 'QRIS otomatis · ${_rupiah(amount)}',
          'paymentHistory': [
            ...(row['paymentHistory'] as List? ?? []).cast<Json>(),
            {
              'at': now,
              'by': source,
              'action': 'paid',
              'note': 'QRIS cocok · ${_rupiah(amount)}',
            },
          ],
          'token': row['category'] == null
              ? (row['offlineToken'] as String? ?? 'wisata:${newToken()}')
              : null,
        },
    };
    _commit(
      [for (final row in _tickets) settled[row['number']] ?? row],
      audit: _log(
        source,
        'QRIS otomatis lunas',
        '$cartId · ${_rupiah(amount)}',
      ),
    );
    return {
      'orderId': cartId,
      'amount': amount,
      'tickets': [
        for (final row in group)
          _public(settled[row['number']]!, receipt: true),
      ],
    };
  }

  Json verifyPayment(String number, String owner, String evidence) {
    final ticket = _tickets.where((t) => t['number'] == number).firstOrNull;
    if (ticket == null) {
      throw const ApiError(404, 'not_found', 'Transaksi tidak ditemukan.');
    }
    final cartId = ticket['cartId'] as String?;
    final group = cartId == null
        ? [ticket]
        : _tickets.where((row) => row['cartId'] == cartId).toList();
    final status = _payStatus(ticket);
    if (status == 'paid') return _public(ticket);
    if (group.any((row) => _payStatus(row) != 'pending')) {
      throw ApiError(
        409,
        'invalid_transition',
        'Pembayaran berstatus ${_payLabel(status)} dan tidak dapat ditandai lunas.',
      );
    }
    if (_tickets.any(
      (other) =>
          other != ticket &&
          (cartId == null || other['cartId'] != cartId) &&
          other['method'] == ticket['method'] &&
          _payStatus(other) == 'paid' &&
          (other['reference'] as String?)?.trim().toUpperCase() ==
              (ticket['reference'] as String).trim().toUpperCase(),
    )) {
      throw const ApiError(
        409,
        'duplicate_payment',
        'Referensi pembayaran ini sudah digunakan.',
      );
    }
    final now = _now();
    final verified = <String, Json>{
      for (final row in group)
        row['number'] as String: {
          ...row,
          'paidAt': now,
          'paymentStatus': 'paid',
          'verifiedBy': owner,
          'verificationEvidence': evidence,
          'paymentHistory': [
            ...(row['paymentHistory'] as List? ?? []).cast<Json>(),
            {'at': now, 'by': owner, 'action': 'paid', 'note': evidence},
          ],
          'token': row['category'] == null
              ? (row['offlineToken'] as String? ?? 'wisata:${newToken()}')
              : null,
        },
    };
    _commit([
      for (final row in _tickets) verified[row['number']] ?? row,
    ], audit: _log(owner, 'Verifikasi pembayaran', cartId ?? number));
    return _public(verified[number]!);
  }

  Json markPayment(String number, String owner, String action, String reason) {
    if (!['failed', 'cancelled'].contains(action)) {
      throw const ApiError(
        422,
        'invalid_action',
        'Pilih status gagal atau dibatalkan.',
      );
    }
    final ticket = _tickets.where((t) => t['number'] == number).firstOrNull;
    if (ticket == null) {
      throw const ApiError(404, 'not_found', 'Transaksi tidak ditemukan.');
    }
    final cartId = ticket['cartId'] as String?;
    final group = cartId == null
        ? [ticket]
        : _tickets.where((row) => row['cartId'] == cartId).toList();
    final status = _payStatus(ticket);
    if (group.any((row) => _payStatus(row) != 'pending')) {
      throw ApiError(
        409,
        'invalid_transition',
        status == 'paid'
            ? 'Pembayaran sudah lunas dan tidak dapat diubah menjadi ${_payLabel(action)}.'
            : 'Pembayaran sudah berstatus ${_payLabel(status)}.',
      );
    }
    final now = _now();
    final updated = <String, Json>{
      for (final row in group)
        row['number'] as String: {
          ...row,
          'paymentStatus': action,
          'paymentHistory': [
            ...(row['paymentHistory'] as List? ?? []).cast<Json>(),
            {'at': now, 'by': owner, 'action': action, 'note': reason},
          ],
        },
    };
    _commit(
      [for (final row in _tickets) updated[row['number']] ?? row],
      audit: _log(
        owner,
        action == 'failed'
            ? 'Pembayaran ditandai gagal'
            : 'Pembayaran dibatalkan',
        '${cartId ?? number} · $reason',
      ),
    );
    return _public(updated[number]!);
  }

  static String _payLabel(String status) => switch (status) {
    'paid' => 'lunas',
    'failed' => 'gagal',
    'cancelled' => 'dibatalkan',
    _ => 'menunggu verifikasi',
  };

  Json _findToken(String token) {
    if (token.isEmpty) {
      throw const ApiError(404, 'invalid_ticket', 'Kode tiket tidak valid.');
    }
    return _tickets.where((t) => t['token'] == token).firstOrNull ??
        (throw const ApiError(
          404,
          'invalid_ticket',
          'Tiket tidak sah atau pembayaran belum terverifikasi.',
        ));
  }

  Json inspect(String token) => _public(_findToken(token));

  void _appendScan({
    required String user,
    String? station,
    required String action,
    required String result,
    String? code,
    String? number,
    int? people,
    String? message,
  }) {
    final row = <String, dynamic>{
      'id': 'SCAN-${(_scans.length + 1).toString().padLeft(6, '0')}',
      'at': _now(),
      'user': user,
      'station': station,
      'action': action,
      'result': result,
      'code': code,
      'number': number,
      'people': people,
      'message': message,
    };
    _commit(_tickets, scans: [..._scans, row]);
  }

  void recordRejection(
    String user,
    String? station,
    String action,
    ApiError error, {
    String? number,
  }) {
    _appendScan(
      user: user,
      station: station,
      action: action,
      result: 'rejected',
      code: error.code,
      number: number,
      message: error.message,
    );
    recordActivity(
      user,
      action == 'check' ? 'Pemindaian ditolak' : 'Validasi ditolak',
      error.code,
    );
  }

  Json checkTicket(String token, String validator, String? station) {
    try {
      final ticket = _findToken(token);
      _appendScan(
        user: validator,
        station: station,
        action: 'check',
        result: 'valid',
        number: ticket['number'] as String,
        people: ticket['quantity'] as int,
      );
      return _public(ticket);
    } on ApiError catch (error) {
      recordRejection(validator, station, 'check', error);
      rethrow;
    }
  }

  Json admitTicket(
    String token,
    String requestId,
    String validator,
    String? station,
  ) {
    String? number;
    try {
      final ticket = _findToken(token);
      number = ticket['number'] as String;
      if (ticket['usedAt'] != null) {
        if (ticket['validator'] == validator &&
            ticket['validatedRequest'] == requestId) {
          return _public(ticket);
        }
        throw const ApiError(
          409,
          'already_used',
          'Tiket sudah digunakan. Jangan izinkan masuk ulang.',
        );
      }
      final now = _now();
      final scan = <String, dynamic>{
        'id': 'SCAN-${(_scans.length + 1).toString().padLeft(6, '0')}',
        'at': now,
        'user': validator,
        'station': station,
        'action': 'admit',
        'result': 'admitted',
        'code': null,
        'number': number,
        'people': ticket['quantity'] as int,
        'message': 'Rombongan masuk',
      };
      final updated = {
        ...ticket,
        'usedAt': now,
        'validator': validator,
        'validatedRequest': requestId,
        'validatorStation': station,
      };
      _commit(
        [
          for (final row in _tickets)
            if (row == ticket) updated else row,
        ],
        scans: [..._scans, scan],
        audit: _log(validator, 'Validasi tiket', number),
      );
      return _public(updated);
    } on ApiError catch (error) {
      recordRejection(validator, station, 'admit', error, number: number);
      rethrow;
    }
  }

  List<Json> scansFor(String role, String user) => [
    for (final row in _scans.reversed)
      if (role == 'owner' || row['user'] == user) row,
  ].take(250).toList();

  (DateTime, DateTime) _window(String period, [String? from, String? to]) {
    final now = DateTime.now().toUtc().add(const Duration(hours: 7));
    final today = DateTime.utc(now.year, now.month, now.day);
    if (period == 'custom') {
      DateTime? day(String? value) {
        if (value == null || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
          return null;
        }
        final result = DateTime.tryParse('${value}T00:00:00Z');
        return result?.toIso8601String().startsWith(value) == true
            ? result
            : null;
      }

      final first = day(from), last = day(to);
      if (first == null ||
          last == null ||
          first.isAfter(last) ||
          last.isAfter(today) ||
          last.difference(first).inDays > 366) {
        throw const ApiError(
          422,
          'invalid_period',
          'Pilih awal dan akhir periode yang valid, maksimal 367 hari.',
        );
      }
      return (first, last);
    }
    final start = switch (period) {
      '7days' => today.subtract(const Duration(days: 6)),
      '30days' => today.subtract(const Duration(days: 29)),
      'week' => today.subtract(Duration(days: today.weekday - 1)),
      'month' => DateTime.utc(now.year, now.month),
      'year' => DateTime.utc(now.year),
      _ => today,
    };
    return (start, today);
  }

  Json summary(
    String period, {
    String? fromDate,
    String? toDate,
    String? type,
    String? status,
    String? station,
    String? cashier,
    String? method,
  }) {
    final (start, today) = _window(period, fromDate, toDate);
    final from = start.subtract(const Duration(hours: 7));
    final until = today.add(const Duration(days: 1, hours: -7));
    bool within(dynamic value) {
      if (value is! String) return false;
      final time = DateTime.parse(value);
      return !time.isBefore(from) && time.isBefore(until);
    }

    String pick(String? value, Set<String> allowed, String label) {
      final normalized = value == null || value.isEmpty ? 'all' : value;
      if (!allowed.contains(normalized)) {
        throw ApiError(422, 'invalid_filter', 'Filter $label tidak valid.');
      }
      return normalized;
    }

    final fType = pick(type, {'all', 'admission', 'parking'}, 'jenis');
    final fStatus = pick(status, {
      'all',
      'paid',
      'pending',
      'failed',
      'cancelled',
    }, 'status');
    final fMethod = pick(method, {
      'all',
      'tunai',
      'qris',
      'transfer',
    }, 'metode');
    final fStation = station == null || station.isEmpty ? 'all' : station;
    final fCashier = cashier == null || cashier.isEmpty ? 'all' : cashier;
    if (fStation.length > 60 || fCashier.length > 40) {
      throw const ApiError(
        422,
        'invalid_filter',
        'Filter loket atau petugas tidak valid.',
      );
    }
    bool matches(Json row) {
      if (fType == 'admission' && row['category'] != null) return false;
      if (fType == 'parking' && row['category'] == null) return false;
      if (fStatus != 'all' && _payStatus(row) != fStatus) return false;
      if (fMethod != 'all' && row['method'] != fMethod) return false;
      if (fStation != 'all' && row['station'] != fStation) return false;
      if (fCashier != 'all' && row['cashier'] != fCashier) return false;
      return true;
    }

    final scoped = _tickets
        .where((t) => within(t['paidAt'] ?? t['createdAt']) && matches(t))
        .toList();
    final paid = scoped.where((t) => _payStatus(t) == 'paid').toList();
    final paidOrders = paid
        .map((row) => row['cartId'] as String? ?? row['number'] as String)
        .toSet();
    final verified = _tickets
        .where(
          (t) => _payStatus(t) == 'paid' && within(t['usedAt']) && matches(t),
        )
        .toList();
    final admission = paid.where((t) => t['category'] == null).toList();
    final parking = paid.where((t) => t['category'] != null).toList();
    int sum(Iterable<Json> rows, String key) =>
        rows.fold<int>(0, (amount, t) => amount + (t[key] as int));

    String bucket(Json row, String field) {
      final date = DateTime.parse(
        row[field] as String,
      ).toUtc().add(const Duration(hours: 7));
      return period == 'today'
          ? '${date.hour.toString().padLeft(2, '0')}.00'
          : date.toIso8601String().substring(0, 10);
    }

    final incomeByBucket = <String, int>{};
    for (final row in paid) {
      final key = bucket(row, 'paidAt');
      incomeByBucket.update(
        key,
        (value) => value + (row['total'] as int),
        ifAbsent: () => row['total'] as int,
      );
    }
    final peopleByBucket = <String, int>{};
    for (final row in verified) {
      final key = bucket(row, 'usedAt');
      peopleByBucket.update(
        key,
        (value) => value + (row['quantity'] as int),
        ifAbsent: () => row['quantity'] as int,
      );
    }
    final chartKeys = {...incomeByBucket.keys, ...peopleByBucket.keys}.toList()
      ..sort();
    final stationNames = <String>{
      ...(_settings['stations'] as List)
          .cast<Json>()
          .where((s) => s['kind'] == 'loket')
          .map((s) => s['name'] as String),
      for (final row in _tickets)
        if (row['station'] is String) row['station'] as String,
    }.toList()..sort();
    final cashierNames =
        _tickets.map((row) => row['cashier'] as String).toSet().toList()
          ..sort();
    final statusCounts = {
      for (final status in ['paid', 'pending', 'failed', 'cancelled'])
        status: scoped
            .where((t) => _payStatus(t) == status)
            .map((row) => row['cartId'] as String? ?? row['number'] as String)
            .toSet()
            .length,
    };
    return {
      'from': start.toIso8601String().substring(0, 10),
      'to': today.toIso8601String().substring(0, 10),
      'income': sum(paid, 'total'),
      'admissionIncome': sum(admission, 'total'),
      'parkingIncome': sum(parking, 'total'),
      'vehicles': sum(parking, 'quantity'),
      'parkingBreakdown': {
        for (final category
            in parking.map((row) => row['category'] as String).toSet())
          category: sum(
            parking.where((row) => row['category'] == category),
            'quantity',
          ),
      },
      'methods': {
        for (final item in ['tunai', 'qris', 'transfer'])
          item: sum(paid.where((t) => t['method'] == item), 'total'),
      },
      'transactions': paidOrders.length,
      'peopleSold': sum(admission, 'quantity'),
      'peopleAdmitted': verified.fold<int>(
        0,
        (n, t) => n + (t['quantity'] as int),
      ),
      'pending': statusCounts['pending'],
      'failed': statusCounts['failed'],
      'cancelled': statusCounts['cancelled'],
      'statusCounts': statusCounts,
      'trend': [
        for (final key in chartKeys)
          {
            'label': key,
            'people': peopleByBucket[key] ?? 0,
            'income': incomeByBucket[key] ?? 0,
          },
      ],
      'filters': {
        'type': fType,
        'status': fStatus,
        'station': fStation,
        'cashier': fCashier,
        'method': fMethod,
      },
      'facets': {'stations': stationNames, 'cashiers': cashierNames},
      'rows': [for (final row in scoped.reversed) _public(row)],
    };
  }

  Json recordCamera(Json input) {
    final source = input['source'];
    final eventId = input['eventId'];
    final metric = input['metric'];
    final direction = input['direction'];
    final count = input['count'];
    final startText = input['start'];
    final endText = input['end'];
    final isoZone = RegExp(r'(Z|[+-]\d\d:\d\d)$');
    final start = startText is String && isoZone.hasMatch(startText)
        ? DateTime.tryParse(startText)
        : null;
    final end = endText is String && isoZone.hasMatch(endText)
        ? DateTime.tryParse(endText)
        : null;
    if (source is! String ||
        source.trim().isEmpty ||
        source.length > 60 ||
        eventId is! String ||
        eventId.isEmpty ||
        eventId.length > 120 ||
        !['people', 'vehicles'].contains(metric) ||
        !['in', 'out'].contains(direction) ||
        count is! int ||
        count < 0 ||
        count > 10000000 ||
        start == null ||
        end == null ||
        !start.isBefore(end) ||
        end.isAfter(DateTime.now().toUtc())) {
      throw const ApiError(
        422,
        'invalid_camera_event',
        'Kirim satu interval yang sudah selesai, dengan zona waktu, sumber, metrik, arah, dan hitungan.',
      );
    }
    final event = <String, dynamic>{
      'source': source.trim(),
      'eventId': eventId,
      'metric': metric,
      'direction': direction,
      'count': count,
      'start': start.toUtc().toIso8601String(),
      'end': end.toUtc().toIso8601String(),
    };
    for (final previous in _camera) {
      if (previous['source'] != event['source']) continue;
      if (previous['eventId'] == eventId) {
        if (event.entries.every(
          (entry) => previous[entry.key] == entry.value,
        )) {
          return {'duplicate': true};
        }
        throw const ApiError(
          409,
          'camera_event_conflict',
          'ID kiriman ini sudah dipakai untuk data berbeda.',
        );
      }
      if (previous['metric'] == metric &&
          previous['direction'] == direction &&
          start.isBefore(DateTime.parse(previous['end'] as String)) &&
          end.isAfter(DateTime.parse(previous['start'] as String))) {
        throw const ApiError(
          409,
          'overlapping_camera_event',
          'Interval bertumpang tindih untuk sumber, metrik, dan arah yang sama.',
        );
      }
    }
    event['receivedAt'] = _now();
    _commit(_tickets, camera: [..._camera, event]);
    return {'duplicate': false};
  }

  String? _findCameraValue(dynamic value, List<String> keys) {
    if (value is Map) {
      for (final entry in value.entries) {
        final key = entry.key.toString().toLowerCase();
        if (keys.contains(key) &&
            (entry.value is String || entry.value is num)) {
          final text = entry.value.toString().trim();
          if (text.isNotEmpty) return text;
        }
      }
      for (final child in value.values) {
        final found = _findCameraValue(child, keys);
        if (found != null) return found;
      }
    } else if (value is List) {
      for (final child in value) {
        final found = _findCameraValue(child, keys);
        if (found != null) return found;
      }
    }
    return null;
  }

  String? _cameraEncodedImage(Json raw, Json input) =>
      _findCameraValue(raw, [
        'image',
        'image_data',
        'imagedata',
        'snapshot',
        'picture',
        'pic',
        'jpeg',
        'jpg',
        'base64',
      ]) ??
      _findCameraValue(input, [
        'image',
        'image_data',
        'imagedata',
        'snapshot',
        'picture',
        'pic',
        'jpeg',
        'jpg',
        'base64',
      ]);

  String? _saveCameraImage(String eventId, Json raw, Json input) {
    final encoded = _cameraEncodedImage(raw, input);
    if (encoded == null || encoded.length < 100 || encoded.length > 7000000) {
      return null;
    }
    try {
      final clean = encoded.contains(',')
          ? encoded.substring(encoded.indexOf(',') + 1)
          : encoded;
      var bytes = base64Decode(clean);
      if (bytes.length < 100 || bytes.length > 5000000) return null;
      try {
        final decoded = img.decodeImage(Uint8List.fromList(bytes));
        if (decoded != null) {
          final resized = decoded.width > 1280
              ? img.copyResize(decoded, width: 1280)
              : decoded;
          bytes = img.encodeJpg(resized, quality: 75);
        }
      } catch (_) {}
      final dir = Directory('${_dataDirectory.path}/camera-images')
        ..createSync(recursive: true);
      var hash = 0;
      for (final byte in bytes) {
        hash = ((hash * 31) + byte) & 0x7fffffff;
      }
      final safe = eventId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
      final file = File('${dir.path}/$safe-$hash.jpg');
      if (!file.existsSync()) file.writeAsBytesSync(bytes, flush: true);
      _cleanupCameraImages();
      return file.path;
    } catch (_) {
      return null;
    }
  }

  void _cleanupCameraImages() {
    try {
      final dir = Directory('${_dataDirectory.path}/camera-images');
      if (!dir.existsSync()) return;
      final cutoff = DateTime.now().subtract(const Duration(days: 365));
      for (final entity in dir.listSync()) {
        if (entity is File && entity.lastModifiedSync().isBefore(cutoff)) {
          entity.deleteSync();
        }
      }
    } catch (_) {}
  }

  File? cameraImageFile(String eventId) {
    final row = _cameraAlerts.where((r) => r['id'] == eventId).firstOrNull;
    final path = row?['imagePath'];
    if (path is! String) return null;
    final file = File(path);
    return file.existsSync() ? file : null;
  }

  Json recordVigiAlarm(Json input) {
    final deviceName = input['device_name'];
    final ip = input['ip'];
    final mac = input['mac'];
    final events = input['event_list'];
    if (events is! List || events.length > 32) {
      throw const ApiError(
        422,
        'invalid_camera_alarm',
        'Format alarm kamera tidak valid.',
      );
    }
    final cleanDeviceName = deviceName is String && deviceName.trim().isNotEmpty
        ? deviceName.trim().substring(0, min(deviceName.trim().length, 80))
        : null;
    final cleanIp = ip is String && ip.length <= 45 ? ip : null;
    final cleanMac = mac is String && mac.length <= 40 ? mac : null;
    final source = cleanDeviceName ?? cleanIp ?? cleanMac;
    if (source == null) {
      throw const ApiError(
        422,
        'camera_identity_missing',
        'Identitas sumber kamera tidak tersedia.',
      );
    }
    final receivedAt = _now();
    final next = [..._cameraAlerts];
    var inserted = 0;
    for (final raw in events) {
      if (raw is! Json) continue;
      final eventTypeRaw = raw['event_type'];
      final eventType = eventTypeRaw is List
          ? eventTypeRaw.whereType<String>().join(', ')
          : eventTypeRaw is String
          ? eventTypeRaw
          : '';
      final timeRaw = raw['dateTime'];
      if (eventType.trim().isEmpty || timeRaw is! String) continue;
      final parsedTime = _parseVigiTime(timeRaw);
      if (parsedTime == null ||
          parsedTime.isAfter(
            DateTime.now().toUtc().add(const Duration(minutes: 5)),
          )) {
        continue;
      }
      final cleanType = eventType.trim().substring(
        0,
        min(eventType.trim().length, 100),
      );
      final objectCount = cameraObjectCountKnown({
        'objectCount': raw['obj_num'] ?? raw['objNum'] ?? raw['object_count'],
      });
      final trackId = _findCameraValue(raw, [
        'track_id',
        'trackid',
        'track_no',
        'trackno',
        'object_id',
        'objectid',
        'obj_id',
        'objid',
        'target_id',
        'targetid',
        'person_id',
        'personid',
      ]);
      final cleanTrackId = trackId?.substring(0, min(trackId.length, 80));
      final rawDirection = raw['direction'];
      final cleanDirection = rawDirection is String
          ? rawDirection.substring(0, min(rawDirection.length, 40))
          : null;
      final rawCamera = raw['camera']?.toString() ?? '';
      final cleanCamera = rawCamera.substring(0, min(rawCamera.length, 80));
      final cameraEventId = _findCameraValue(raw, [
        'event_id',
        'eventid',
        'alarm_id',
        'alarmid',
        'uuid',
      ]);
      final cleanCameraEventId = cameraEventId?.substring(
        0,
        min(cameraEventId.length, 80),
      );
      Json? bbox;
      for (final key in [
        'bbox',
        'bounding_box',
        'boundingBox',
        'rect',
        'object_rect',
        'target_rect',
      ]) {
        if (raw[key] is Json) bbox = raw[key] as Json;
        if (raw[key] is List && (raw[key] as List).length >= 4) {
          final v = raw[key] as List;
          bbox = {'x': v[0], 'y': v[1], 'w': v[2], 'h': v[3]};
        }
      }
      final imageHash = cameraImageHash(_cameraEncodedImage(raw, input));
      final eventId = [
        cleanMac ?? cleanIp ?? source,
        parsedTime.toIso8601String(),
        cleanType,
        cleanCamera,
        cleanTrackId ?? '',
        cleanDirection ?? '',
        objectCount ?? '',
        cleanCameraEventId ?? '',
        imageHash,
      ].join('|');
      final typeLower = cleanType.toLowerCase();
      final category = typeLower.contains('line')
          ? 'Garis'
          : typeLower.contains('vehicle')
          ? 'Kendaraan'
          : typeLower.contains('people') || typeLower.contains('human')
          ? 'Orang'
          : typeLower.contains('intrusion')
          ? 'Intrusi'
          : 'Gerakan';
      final candidate = <String, dynamic>{
        'source': source,
        if (cleanDeviceName != null) 'deviceName': cleanDeviceName,
        if (cleanIp != null) 'deviceIp': cleanIp,
        if (cleanMac != null) 'deviceMac': cleanMac,
        'occurredAt': parsedTime.toIso8601String(),
        'eventType': cleanType,
        'category': category,
        if (cleanDirection != null) 'direction': cleanDirection,
        if (cleanTrackId != null) 'trackId': cleanTrackId,
        if (objectCount != null) 'objectCount': objectCount,
        if (imageHash.isNotEmpty) 'imageHash': imageHash,
        if (bbox != null) 'bbox': bbox,
        if (cleanCamera.isNotEmpty) 'cameraChannel': cleanCamera,
        if (cleanCameraEventId != null) 'cameraEventId': cleanCameraEventId,
        'id': eventId,
      };
      if (next.any((row) => isDuplicateCameraEvent(row, candidate))) {
        continue;
      }
      final imagePath = _saveCameraImage(eventId, raw, input);
      // A no-photo line event right after another crossing of the same
      // camera is folded into that visitor instead of inventing a new one.
      Json? nearby;
      if (imagePath == null && category == 'Garis') {
        for (final row in next.reversed) {
          final at = cameraOccurredAt(row);
          if (at == null) continue;
          if (parsedTime.difference(at).abs() > cameraActivityMergeWindow) {
            continue;
          }
          if (isCameraLineCrossing(row) &&
              cameraIdentity(row).toLowerCase() == source.toLowerCase()) {
            nearby = row;
            break;
          }
        }
      }
      final reidStatus = imagePath != null
          ? 'queued'
          : nearby != null
          ? 'merged_no_image'
          : 'no_image';
      final visitorKey =
          nearby?['visitorKey']?.toString() ??
          'visitor-${eventId.hashCode.abs()}';
      next.add({
        'id': eventId,
        if (cleanTrackId != null) 'trackId': cleanTrackId,
        if (imagePath != null) 'imagePath': imagePath,
        'source': source,
        if (cleanDeviceName != null) 'deviceName': cleanDeviceName,
        'category': category,
        'eventType': cleanType,
        'occurredAt': parsedTime.toIso8601String(),
        'receivedAt': receivedAt,
        if (cleanIp != null) 'deviceIp': cleanIp,
        if (cleanMac != null) 'deviceMac': cleanMac,
        if (objectCount != null) 'objectCount': objectCount,
        if (cleanDirection != null) 'direction': cleanDirection,
        if (imageHash.isNotEmpty) 'imageHash': imageHash,
        if (cleanCamera.isNotEmpty) 'cameraChannel': cleanCamera,
        if (cleanCameraEventId != null) 'cameraEventId': cleanCameraEventId,
        if (nearby?['visitorKey'] != null)
          'matchedVisitorKey': nearby!['visitorKey'],
        'visitorKey': visitorKey,
        'reidStatus': reidStatus,
        'imageQuality': {'status': imagePath == null ? 'no_image' : 'queued'},
        if (bbox != null) 'bbox': bbox,
        if (objectCount != null && objectCount > 1) 'isGroup': true,
      });
      inserted++;
    }
    if (inserted > 0) {
      var bounded = next;
      Json? nextSettings;
      if (next.length > cameraAlertRetentionLimit) {
        final dropped = next.length - cameraAlertRetentionLimit;
        bounded = next.sublist(dropped);
        final trimmedTotal =
            ((_settings['cameraAlertsTrimmedTotal'] as num?)?.toInt() ?? 0) +
            dropped;
        nextSettings = {
          ..._settings,
          'cameraAlertsTrimmedTotal': trimmedTotal,
          'cameraAlertsTrimmedBefore': bounded.first['occurredAt'],
        };
      }
      _commit(_tickets, cameraAlerts: bounded, settings: nextSettings);
      scheduleMicrotask(_processReidQueue);
    }
    return {'accepted': inserted};
  }

  DateTime? _parseVigiTime(String value) {
    final trimmed = value.trim();
    final hasZone = RegExp(
      r'(Z|[+-]\d\d:\d\d)$',
      caseSensitive: false,
    ).hasMatch(trimmed);
    final iso = DateTime.tryParse(
      hasZone ? trimmed : '${trimmed.replaceFirst(' ', 'T')}+07:00',
    );
    if (iso != null) return iso.isUtc ? iso : iso.toUtc();
    final compact = RegExp(
      r'^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})(\d{2})$',
    ).firstMatch(trimmed);
    if (compact == null) return null;
    final local = DateTime.tryParse(
      '${compact[1]}-${compact[2]}-${compact[3]}T${compact[4]}:${compact[5]}:${compact[6]}+07:00',
    );
    return local?.toUtc();
  }

  Future<void> _processReidQueue() async {
    if (_reidQueueRunning) return;
    _reidQueueRunning = true;
    try {
      while (true) {
        final index = _cameraAlerts.indexWhere(
          (row) => row['reidStatus'] == 'queued' && row['imagePath'] is String,
        );
        if (index < 0) break;
        final row = {..._cameraAlerts[index]};
        List<double>? fingerprint;
        List<double>? fingerprintV2;
        Json imageQuality = {'status': 'unreadable'};
        try {
          // One shared analysis path for VIGI people and Dahua
          // vehicles: crop from the shared-model detection box when
          // present, centre fallback only without a detection.
          final detection = parseSharedDetection(
            row['detection'] is Json ? row['detection'] as Json : null,
            sourceCamera: cameraIdentity(row),
            kind: (row['eventType']?.toString().toUpperCase() ?? '')
                    .contains('VEHICLE')
                ? 'vehicles'
                : 'people',
          );
          final cropBox = detection['cropBox'];
          if (cropBox is Json) row['bbox'] = cropBox;
          row['detectionStatus'] = detection['status'];
          row['detectedObjectCount'] = detection['count'];
          final profile = _appearanceProfile(
            File(row['imagePath'] as String).readAsBytesSync(),
            bbox: row['bbox'] is Json ? row['bbox'] as Json : null,
          );
          fingerprint = profile.fingerprint;
          fingerprintV2 = profile.fingerprintV2;
          imageQuality = profile.quality;
        } catch (_) {}
        final gate = cameraQualityGate(imageQuality);
        imageQuality = {
          ...imageQuality,
          'gate': gate.gate,
          'weight': gate.weight,
          'gateReason': gate.reason,
        };
        Json? bestMatch;
        var bestSimilarity = 0.0;
        var matchPhotoCount = 0;
        final parsedTime = DateTime.tryParse(
          row['occurredAt']?.toString() ?? '',
        );
        if (fingerprint != null && parsedTime != null) {
          final byVisitor = <String, List<(double, Json)>>{};
          for (final previous in _cameraAlerts) {
            // Only earlier people line-crossings; never area detections
            // and never events from the future relative to this row.
            if (!isReidCandidate(previous, row)) continue;
            // Prefer the HSV fingerprint; legacy rows compare on RGB.
            final appearance =
                fingerprintV2 != null &&
                    previous['appearanceFingerprintV2'] is List
                ? cosineSimilarity(
                    fingerprintV2,
                    previous['appearanceFingerprintV2'],
                  )
                : _fingerprintSimilarity(
                    fingerprint,
                    previous['appearanceFingerprint'],
                  );
            final previousAt = cameraOccurredAt(previous);
            final similarity = combinedReidScore(
              appearance: appearance,
              timeGap: previousAt == null
                  ? cameraReidWindow
                  : parsedTime.difference(previousAt).abs(),
              sameCamera:
                  cameraIdentity(previous).toLowerCase() ==
                  cameraIdentity(row).toLowerCase(),
              qualityWeight: gate.weight,
            );
            final key =
                previous['visitorKey']?.toString() ?? previous['id'].toString();
            (byVisitor[key] ??= []).add((similarity, previous));
          }
          for (final entries in byVisitor.values) {
            entries.sort((a, b) => b.$1.compareTo(a.$1));
            final top = entries.take(3).toList();
            final combined =
                top.first.$1 * 0.7 +
                (top.fold<double>(0, (sum, e) => sum + e.$1) / top.length) *
                    0.3;
            if (combined > bestSimilarity) {
              bestSimilarity = combined;
              bestMatch = top.first.$2;
              matchPhotoCount = top.length;
            }
          }
        }
        final thresholdOffset =
            (_settings['reidThresholdOffset'] as num?)?.toDouble() ?? 0;
        final sameThreshold = (0.92 + thresholdOffset)
            .clamp(0.80, 0.98)
            .toDouble();
        final uncertainThreshold = (sameThreshold - 0.10)
            .clamp(0.70, 0.95)
            .toDouble();
        row['reidStatus'] = fingerprint == null || gate.gate == 'reject'
            ? 'no_image'
            : bestSimilarity >= sameThreshold
            ? 'likely_same'
            : bestSimilarity >= uncertainThreshold || gate.gate == 'low'
            ? 'uncertain'
            : 'new';
        if (row['reidStatus'] == 'likely_same' &&
            bestMatch?['visitorKey'] != null) {
          row['visitorKey'] = bestMatch!['visitorKey'];
          row['matchedVisitorKey'] = bestMatch['visitorKey'];
        } else if (row['reidStatus'] == 'uncertain' &&
            bestMatch?['visitorKey'] != null) {
          // Uncertain still counts as the matched visitor (flagged
          // uncertain), never as an extra unique person; admin correction
          // 'different' can still split it back out.
          row['visitorKey'] = bestMatch!['visitorKey'];
          row['matchedVisitorKey'] = bestMatch['visitorKey'];
        }
        row['imageQuality'] = imageQuality;
        row['matchPhotoCount'] = matchPhotoCount;
        if (fingerprint != null) {
          row['reidSimilarity'] = double.parse(
            bestSimilarity.toStringAsFixed(4),
          );
          row['appearanceFingerprint'] = fingerprint;
          if (fingerprintV2 != null) {
            row['appearanceFingerprintV2'] = fingerprintV2;
          }
        }
        final rows = [..._cameraAlerts];
        final currentIndex = rows.indexWhere((item) => item['id'] == row['id']);
        if (currentIndex >= 0) {
          rows[currentIndex] = row;
          _commit(_tickets, cameraAlerts: rows);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    } finally {
      _reidQueueRunning = false;
    }
  }

  Json correctCameraReid(Json input, String actor) {
    final eventId = input['eventId']?.toString() ?? '';
    final decision = input['decision']?.toString() ?? '';
    if (eventId.isEmpty || !['same', 'different'].contains(decision)) {
      throw const ApiError(
        422,
        'invalid_reid_correction',
        'Koreksi tidak valid.',
      );
    }
    final rows = [..._cameraAlerts];
    final index = rows.indexWhere((row) => row['id'] == eventId);
    if (index < 0)
      throw const ApiError(
        404,
        'camera_event_not_found',
        'Event tidak ditemukan.',
      );
    final row = {...rows[index]};
    var offset = (_settings['reidThresholdOffset'] as num?)?.toDouble() ?? 0;
    var matched = false;
    if (decision == 'same') {
      row['reidStatus'] = 'likely_same';
      row['reidCorrected'] = 'same';
      if (row['matchedVisitorKey'] == null) {
        // Find the most similar, else nearest earlier, people crossing so
        // the correction really reduces the unique-visitor estimate.
        Json? best;
        var bestScore = -1.0;
        for (final previous in rows) {
          if (previous['id'] == eventId || !isCameraLineCrossing(previous)) {
            continue;
          }
          final type = previous['eventType']?.toString().toUpperCase() ?? '';
          if (type.contains('VEHICLE') || type.contains('CAR')) continue;
          final previousAt = cameraOccurredAt(previous);
          final rowAt = cameraOccurredAt(row);
          if (previousAt == null ||
              rowAt == null ||
              previousAt.isAfter(rowAt)) {
            continue;
          }
          var score = 0.0;
          if (row['appearanceFingerprint'] is List &&
              previous['appearanceFingerprint'] is List) {
            score = _fingerprintSimilarity(
              row['appearanceFingerprint'],
              previous['appearanceFingerprint'],
            );
          } else {
            score =
                1 -
                rowAt.difference(previousAt).inSeconds /
                    cameraReidWindow.inSeconds;
          }
          if (score > bestScore) {
            bestScore = score;
            best = previous;
          }
        }
        final bestKey =
            best?['visitorKey']?.toString() ?? best?['id']?.toString();
        if (bestKey != null && bestKey.isNotEmpty) {
          row['matchedVisitorKey'] = bestKey;
        }
      }
      if (row['matchedVisitorKey'] != null) {
        row['visitorKey'] = row['matchedVisitorKey'];
        matched = true;
      }
      offset = (offset - 0.01).clamp(-0.08, 0.08).toDouble();
    } else {
      row['reidStatus'] = 'new';
      row['reidCorrected'] = 'different';
      row.remove('matchedVisitorKey');
      row['visitorKey'] = 'visitor-${eventId.hashCode.abs()}-corrected';
      offset = (offset + 0.01).clamp(-0.08, 0.08).toDouble();
    }
    rows[index] = row;
    _commit(
      _tickets,
      cameraAlerts: rows,
      settings: {..._settings, 'reidThresholdOffset': offset},
    );
    return {
      'ok': true,
      'decision': decision,
      'matched': matched,
      'thresholdOffset': offset,
      'actor': actor,
    };
  }

  Json recordDahuaAlarm(Json input) {
    final source =
        (input['device_name'] ??
                input['deviceName'] ??
                input['source'] ??
                'Dahua')
            .toString()
            .trim();
    final rawTime =
        (input['dateTime'] ?? input['time'] ?? input['occurredAt'] ?? '')
            .toString();
    final parsed = rawTime.isEmpty
        ? DateTime.now().toUtc()
        : _parseVigiTime(rawTime);
    if (parsed == null) {
      throw const ApiError(
        422,
        'invalid_dahua_alarm',
        'Waktu alarm Dahua tidak valid.',
      );
    }
    var eventType =
        (input['event_type'] ??
                input['eventType'] ??
                input['code'] ??
                'Tripwire Vehicle')
            .toString();
    if (eventType.toLowerCase().contains('tripwire') ||
        eventType.toLowerCase().contains('vehicle')) {
      eventType = 'Line Crossing Vehicle';
    }
    final direction = (input['direction'] ?? input['Direction'] ?? '')
        .toString();
    final track = _findCameraValue(input, [
      'track_id',
      'trackid',
      'object_id',
      'obj_id',
      'target_id',
    ]);
    final event = <String, dynamic>{
      'event_type': eventType,
      'dateTime': parsed.toIso8601String(),
      if (direction.isNotEmpty) 'direction': direction,
      if (track != null) 'track_id': track,
      if (input['obj_num'] != null) 'obj_num': input['obj_num'],
      if (input['image'] != null) 'image': input['image'],
      if (input['snapshot'] != null) 'snapshot': input['snapshot'],
      if (input['bbox'] != null) 'bbox': input['bbox'],
    };
    return recordVigiAlarm({
      'device_name': source.isEmpty ? 'Dahua' : source,
      if (input['ip'] != null) 'ip': input['ip'],
      if (input['mac'] != null) 'mac': input['mac'],
      'event_list': [event],
    });
  }

  Json cameraSummary(
    String period, {
    String? fromDate,
    String? toDate,
    String? sourceFilter,
  }) {
    final (start, today) = _window(period, fromDate, toDate);
    final from = start.subtract(const Duration(hours: 7));
    final until = today.add(const Duration(days: 1, hours: -7));
    final cameraConfigs = ((_settings['cameraSources'] as List?) ?? const [])
        .whereType<Json>()
        .toList();
    Json? configFor(Json row) {
      final identity = cameraIdentity(row).toLowerCase();
      for (final config in cameraConfigs) {
        final configured = config['source']?.toString().toLowerCase();
        if (configured == identity ||
            configured == row['deviceName']?.toString().toLowerCase() ||
            configured == row['deviceIp']?.toString().toLowerCase() ||
            configured == row['deviceMac']?.toString().toLowerCase()) {
          return config;
        }
      }
      return null;
    }

    bool selected(Json row) =>
        sourceFilter == null ||
        sourceFilter.isEmpty ||
        cameraIdentity(row) == sourceFilter ||
        configFor(row)?['source'] == sourceFilter;
    bool isLineCrossing(Json row) => isCameraLineCrossing(row);

    String? metricFor(Json row) {
      if (isLineCrossing(row)) {
        final eventType =
            row['eventType']?.toString().trim().toUpperCase() ?? '';
        if (eventType.contains('PEOPLE') || eventType.contains('HUMAN')) {
          return 'people';
        }
        if (eventType.contains('VEHICLE') || eventType.contains('CAR')) {
          return 'vehicles';
        }
        final configuredRole = configFor(row)?['role'];
        if (configuredRole == 'people' || configuredRole == 'vehicles') {
          return configuredRole as String;
        }
        return null;
      }
      final metric = switch (row['category']) {
        'Orang' => 'people',
        'Kendaraan' => 'vehicles',
        _ => null,
      };
      if (metric == null) return null;
      final configuredRole = configFor(row)?['role'];
      if (configuredRole != null && configuredRole != metric) return null;
      return metric;
    }

    // No direction from the camera means unknown, never a guessed entry.
    String? directionFor(Json row) => cameraDirectionOf(row);
    int countFor(Json row) => cameraObjectCount(row);

    final alerts =
        _cameraAlerts.where(selected).where((row) {
          final at = DateTime.tryParse(row['occurredAt']?.toString() ?? '');
          return at != null && !at.isBefore(from) && at.isBefore(until);
        }).toList()..sort(
          (a, b) => DateTime.parse(
            b['occurredAt'] as String,
          ).compareTo(DateTime.parse(a['occurredAt'] as String)),
        );
    final todayFrom = today.subtract(const Duration(hours: 7));
    final todayUntil = today.add(const Duration(days: 1, hours: -7));
    final todayAlerts = _cameraAlerts.where(selected).where((row) {
      final at = DateTime.tryParse(row['occurredAt']?.toString() ?? '');
      return at != null && !at.isBefore(todayFrom) && at.isBefore(todayUntil);
    }).toList();

    final cameraCards = <Json>[];
    for (final config in cameraConfigs) {
      final identity = config['source'] as String;
      if (sourceFilter != null &&
          sourceFilter.isNotEmpty &&
          identity != sourceFilter) {
        continue;
      }
      final belonging = _cameraAlerts
          .where((row) => configFor(row) == config)
          .toList();
      final matchingToday = todayAlerts
          .where(
            (row) =>
                configFor(row) == config && metricFor(row) == config['role'],
          )
          .toList();
      final latest = belonging.isEmpty
          ? null
          : belonging.reduce(
              (a, b) =>
                  DateTime.parse(
                    a['receivedAt'] as String,
                  ).isAfter(DateTime.parse(b['receivedAt'] as String))
                  ? a
                  : b,
            );
      final nowLocal = DateTime.now().toUtc().add(const Duration(hours: 7));
      final open = config['activeFrom'] as int? ?? 6;
      final close = config['activeUntil'] as int? ?? 22;
      final operating = open <= close
          ? nowLocal.hour >= open && nowLocal.hour < close
          : nowLocal.hour >= open || nowLocal.hour < close;
      final latestReceived = latest == null
          ? null
          : DateTime.parse(latest['receivedAt'] as String);
      final stale =
          operating &&
          (latestReceived == null ||
              DateTime.now().toUtc().difference(latestReceived) >
                  const Duration(minutes: 30));
      cameraCards.add({
        ...config,
        'lastUpdate': latest?['receivedAt'],
        'status': !operating
            ? 'inactive'
            : stale
            ? 'stale'
            : 'active',
        'todayCount': countLineCrossings(
          matchingToday.where(isLineCrossing).toList(),
        ).counted,
        'todayLineCrossings': countLineCrossings(
          matchingToday.where(isLineCrossing).toList(),
        ).counted,
        'todayConfirmedIn': countLineCrossings(
          matchingToday.where(isLineCrossing).toList(),
        ).confirmedIn,
        'todayUnknownDirection': countLineCrossings(
          matchingToday.where(isLineCrossing).toList(),
        ).unknownDirection,
      });
    }

    final selectedEvents = alerts
        .where((row) => metricFor(row) != null)
        .toList();
    // One crossing that produced both an area and a line event is one
    // detected activity; raw rows stay untouched in the activity list.
    final activities = groupCameraActivities(selectedEvents, metricFor);
    int activityTotal(String metric) => activities
        .where((activity) => activity.metric == metric)
        .fold<int>(0, (sum, activity) => sum + activity.count);
    final peopleDetected = activityTotal('people');
    final vehiclesDetected = activityTotal('vehicles');
    List<Json> lineRows(String metric) => selectedEvents
        .where((row) => metricFor(row) == metric && isLineCrossing(row))
        .toList();
    final peopleLine = countLineCrossings(lineRows('people'));
    final vehicleLine = countLineCrossings(lineRows('vehicles'));
    // people/vehicles keep their old keys but now mean counted crossings
    // (confirmed in + unknown direction), same rule as the field test.
    final peopleDetections = peopleLine.counted;
    final vehicleDetections = vehicleLine.counted;
    final peopleInArea = selectedEvents
        .where(
          (row) =>
              metricFor(row) == 'people' &&
              !isLineCrossing(row) &&
              row['category'] == 'Orang',
        )
        .fold<int>(0, (sum, row) => sum + countFor(row));
    final vehiclesInArea = selectedEvents
        .where(
          (row) =>
              metricFor(row) == 'vehicles' &&
              !isLineCrossing(row) &&
              row['category'] == 'Kendaraan',
        )
        .fold<int>(0, (sum, row) => sum + countFor(row));
    final peopleOut = peopleLine.out;
    final vehiclesOut = vehicleLine.out;
    final unknownDirection =
        peopleLine.unknownDirection + vehicleLine.unknownDirection;
    // Unique estimate from crossings that are not confirmed exits.
    final peopleEntryEvents = lineRows(
      'people',
    ).where((row) => directionFor(row) != 'out').toList();
    final uniqueEstimate = uniquePeopleEstimate(peopleEntryEvents);
    final repeatPeople = peopleEntryEvents
        .where((row) => row['reidStatus'] == 'likely_same')
        .length;
    final uncertainPeople = peopleEntryEvents
        .where((row) => row['reidStatus'] == 'uncertain')
        .length;
    final reidCheckedPeople = peopleEntryEvents
        .where(
          (row) =>
              row['reidStatus'] != null &&
              row['reidStatus'] != 'no_image' &&
              row['reidStatus'] != 'queued',
        )
        .length;
    // Inside is only meaningful with explicit directions both ways.
    final insideAvailable =
        peopleLine.unknownDirection == 0 && peopleLine.confirmedIn > 0;
    final int? peopleInsideEstimate = insideAvailable
        ? max(0, peopleLine.confirmedIn - peopleOut)
        : null;
    final insideWarning = peopleOut > peopleLine.confirmedIn
        ? 'Keluar terkonfirmasi lebih banyak dari masuk terkonfirmasi; periksa arah garis atau event yang terlewat.'
        : peopleLine.unknownDirection > 0
        ? 'Arah sebagian lintasan tidak dikirim kamera, jadi jumlah masih di dalam belum bisa dihitung.'
        : null;
    final groupEvents = peopleEntryEvents
        .where((row) => (cameraObjectCountKnown(row) ?? 1) > 1)
        .length;
    final groupPeople = peopleEntryEvents
        .where((row) => (cameraObjectCountKnown(row) ?? 1) > 1)
        .fold<int>(0, (sum, row) => sum + countFor(row));
    final unknownObjectCountEvents = selectedEvents
        .where(cameraObjectCountIsEstimate)
        .length;
    final qualityWarnings = <String>{
      for (final row in alerts)
        if (row['imageQuality'] is Json &&
            (row['imageQuality'] as Json)['status'] != null &&
            (row['imageQuality'] as Json)['status'] != 'ok')
          (row['imageQuality'] as Json)['status'].toString(),
    }.toList();
    final paid = _tickets.where((row) {
      final at = DateTime.tryParse(
        (row['paidAt'] ?? row['createdAt'])?.toString() ?? '',
      );
      return at != null &&
          !at.isBefore(from) &&
          at.isBefore(until) &&
          _payStatus(row) == 'paid';
    }).toList();
    final peopleSold = paid
        .where((row) => row['category'] == null)
        .fold<int>(0, (total, row) => total + (row['quantity'] as int? ?? 0));
    final parkingSold = paid
        .where((row) => row['category'] != null)
        .fold<int>(0, (total, row) => total + (row['quantity'] as int? ?? 0));
    final admissionIncome = paid
        .where((row) => row['category'] == null)
        .fold<int>(0, (total, row) => total + (row['total'] as int? ?? 0));
    final parkingIncome = paid
        .where((row) => row['category'] != null)
        .fold<int>(0, (total, row) => total + (row['total'] as int? ?? 0));

    final bucketCount = period == 'today'
        ? 24
        : today.difference(start).inDays + 1;
    final trend = <Json>[];
    for (var index = 0; index < bucketCount; index++) {
      final localDay = start.add(Duration(days: period == 'today' ? 0 : index));
      final hour = period == 'today' ? index : null;
      final label = hour != null
          ? '${hour.toString().padLeft(2, '0')}:00'
          : localDay.toIso8601String().substring(0, 10);
      bool inBucket(dynamic raw) {
        if (raw is! String) return false;
        final local = DateTime.parse(raw).toUtc().add(const Duration(hours: 7));
        if (hour != null) {
          return local.year == today.year &&
              local.month == today.month &&
              local.day == today.day &&
              local.hour == hour;
        }
        return local.year == localDay.year &&
            local.month == localDay.month &&
            local.day == localDay.day;
      }

      final dayActivities = activities
          .where((activity) => inBucket(activity.representative['occurredAt']))
          .toList();
      final dayPaid = paid
          .where((row) => inBucket(row['paidAt'] ?? row['createdAt']))
          .toList();
      trend.add({
        'label': label,
        'people': dayActivities
            .where((activity) => activity.metric == 'people')
            .fold<int>(0, (sum, activity) => sum + activity.count),
        'vehicles': dayActivities
            .where((activity) => activity.metric == 'vehicles')
            .fold<int>(0, (sum, activity) => sum + activity.count),
        'tickets': dayPaid
            .where((row) => row['category'] == null)
            .fold<int>(0, (sum, row) => sum + (row['quantity'] as int? ?? 0)),
        'parking': dayPaid
            .where((row) => row['category'] != null)
            .fold<int>(0, (sum, row) => sum + (row['quantity'] as int? ?? 0)),
        'income': dayPaid.fold<int>(
          0,
          (sum, row) => sum + (row['total'] as int? ?? 0),
        ),
      });
    }
    final todayTrend = trend.where((row) => period == 'today').toList();
    final busiest =
        todayTrend.every(
          (row) => (row['people'] as int) + (row['vehicles'] as int) == 0,
        )
        ? null
        : todayTrend.fold<Json?>(
            null,
            (best, row) =>
                best == null ||
                    (row['people'] as int) + (row['vehicles'] as int) >
                        (best['people'] as int) + (best['vehicles'] as int)
                ? row
                : best,
          );
    // Lecturer scenarios use the latest field-test window only, never the
    // whole summary period.
    final testRuns = cameraTestRuns();
    final latestRun = testRuns.isEmpty ? null : testRuns.last;
    final runStart = latestRun == null
        ? null
        : DateTime.tryParse(latestRun['startedAt']?.toString() ?? '')?.toUtc();
    final runEnd = latestRun?['finishedAt'] == null
        ? DateTime.now().toUtc()
        : DateTime.tryParse(latestRun!['finishedAt'].toString())?.toUtc();
    bool inRunWindow(Json row) {
      if (runStart == null || runEnd == null) return false;
      final at = cameraOccurredAt(row);
      if (at == null || at.isBefore(runStart) || at.isAfter(runEnd)) {
        return false;
      }
      final source = latestRun?['source']?.toString().toLowerCase();
      return source == null ||
          cameraIdentity(row).toLowerCase() == source ||
          row['deviceName']?.toString().toLowerCase() == source ||
          row['deviceIp']?.toString().toLowerCase() == source ||
          row['deviceMac']?.toString().toLowerCase() == source;
    }

    final runRows = _cameraAlerts.where(inRunWindow).toList();
    final runPeopleLine = runRows
        .where((row) => metricFor(row) == 'people' && isLineCrossing(row))
        .toList();
    final runCounts = countLineCrossings(runPeopleLine);
    final runKnownCounts = runPeopleLine
        .map(cameraObjectCountKnown)
        .whereType<int>()
        .toList();
    final runMaxTogether = runKnownCounts.isEmpty
        ? null
        : runKnownCounts.reduce(max);
    final runAreaOnly = groupCameraActivities(runRows, metricFor)
        .where(
          (activity) =>
              activity.metric == 'people' &&
              !activity.rows.any(isCameraLineCrossing),
        )
        .length;
    final runUnique = uniquePeopleEstimate(
      runPeopleLine.where((row) => directionFor(row) != 'out').toList(),
    );
    Map<String, dynamic> scenario(
      String name,
      int? target,
      int? actual,
      String note,
    ) => {
      'name': name,
      'target': target,
      'actual': latestRun == null ? null : actual,
      'basis': latestRun == null
          ? 'Belum ada uji lapangan; mulai uji dulu.'
          : 'Jendela uji terakhir ${latestRun['startedAt']} sampai '
                '${latestRun['finishedAt'] ?? 'sekarang'}.',
      'note': note,
    };
    final testScenarios = [
      scenario(
        '10 orang satu per satu',
        10,
        runCounts.counted,
        runCounts.unknownDirection > 0
            ? 'Termasuk ${runCounts.unknownDirection} lintasan tanpa arah dari kamera.'
            : 'Semua lintasan berarah eksplisit.',
      ),
      scenario(
        '2 orang bersamaan',
        2,
        runMaxTogether,
        runMaxTogether == null
            ? 'Kamera tidak mengirim obj_num, jadi jumlah bersamaan belum bisa dibuktikan.'
            : 'Dari obj_num terbesar dalam jendela uji.',
      ),
      scenario(
        'Orang diam belum melewati garis',
        0,
        runAreaOnly,
        'Aktivitas area tanpa lintasan garis dalam jendela uji.',
      ),
      scenario(
        'Orang sama keluar-masuk',
        1,
        runUnique,
        'Pengunjung unik perkiraan dalam jendela uji.',
      ),
      scenario(
        'Batas maksimal bersamaan',
        null,
        runMaxTogether,
        runMaxTogether == null
            ? 'Perlu obj_num dari kamera atau hitungan manual pendamping.'
            : 'Obj_num terbesar dalam jendela uji.',
      ),
    ];
    final trimmedTotal =
        (_settings['cameraAlertsTrimmedTotal'] as num?)?.toInt() ?? 0;
    final trimmedBefore = _settings['cameraAlertsTrimmedBefore']?.toString();
    final periodMayBeTruncated =
        trimmedBefore != null &&
        DateTime.tryParse(trimmedBefore) != null &&
        from.isBefore(DateTime.parse(trimmedBefore));
    final dataWarnings = <String>[
      if (unknownDirection > 0)
        'Kamera tidak mengirim arah pada $unknownDirection objek lintasan; angka lintasan bukan bukti semua masuk.',
      if (unknownObjectCountEvents > 0)
        'Kamera tidak mengirim obj_num pada $unknownObjectCountEvents event; jumlah objek adalah perkiraan minimal satu per event.',
      if (periodMayBeTruncated)
        'Riwayat lama sudah terpotong oleh batas simpan; ringkasan periode ini bisa tidak lengkap.',
      if (alerts.length > cameraAlertsReturnedLimit)
        'Daftar aktivitas menampilkan $cameraAlertsReturnedLimit terbaru dari ${alerts.length} event periode ini.',
      'Pengunjung unik adalah perkiraan hasil mesin pembeda penampilan; angkanya bisa berubah mundur bila penggabungan orang yang sama baru ditemukan, jadi bukan angka pasti.',
      if (peopleEntryEvents.any(
        (row) =>
            row['reidStatus'] == 'queued' || row['reidStatus'] == 'no_image',
      ))
        'Sebagian deteksi masih menunggu mesin pembeda atau tanpa foto; deteksi itu belum dihitung sebagai pengunjung unik baru.',
    ];
    final sourceGroups = <(String, String, String), List<Json>>{};
    for (final row in selectedEvents) {
      if (!isLineCrossing(row)) continue;
      final metric = metricFor(row)!;
      final key = (cameraIdentity(row), metric, directionFor(row) ?? 'unknown');
      (sourceGroups[key] ??= []).add(row);
    }
    return {
      'from': start.toIso8601String().substring(0, 10),
      'to': today.toIso8601String().substring(0, 10),
      'sources': [
        for (final entry in sourceGroups.entries)
          {
            'source': entry.key.$1,
            'name': configFor(entry.value.first)?['name'] ?? entry.key.$1,
            'location': configFor(entry.value.first)?['location'] ?? '',
            'role': entry.key.$2,
            'metric': entry.key.$2,
            'direction': entry.key.$3,
            'total': entry.value.fold<int>(
              0,
              (sum, row) => sum + countFor(row),
            ),
            'lastCountedAt': entry.value
                .map((row) => row['occurredAt'] as String)
                .reduce(
                  (a, b) =>
                      DateTime.parse(a).isAfter(DateTime.parse(b)) ? a : b,
                ),
            'receivedAt': entry.value
                .map((row) => row['receivedAt'] as String)
                .reduce(
                  (a, b) =>
                      DateTime.parse(a).isAfter(DateTime.parse(b)) ? a : b,
                ),
          },
      ],
      'cameras': cameraCards,
      // One row per person/visit after the appearance discriminator;
      // raw events stay in 'alerts' and in each group's eventIds.
      'visitorActivities': [
        for (final group in groupVisitorActivities(
          selectedEvents,
          metricFor,
        ).take(50))
          {
            'visitorKey': group.visitorKey,
            'metric': group.metric,
            'personStatus': group.personStatus,
            'detectionCount': group.detectionCount,
            'lineCrossingCount': group.lineCrossingCount,
            'pendingCount': group.pendingCount,
            'firstOccurredAt': group.firstAt?.toIso8601String(),
            'lastOccurredAt': group.lastAt?.toIso8601String(),
            'eventIds': [for (final row in group.rows) row['id']],
            'events': [
              for (final row in group.rows)
                {
                  'id': row['id'],
                  'category': row['category'],
                  'eventType': row['eventType'],
                  'occurredAt': row['occurredAt'],
                  'direction': row['direction'],
                  'reidStatus': row['reidStatus'],
                  'hasImage': row['imagePath'] is String,
                },
            ],
            'representative': {
              for (final entry in group.representative.entries)
                if (entry.key != 'imagePath' &&
                    entry.key != 'appearanceFingerprint' &&
                    entry.key != 'appearanceFingerprintV2')
                  entry.key: entry.value,
              'hasImage': group.representative['imagePath'] is String,
              'cameraName':
                  configFor(group.representative)?['name'] ??
                  cameraIdentity(group.representative),
              'role': configFor(group.representative)?['role'],
            },
          },
      ],
      'alerts': [
        for (final row in alerts.take(cameraAlertsReturnedLimit))
          {
            for (final entry in row.entries)
              if (entry.key != 'imagePath' &&
                  entry.key != 'appearanceFingerprint' &&
                    entry.key != 'appearanceFingerprintV2')
                entry.key: entry.value,
            'hasImage': row['imagePath'] is String,
            'cameraName': configFor(row)?['name'] ?? cameraIdentity(row),
            'role': configFor(row)?['role'],
          },
      ],
      'totals': {
        'people': peopleDetections,
        'peopleDetected': peopleDetected,
        'uniquePeopleEstimate': uniqueEstimate,
        'repeatPeople': repeatPeople,
        'uncertainPeople': uncertainPeople,
        'reidCheckedPeople': reidCheckedPeople,
        'reidQueuedPeople': peopleEntryEvents
            .where((row) => row['reidStatus'] == 'queued')
            .length,
        'peopleInsideEstimate': peopleInsideEstimate,
        'insideWarning': insideWarning,
        'groupEvents': groupEvents,
        'groupPeople': groupPeople,
        'qualityWarnings': qualityWarnings,
        'vehicles': vehicleDetections,
        'vehiclesDetected': vehiclesDetected,
        'peopleInArea': peopleInArea,
        'vehiclesInArea': vehiclesInArea,
        'peopleOut': peopleOut,
        'vehiclesOut': vehiclesOut,
        'unknownDirection': unknownDirection,
        'peopleLineCrossings': peopleDetections,
        'peopleConfirmedIn': peopleLine.confirmedIn,
        'peopleUnknownDirection': peopleLine.unknownDirection,
        'vehiclesLineCrossings': vehicleDetections,
        'vehiclesConfirmedIn': vehicleLine.confirmedIn,
        'vehiclesUnknownDirection': vehicleLine.unknownDirection,
        'peopleInsideAvailable': insideAvailable,
        'unknownObjectCountEvents': unknownObjectCountEvents,
        'countIsEstimate': unknownObjectCountEvents > 0 || unknownDirection > 0,
        'peopleLabel': peopleLine.unknownDirection > 0
            ? 'Lintasan garis terdeteksi'
            : 'Orang masuk terkonfirmasi',
        'sharedModelStatus': selectedEvents.any(
              (row) => row['detectionStatus'] == 'ok',
            )
            ? 'ok'
            : 'model_unavailable',
        'directionEstimate': _directionEstimateSummary(selectedEvents),
        'tickets': peopleSold,
        'parkingTickets': parkingSold,
        'admissionIncome': admissionIncome,
        'parkingIncome': parkingIncome,
        'income': admissionIncome + parkingIncome,
      },
      'calibration': calibrateThresholds([
        for (final pair
            in (_settings['cameraLabelledPairs'] as List? ?? const []))
          if (pair is Json && pair['similarity'] is num)
            LabelledPair(
              (pair['similarity'] as num).toDouble(),
              pair['samePerson'] == true,
            ),
      ]),
      'testRuns': (_settings['cameraTestRuns'] as List? ?? const [])
          .whereType<Json>()
          .toList(),
      'testScenarios': testScenarios,
      'dataQuality': {
        'retainedAlerts': _cameraAlerts.length,
        'retentionLimit': cameraAlertRetentionLimit,
        'trimmedTotal': trimmedTotal,
        'trimmedBefore': trimmedBefore,
        'periodMayBeTruncated': periodMayBeTruncated,
        'alertsInPeriod': alerts.length,
        'alertsReturned': min(alerts.length, cameraAlertsReturnedLimit),
        'alertsTruncated': alerts.length > cameraAlertsReturnedLimit,
        'warnings': dataWarnings,
      },
      'comparison': {
        'peopleDifference': peopleDetections - peopleSold,
        'peopleRatio': peopleSold == 0 ? null : peopleDetections / peopleSold,
        'vehicleDifference': vehicleDetections - parkingSold,
        'vehicleRatio': parkingSold == 0
            ? null
            : vehicleDetections / parkingSold,
      },
      'trend': trend,
      'busiest': busiest,
    };
  }

  /// Records one labelled field-test pair for threshold calibration.
  Json recordCameraLabelledPair(Json input, String actor) {
    final similarity = (input['similarity'] as num?)?.toDouble();
    if (similarity == null || similarity < 0 || similarity > 1) {
      throw const ApiError(422, 'invalid_label', 'Label tidak valid.');
    }
    final pairs = [
      ...((_settings['cameraLabelledPairs'] as List? ?? const [])
          .whereType<Json>()),
      {
        'similarity': similarity,
        'samePerson': input['samePerson'] == true,
        'scenario': input['scenario']?.toString() ?? '',
        'actor': actor,
        'recordedAt': DateTime.now().toUtc().toIso8601String(),
      },
    ];
    _commit(
      _tickets,
      settings: {..._settings, 'cameraLabelledPairs': pairs},
    );
    return {
      'ok': true,
      'calibration': calibrateThresholds([
        for (final pair in pairs)
          LabelledPair(
            (pair['similarity'] as num).toDouble(),
            pair['samePerson'] == true,
          ),
      ]),
    };
  }

  Future<void> close() async {
    _lock.closeSync();
    await _persistence?.close();
  }
}

({List<double>? fingerprint, List<double>? fingerprintV2, Json quality}) _appearanceProfile(
  List<int> bytes, {
  Json? bbox,
}) {
  try {
    final decoded = img.decodeImage(Uint8List.fromList(bytes));
    if (decoded == null || decoded.width < 32 || decoded.height < 32)
      return (
        fingerprint: null,
        fingerprintV2: null,
        quality: {
          'status': 'too_small',
          'width': decoded?.width ?? 0,
          'height': decoded?.height ?? 0,
        },
      );
    // Alarm snapshots usually place the detected person near the centre.
    // Use the central body region and ignore the outer background.
    double normCoord(Object? v, double fallback) {
      final n = v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '');
      if (n == null) return fallback;
      return n > 1
          ? (n / 1000).clamp(0, 1).toDouble()
          : n.clamp(0, 1).toDouble();
    }

    final hasBox = bbox != null && bbox.isNotEmpty;
    final bx = normCoord(bbox?['x'] ?? bbox?['left'], 0.32);
    final by = normCoord(bbox?['y'] ?? bbox?['top'], 0.12);
    final bw = normCoord(bbox?['w'] ?? bbox?['width'], 0.36);
    final bh = normCoord(bbox?['h'] ?? bbox?['height'], 0.82);
    final x0 = (decoded.width * (hasBox ? bx : 0.32)).floor().clamp(
      0,
      decoded.width - 1,
    );
    final x1 = (decoded.width * (hasBox ? bx + bw : 0.68)).ceil().clamp(
      x0 + 1,
      decoded.width,
    );
    final y0 = (decoded.height * (hasBox ? by : 0.12)).floor().clamp(
      0,
      decoded.height - 1,
    );
    final y1 = (decoded.height * (hasBox ? by + bh : 0.94)).ceil().clamp(
      y0 + 1,
      decoded.height,
    );
    // Three horizontal body bands, each with a 4x4x4 RGB histogram.
    final vector = List<double>.filled(3 * 64, 0);
    final hsvVector = List<double>.filled(hsvFingerprintLength, 0);
    var samples = 0;
    var brightness = 0.0;
    for (var y = y0; y < y1; y += 3) {
      final band = min(2, ((y - y0) * 3 / max(1, y1 - y0)).floor());
      for (var x = x0; x < x1; x += 3) {
        final pixel = decoded.getPixel(x, y);
        final r = min(3, (pixel.r.toInt() * 4) ~/ 256);
        final g = min(3, (pixel.g.toInt() * 4) ~/ 256);
        final b = min(3, (pixel.b.toInt() * 4) ~/ 256);
        vector[band * 64 + r * 16 + g * 4 + b] += 1;
        // Shared-path HSV fingerprint: same crop for VIGI people and
        // Dahua vehicles, more tolerant of lighting than raw RGB.
        hsvVector[band * 54 +
            hsvBin(pixel.r, pixel.g, pixel.b)] += 1;
        brightness += (pixel.r + pixel.g + pixel.b) / 3;
        samples++;
      }
    }
    if (samples < 100)
      return (
        fingerprint: null,
        fingerprintV2: null,
        quality: {
          'status': 'too_small',
          'width': decoded.width,
          'height': decoded.height,
        },
      );
    final norm = sqrt(vector.fold<double>(0, (sum, v) => sum + v * v));
    final hsvNorm = sqrt(
      hsvVector.fold<double>(0, (sum, v) => sum + v * v),
    );
    if (norm == 0)
      return (
        fingerprint: null,
        fingerprintV2: null,
        quality: {
          'status': 'blank',
          'width': decoded.width,
          'height': decoded.height,
        },
      );
    final avgBrightness = brightness / samples;
    final personWidthRatio = (x1 - x0) / decoded.width;
    return (
      fingerprint: [
        for (final v in vector) double.parse((v / norm).toStringAsFixed(6)),
      ],
      fingerprintV2: hsvNorm == 0
          ? null
          : [
              for (final v in hsvVector)
                double.parse((v / hsvNorm).toStringAsFixed(6)),
            ],
      quality: {
        'status': avgBrightness < 35
            ? 'too_dark'
            : avgBrightness > 225
            ? 'too_bright'
            : personWidthRatio < 0.08
            ? 'person_too_small'
            : 'ok',
        'brightness': double.parse(avgBrightness.toStringAsFixed(1)),
        'width': decoded.width,
        'height': decoded.height,
        'personWidthRatio': double.parse(personWidthRatio.toStringAsFixed(3)),
        'usedBoundingBox': hasBox,
        'cropSource': hasBox ? 'detection_box' : 'centre_fallback',
      },
    );
  } catch (_) {
    return (fingerprint: null, fingerprintV2: null, quality: {'status': 'unreadable'});
  }
}

double _fingerprintSimilarity(Object? a, Object? b) {
  if (a is! List || b is! List || a.length != b.length || a.isEmpty) return 0;
  var dot = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += (a[i] as num).toDouble() * (b[i] as num).toDouble();
  }
  return dot.clamp(0, 1).toDouble();
}


/// Direction estimates from ordered bbox centres per visitor/track.
/// Sparse alarm photos: estimate only, never confirmed in/out.
Json _directionEstimateSummary(List<Json> rows) {
  final byKey = <String, List<Json>>{};
  for (final row in rows) {
    if (bboxCentre(row) == null) continue;
    final key =
        effectiveVisitorKey(row) ??
        row['trackId']?.toString() ??
        row['id']?.toString() ??
        '';
    if (key.isEmpty) continue;
    (byKey[key] ??= []).add(row);
  }
  var estimatedIn = 0, estimatedOut = 0, unknown = 0;
  for (final group in byKey.values) {
    group.sort((a, b) {
      final at = cameraOccurredAt(a);
      final bt = cameraOccurredAt(b);
      if (at == null || bt == null) return 0;
      return at.compareTo(bt);
    });
    final estimate = estimateDirectionFromPositions([
      for (final row in group) bboxCentre(row)!,
    ]);
    switch (estimate.direction) {
      case 'in':
        estimatedIn++;
      case 'out':
        estimatedOut++;
      default:
        unknown++;
    }
  }
  return {
    'estimatedIn': estimatedIn,
    'estimatedOut': estimatedOut,
    'unknown': unknown,
    'basis': 'Perkiraan urutan posisi foto alarm; bukan arah kamera.',
  };
}
