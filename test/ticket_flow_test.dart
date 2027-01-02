import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../server/main.dart' show Service;
import '../server/store.dart';

void main() {
  late _Harness app;

  setUp(() async {
    app = await _Harness.start();
  });

  tearDown(() async => app.close());

  test(
    'akun Loket dapat dibuat, kata sandi direset, dan sesi lama dicabut',
    () async {
      final owner = await app.login('owner', 'owner-test-password-2027');
      final create = await app.post('/api/admin/users', {
        'user': 'kasirbaru',
        'display': 'Kasir Baru',
        'role': 'loket',
        'station': 'Loket Utama',
        'active': true,
        'newAccount': true,
        'password': 'password-awal-kasir-2027',
      }, owner);
      expect(create.statusCode, 200);
      expect(jsonDecode(create.body), isNot(contains('passwordHash')));
      expect(jsonDecode(create.body), isNot(contains('salt')));

      final newSession = await app.login(
        'kasirbaru',
        'password-awal-kasir-2027',
      );
      expect(newSession.statusCode, 200);
      final listed = await app.get('/api/admin/users', owner);
      final publicUsers = jsonDecode(listed.body) as List;
      final publicAccount = publicUsers.singleWhere(
        (row) => row['user'] == 'kasirbaru',
      );
      expect(publicAccount, isNot(contains('passwordHash')));
      expect(publicAccount, isNot(contains('salt')));

      final reset = await app.post('/api/admin/users', {
        'user': 'kasirbaru',
        'display': 'Kasir Baru',
        'role': 'loket',
        'station': 'Loket Utama',
        'active': true,
        'password': 'password-reset-kasir-2027',
      }, owner);
      expect(reset.statusCode, 200);
      expect(
        (await app.get('/api/shifts/current', newSession)).statusCode,
        401,
      );
      expect(
        (await app.login('kasirbaru', 'password-awal-kasir-2027')).statusCode,
        401,
      );
      expect(
        (await app.login('kasirbaru', 'password-reset-kasir-2027')).statusCode,
        200,
      );
    },
  );

  test(
    'API menolak fungsi lintas peran dan tidak membuka riwayat tanpa shift',
    () async {
      final owner = await app.login('owner', 'owner-test-password-2027');
      final loket = await app.login('loket', 'loket-test-password-2027');
      final pintu = await app.login('pintu', 'pintu-test-password-2027');

      expect((await app.get('/api/admin/users', loket)).statusCode, 403);
      expect(
        (await app.get('/api/summary?period=today', loket)).statusCode,
        403,
      );
      expect((await app.post('/api/sales', const {}, pintu)).statusCode, 403);
      expect(
        (await app.post('/api/tickets/admit', const {}, loket)).statusCode,
        403,
      );
      expect((await app.get('/api/scans', loket)).statusCode, 403);
      expect((await app.get('/api/history', loket)).statusCode, 403);
      expect((await app.get('/api/shifts/alerts', pintu)).statusCode, 403);
      expect((await app.get('/api/camera/summary', pintu)).statusCode, 403);
      expect((await app.get('/api/camera/tests', loket)).statusCode, 403);
      expect((await app.get('/api/camera/tests', pintu)).statusCode, 403);
      expect(
        (await app.post('/api/settings', const {}, loket)).statusCode,
        403,
      );
      expect((await app.get('/api/admin/users', owner)).statusCode, 200);
    },
  );

  test(
    'jadwal shift aktif dipakai saat buka, mencegah shift ganda, dan muncul di laporan',
    () async {
      final owner = await app.login('owner', 'owner-test-password-2027');
      final loket = await app.login('loket', 'loket-test-password-2027');
      final settingsResponse = await app.get('/api/settings', owner);
      final settings =
          jsonDecode(settingsResponse.body) as Map<String, dynamic>;
      final nowWib = DateTime.now().toUtc().add(const Duration(hours: 7));
      String clock(int minute) {
        final normalized = (minute + 1440) % 1440;
        return '${(normalized ~/ 60).toString().padLeft(2, '0')}:${(normalized % 60).toString().padLeft(2, '0')}';
      }

      settings['shiftSchedules'] = [
        {
          'id': 'jadwal-pagi-2027',
          'name': 'Pagi',
          'startTime': clock(nowWib.hour * 60 + nowWib.minute - 60),
          'endTime': clock(nowWib.hour * 60 + nowWib.minute + 60),
          'days': [1, 2, 3, 4, 5, 6, 7],
          'stations': ['Loket Utama'],
          'users': ['loket'],
          'active': true,
        },
      ];
      final saved = await app.post('/api/settings', settings, owner);
      expect(saved.statusCode, 200, reason: saved.body);
      final savedData = jsonDecode(saved.body) as Map<String, dynamic>;
      final activeSchedule = (savedData['shiftSchedules'] as List).single;
      final conflict = await app.post('/api/settings', {
        ...savedData,
        'shiftSchedules': [
          activeSchedule,
          {
            ...activeSchedule,
            'id': 'jadwal-duplikat-2027',
            'name': 'Pagi duplikat',
          },
        ],
      }, owner);
      expect(conflict.statusCode, 409);
      expect(conflict.body, contains('shift_schedule_conflict'));

      final opened = await app.post('/api/shifts/open', {
        'requestId': 'open-shift-request-2027',
        'openingCash': 200000,
      }, loket);
      expect(opened.statusCode, 200, reason: opened.body);
      expect(jsonDecode(opened.body)['scheduleName'], 'Pagi');

      final deactivateStation = await app.post('/api/settings', {
        ...jsonDecode((await app.get('/api/settings', owner)).body),
        'shiftSchedules': [],
        'stations': [
          {'name': 'Loket Utama', 'kind': 'loket', 'active': false},
          {'name': 'Loket Cadangan', 'kind': 'loket', 'active': true},
          {'name': 'Pintu Utama', 'kind': 'validasi', 'active': true},
        ],
      }, owner);
      expect(deactivateStation.statusCode, 409);
      expect(deactivateStation.body, contains('station_has_open_shift'));

      final secondLogin = await app.login('loket', 'loket-test-password-2027');
      final duplicate = await app.post('/api/shifts/open', {
        'requestId': 'another-open-request-2027',
        'openingCash': 200000,
      }, secondLogin);
      expect(duplicate.statusCode, 409);

      final closed = await app.post('/api/shifts/close', {
        'requestId': 'close-shift-request-2027',
        'closingCash': 200000,
      }, loket);
      expect(closed.statusCode, 200, reason: closed.body);
      expect(jsonDecode(closed.body)['scheduleName'], 'Pagi');
      final day = nowWib.toIso8601String().substring(0, 10);
      final reports = await app.get(
        '/api/shifts/reports?from=$day&to=$day',
        owner,
      );
      expect(reports.statusCode, 200, reason: reports.body);
      expect(reports.body, contains('Pagi'));
    },
  );

  test(
    'transaksi tunai tercatat di shift, lalu tiket validasi hanya sekali',
    () async {
      final loket = await app.login('loket', 'loket-test-password-2027');
      final pintu = await app.login('pintu', 'pintu-test-password-2027');
      final opened = await app.post('/api/shifts/open', {
        'requestId': 'open-ticket-flow-2027',
        'openingCash': 200000,
      }, loket);
      expect(opened.statusCode, 200, reason: opened.body);
      final owner = await app.login('owner', 'owner-test-password-2027');
      final accountChange = await app.post('/api/admin/users', {
        'user': 'loket',
        'display': 'loket',
        'role': 'validasi',
        'station': 'Pintu Utama',
        'active': true,
      }, owner);
      expect(accountChange.statusCode, 409);
      expect(accountChange.body, contains('account_has_open_shift'));

      final sale = await app.post('/api/sales/cart', {
        'orderId': 'order-ticket-flow-2027',
        'method': 'tunai',
        'lines': [
          {'category': null, 'quantity': 2, 'quote': 10000},
        ],
        'received': 20000,
      }, loket);
      expect(sale.statusCode, 200, reason: sale.body);
      final ticket = (jsonDecode(sale.body)['tickets'] as List).single;
      expect(ticket['paymentStatus'], 'paid');
      expect(ticket['shiftId'], jsonDecode(opened.body)['id']);
      final token = ticket['token'] as String;

      final checked = await app.post('/api/tickets/check', {
        'token': token,
      }, pintu);
      expect(checked.statusCode, 200, reason: checked.body);
      final admitted = await app.post('/api/tickets/admit', {
        'token': token,
        'requestId': 'admit-ticket-flow-2027',
        'allPresent': true,
      }, pintu);
      expect(admitted.statusCode, 200, reason: admitted.body);
      final repeated = await app.post('/api/tickets/admit', {
        'token': token,
        'requestId': 'second-admission-flow-2027',
        'allPresent': true,
      }, pintu);
      expect(repeated.statusCode, 409);
      final receipt = await app.get(
        '/api/sales/receipt?number=${ticket['number']}',
        loket,
      );
      expect(receipt.statusCode, 200, reason: receipt.body);
      final print = await app.post('/api/sales/print', {
        'number': ticket['number'],
        'result': 'sent',
        'requestKey': 'print-ticket-flow-2027',
      }, loket);
      expect(print.statusCode, 200, reason: print.body);
      expect(jsonDecode(print.body)['printCount'], 1);
      final retryPrint = await app.post('/api/sales/print', {
        'number': ticket['number'],
        'result': 'sent',
        'requestKey': 'print-ticket-flow-2027',
      }, loket);
      expect(jsonDecode(retryPrint.body)['printCount'], 1);

      final summary = await app.get('/api/summary?period=today', owner);
      expect(summary.statusCode, 200, reason: summary.body);
      final totals = jsonDecode(summary.body) as Map<String, dynamic>;
      expect(totals['income'], 20000);
      expect(totals['peopleSold'], 2);
      final filtered = await app.get(
        '/api/summary?period=today&method=tunai&station=Loket%20Utama&cashier=loket',
        owner,
      );
      expect(filtered.statusCode, 200, reason: filtered.body);
      expect((jsonDecode(filtered.body) as Map)['income'], 20000);

      final closed = await app.post('/api/shifts/close', {
        'requestId': 'close-ticket-flow-2027',
        'closingCash': 220000,
      }, loket);
      expect(closed.statusCode, 200, reason: closed.body);
      expect(jsonDecode(closed.body)['expectedClosingCash'], 220000);
      expect(jsonDecode(closed.body)['closingVariance'], 0);
      final correction = await app.post('/api/admin/correction', {
        'number': ticket['number'],
        'reason': 'Penyesuaian catatan jumlah pengunjung',
      }, owner);
      expect(correction.statusCode, 200, reason: correction.body);
      expect((await app.get('/api/corrections', owner)).statusCode, 200);
      expect((await app.get('/api/corrections', pintu)).statusCode, 403);
    },
  );

  test('transfer menyimpan foto bukti dan menunggu verifikasi Owner', () async {
    final owner = await app.login('owner', 'owner-test-password-2027');
    final loket = await app.login('loket', 'loket-test-password-2027');
    await app.post('/api/shifts/open', {
      'requestId': 'open-transfer-flow-2027',
      'openingCash': 200000,
    }, loket);
    final settings = jsonDecode((await app.get('/api/settings', owner)).body);
    final configured = await app.post('/api/settings', {
      ...settings,
      'transferAccounts': [
        {
          'id': 'rek-bca-test-2027',
          'bank': 'BCA',
          'number': '1234567890',
          'name': 'Wisata Pantai',
          'active': true,
        },
      ],
    }, owner);
    expect(configured.statusCode, 200, reason: configured.body);
    final proof = base64Encode([0xff, 0xd8, ...List<int>.filled(120, 7)]);
    final sale = await app.post('/api/sales/cart', {
      'orderId': 'order-transfer-flow-2027',
      'method': 'transfer',
      'reference': 'TRF-TEST-2027',
      'transferAccountId': 'rek-bca-test-2027',
      'proofImage': proof,
      'lines': [
        {'category': null, 'quantity': 1, 'quote': 10000},
      ],
    }, loket);
    expect(sale.statusCode, 200, reason: sale.body);
    final pending = (jsonDecode(sale.body)['tickets'] as List).single;
    expect(pending['paymentStatus'], 'pending');
    expect(pending['token'], isNull);

    final verified = await app.post('/api/payments/verify', {
      'number': pending['number'],
      'evidence': 'Mutasi bank cocok dengan nominal dan referensi',
    }, owner);
    expect(verified.statusCode, 200, reason: verified.body);
    expect(jsonDecode(verified.body)['paymentStatus'], 'paid');
    expect(jsonDecode(verified.body)['token'], isNull);
    final proofResult = await app.get(
      '/api/payments/proof?number=${pending['number']}',
      owner,
    );
    expect(proofResult.statusCode, 200, reason: proofResult.body);
    expect(jsonDecode(proofResult.body)['image'], isNotEmpty);

    final failed = await app.post('/api/sales/cart', {
      'orderId': 'order-transfer-failed-2027',
      'method': 'transfer',
      'reference': 'TRF-FAILED-2027',
      'transferAccountId': 'rek-bca-test-2027',
      'proofImage': proof,
      'lines': [
        {'category': null, 'quantity': 1, 'quote': 10000},
      ],
    }, loket);
    expect(failed.statusCode, 200, reason: failed.body);
    final failedTicket = (jsonDecode(failed.body)['tickets'] as List).single;
    final markedFailed = await app.post('/api/payments/status', {
      'number': failedTicket['number'],
      'action': 'failed',
      'reason': 'Dana tidak cocok di mutasi bank',
    }, owner);
    expect(markedFailed.statusCode, 200, reason: markedFailed.body);
    expect(jsonDecode(markedFailed.body)['paymentStatus'], 'failed');
    final verifyFailed = await app.post('/api/payments/verify', {
      'number': failedTicket['number'],
      'evidence': 'Coba verifikasi setelah gagal',
    }, owner);
    expect(verifyFailed.statusCode, 409);
  });

  test('kategori yang sudah ada di transaksi tidak bisa dihapus', () async {
    final owner = await app.login('owner', 'owner-test-password-2027');
    final loket = await app.login('loket', 'loket-test-password-2027');
    await app.post('/api/shifts/open', {
      'requestId': 'open-parking-flow-2027',
      'openingCash': 200000,
    }, loket);
    final create = await app.post('/api/settings', {
      ...jsonDecode((await app.get('/api/settings', owner)).body),
      'parkingRates': [
        {'name': 'Motor', 'price': 2000, 'active': true},
      ],
    }, owner);
    expect(create.statusCode, 200, reason: create.body);
    final sale = await app.post('/api/sales/cart', {
      'orderId': 'order-parking-flow-2027',
      'method': 'tunai',
      'lines': [
        {'category': 'Motor', 'quantity': 1, 'quote': 2000},
      ],
      'received': 2000,
    }, loket);
    expect(sale.statusCode, 200, reason: sale.body);
    final oldTicket = (jsonDecode(sale.body)['tickets'] as List).single;
    expect(oldTicket['total'], 2000);
    final changedRate = await app.post('/api/settings', {
      ...jsonDecode((await app.get('/api/settings', owner)).body),
      'parkingRates': [
        {'name': 'Motor', 'price': 3000, 'active': true},
      ],
    }, owner);
    expect(changedRate.statusCode, 200, reason: changedRate.body);
    final newSale = await app.post('/api/sales/cart', {
      'orderId': 'order-parking-new-price-2027',
      'method': 'tunai',
      'lines': [
        {'category': 'Motor', 'quantity': 1, 'quote': 3000},
      ],
      'received': 3000,
    }, loket);
    expect(newSale.statusCode, 200, reason: newSale.body);
    expect((jsonDecode(newSale.body)['tickets'] as List).single['total'], 3000);
    final latest = jsonDecode((await app.get('/api/settings', owner)).body);
    final removed = await app.post('/api/settings', {
      ...latest,
      'parkingRates': [],
    }, owner);
    expect(removed.statusCode, 422);
    expect(removed.body, contains('category_in_use'));
  });

  test('deteksi area terpisah dari Line Crossing dan memakai obj_num', () async {
    final owner = await app.login('owner', 'owner-test-password-2027');
    final source = await app.post('/api/camera/sources', {
      'sources': [
        {
          'source': 'VIGI-C320I-GERBANG',
          'name': 'Gerbang pengunjung',
          'location': 'Pintu masuk',
          'role': 'people',
          'activeFrom': 0,
          'activeUntil': 24,
        },
      ],
    }, owner);
    expect(source.statusCode, 200, reason: source.body);
    final nowWib = DateTime.now().toUtc().add(const Duration(hours: 7));
    final vigiTime =
        '${nowWib.year.toString().padLeft(4, '0')}-${nowWib.month.toString().padLeft(2, '0')}-${nowWib.day.toString().padLeft(2, '0')} '
        '${nowWib.hour.toString().padLeft(2, '0')}:${nowWib.minute.toString().padLeft(2, '0')}:${nowWib.second.toString().padLeft(2, '0')}';
    final alarm = await app.postPublic(
      '/api/camera/alarm/test-camera-token-for-api-integration-2027',
      {
        'device_name': 'VIGI-C320I-GERBANG',
        'mac': 'AA:BB:CC:11:22:33',
        'event_list': [
          {
            'event_type': 'Human Detection',
            'dateTime': vigiTime,
            'track_id': 'track-42',
            'obj_num': 2,
          },
          {
            'event_type': 'Line Crossing',
            'dateTime': vigiTime,
            'track_id': 'track-cross-in',
            'obj_num': 2,
            'direction': 'in',
          },
          {
            'event_type': 'Line Crossing',
            'dateTime': vigiTime,
            'track_id': 'track-cross-unknown',
            'obj_num': 1,
          },
          {
            'event_type': 'Line Crossing',
            'dateTime': vigiTime,
            'track_id': 'track-cross-out',
            'obj_num': 3,
            'direction': 'out',
          },
        ],
      },
    );
    expect(alarm.statusCode, 200, reason: alarm.body);
    final aliasDuplicate = await app.postPublic(
      '/api/camera/alarm/test-camera-token-for-api-integration-2027',
      {
        'device_name': 'Alias kamera',
        'mac': 'AA:BB:CC:11:22:33',
        'event_list': [
          {
            'event_type': 'Line Crossing',
            'dateTime': vigiTime,
            'track_id': 'track-cross-in',
            'obj_num': 2,
            'direction': 'in',
          },
        ],
      },
    );
    expect(aliasDuplicate.statusCode, 200, reason: aliasDuplicate.body);
    expect((jsonDecode(aliasDuplicate.body) as Map)['accepted'], 0);
    final otherCamera = await app.postPublic(
      '/api/camera/alarm/test-camera-token-for-api-integration-2027',
      {
        'device_name': 'Kamera parkir',
        'mac': 'FF:EE:DD:44:55:66',
        'event_list': [
          {
            'event_type': 'Line Crossing',
            'dateTime': vigiTime,
            'track_id': 'track-cross-in',
            'obj_num': 2,
            'direction': 'in',
          },
          {
            'event_type': 'Line Crossing PEOPLE',
            'dateTime': vigiTime,
            'track_id': 'track-unmapped-people',
            'obj_num': 2,
            'direction': 'in',
          },
          {
            'event_type': 'Line Crossing VEHICLE',
            'dateTime': vigiTime,
            'track_id': 'track-unmapped-vehicle',
            'obj_num': 3,
            'direction': 'out',
          },
        ],
      },
    );
    expect(otherCamera.statusCode, 200, reason: otherCamera.body);
    expect((jsonDecode(otherCamera.body) as Map)['accepted'], 3);
    final summary = await app.get('/api/camera/summary?period=today', owner);
    expect(summary.statusCode, 200, reason: summary.body);
    final data = jsonDecode(summary.body) as Map<String, dynamic>;
    expect((data['totals'] as Map)['people'], 5, reason: summary.body);
    expect((data['totals'] as Map)['peopleDetected'], 10);
    expect((data['totals'] as Map)['vehiclesDetected'], 3);
    expect((data['totals'] as Map)['uniquePeopleEstimate'], 5);
    expect((data['totals'] as Map)['peopleInsideEstimate'], 2);
    expect((data['totals'] as Map)['peopleInArea'], 2);
    expect((data['totals'] as Map)['unknownDirection'], 0);
    expect((data['totals'] as Map)['peopleOut'], 3);
    expect((data['totals'] as Map)['vehicles'], 0);
    final alerts = (data['alerts'] as List).cast<Map>();
    expect(alerts.any((row) => row['trackId'] == 'track-42'), isTrue);
    expect(alerts.where((row) => row['category'] == 'Garis').length, 6);
    expect(
      alerts.any((row) => row['cameraName'] == 'Gerbang pengunjung'),
      isTrue,
    );
  });

  test('uji lapangan disimpan dan hanya menghitung crossing masuk', () async {
    final owner = await app.login('owner', 'owner-test-password-2027');
    final configured = await app.post('/api/camera/sources', {
      'sources': [
        {
          'source': 'VIGI-UJI',
          'name': 'Kamera uji',
          'location': 'Pintu masuk',
          'role': 'people',
          'activeFrom': 0,
          'activeUntil': 24,
        },
      ],
    }, owner);
    expect(configured.statusCode, 200, reason: configured.body);
    final started = await app.post('/api/camera/tests/start', {
      'name': '2 orang melewati garis',
      'source': 'VIGI-UJI',
      'target': 2,
      'note': 'Uji API',
    }, owner);
    expect(started.statusCode, 200, reason: started.body);
    await Future<void>.delayed(const Duration(seconds: 1));
    final nowWib = DateTime.now().toUtc().add(const Duration(hours: 7));
    final eventTime =
        '${nowWib.year.toString().padLeft(4, '0')}-${nowWib.month.toString().padLeft(2, '0')}-${nowWib.day.toString().padLeft(2, '0')} '
        '${nowWib.hour.toString().padLeft(2, '0')}:${nowWib.minute.toString().padLeft(2, '0')}:${nowWib.second.toString().padLeft(2, '0')}';
    final alarm = await app.postPublic(
      '/api/camera/alarm/test-camera-token-for-api-integration-2027',
      {
        'device_name': 'VIGI-UJI',
        'event_list': [
          {
            'event_type': 'Human Detection',
            'dateTime': eventTime,
            'track_id': 'stationary-track',
            'obj_num': 1,
          },
          {
            'event_type': 'Line Crossing',
            'dateTime': eventTime,
            'track_id': 'crossing-track',
            'obj_num': 2,
            'direction': 'in',
          },
          {
            'event_type': 'Line Crossing',
            'dateTime': eventTime,
            'track_id': 'unknown-track',
            'obj_num': 9,
          },
          {
            'event_type': 'Line Crossing',
            'dateTime': eventTime,
            'track_id': 'out-track',
            'obj_num': 4,
            'direction': 'out',
          },
        ],
      },
    );
    expect(alarm.statusCode, 200, reason: alarm.body);
    final finished = await app.post('/api/camera/tests/finish', {
      'id': (jsonDecode(started.body) as Map)['id'],
    }, owner);
    expect(finished.statusCode, 200, reason: finished.body);
    final result = jsonDecode(finished.body) as Map<String, dynamic>;
    expect(result['result'], 2);
    expect(result['difference'], 0);
    final runs = await app.get('/api/camera/tests', owner);
    expect((jsonDecode(runs.body) as Map)['runs'], hasLength(1));
  });
}

class _Harness {
  _Harness(this.directory, this.store, this.server, this.client);

  final Directory directory;
  final TicketStore store;
  final HttpServer server;
  final http.Client client;

  Uri uri(String path) =>
      Uri.parse('http://${server.address.address}:${server.port}$path');

  static Future<_Harness> start() async {
    final directory = await Directory.systemTemp.createTemp('wisata-api-test-');
    final store = TicketStore.forTesting(directory);
    const cameraToken = 'test-camera-token-for-api-integration-2027';
    final service = Service(
      store,
      const {
        'owner': 'owner-test-password-2027',
        'loket': 'loket-test-password-2027',
        'pintu': 'pintu-test-password-2027',
      },
      null,
      cameraToken,
      null,
      null,
      const [],
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(service.handle);
    return _Harness(directory, store, server, http.Client());
  }

  Future<http.Response> login(String user, String password) =>
      post('/api/login', {'user': user, 'password': password});

  Future<http.Response> get(String path, [http.Response? session]) =>
      client.get(
        uri(path),
        headers: {
          if (session != null && session.statusCode == 200)
            HttpHeaders.authorizationHeader:
                'Bearer ${(jsonDecode(session.body) as Map)['token']}',
        },
      );

  Future<http.Response> post(
    String path,
    Map<String, dynamic> body, [
    http.Response? session,
  ]) => client.post(
    uri(path),
    headers: {
      HttpHeaders.contentTypeHeader: ContentType.json.mimeType,
      if (session != null && session.statusCode == 200)
        HttpHeaders.authorizationHeader:
            'Bearer ${(jsonDecode(session.body) as Map)['token']}',
    },
    body: jsonEncode(body),
  );

  Future<http.Response> postPublic(String path, Map<String, dynamic> body) =>
      client.post(
        uri(path),
        headers: {HttpHeaders.contentTypeHeader: ContentType.json.mimeType},
        body: jsonEncode(body),
      );

  Future<void> close() async {
    client.close();
    await server.close(force: true);
    await store.close();
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}
