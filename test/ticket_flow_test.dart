import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../server/main.dart' show Service;
import '../server/store.dart';

void main() {
  test(
    'LAN API saves real sales, admits once, separates parking and survives restart',
    () async {
      final dir = Directory.systemTemp.createTempSync('wisata-flow-');
      final filename = '${dir.path}/data.json';
      final store = TicketStore(filename);
      var closed = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final service = Service(
        store,
        true,
        {'loket': 'test-loket', 'pintu': 'test-pintu', 'owner': 'test-owner'},
        null,
        'camera-test-adapter-token-2026',
      );
      server.listen(service.handle);
      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final client = http.Client();
      addTearDown(() async {
        client.close();
        await server.close(force: true);
        if (!closed) store.close();
        dir.deleteSync(recursive: true);
      });

      Future<http.Response> fetch(String path, {Json? body, String? auth}) {
        final headers = {
          'Content-Type': 'application/json',
          if (auth != null) 'Authorization': 'Bearer $auth',
        };
        return body == null
            ? client.get(base.resolve('/api/$path'), headers: headers)
            : client.post(
                base.resolve('/api/$path'),
                headers: headers,
                body: jsonEncode(body),
              );
      }

      Json json(http.Response response) => jsonDecode(response.body) as Json;
      Future<String> login(String user) async =>
          json(
                await fetch(
                  'login',
                  body: {'user': user, 'password': 'test-$user'},
                ),
              )['token']
              as String;

      final loket = await login('loket');
      final gate = await login('pintu');
      final owner = await login('owner');
      expect((await fetch('history')).statusCode, 401);
      expect((await fetch('admin/audit', auth: loket)).statusCode, 403);
      final saleBody = {
        'requestId': 'request-cash-000001',
        'quantity': 5,
        'quote': 10000,
        'method': 'tunai',
        'received': 100000,
      };
      expect(
        (await fetch('sales', auth: gate, body: saleBody)).statusCode,
        403,
      );
      expect(
        (await fetch(
          'sales',
          auth: loket,
          body: {...saleBody, 'received': 49999},
        )).statusCode,
        422,
      );
      final twoSales = await Future.wait(
        List.generate(2, (_) => fetch('sales', auth: loket, body: saleBody)),
      );
      final sale = json(twoSales.first);
      expect(twoSales.map((r) => r.statusCode), everyElement(200));
      expect(json(twoSales.last)['token'], sale['token']);
      expect(sale['total'], 50000);
      expect(sale['change'], 50000);
      final recovered = json(
        await fetch(
          'sales/status?requestId=${saleBody['requestId']}',
          auth: loket,
        ),
      );
      expect(recovered['number'], sale['number']);
      final token = sale['token'] as String;
      final checked = json(
        await fetch('tickets/check', auth: gate, body: {'token': token}),
      );
      expect(checked['quantity'], 5);
      expect(checked['usedAt'], isNull);
      final admit = {
        'token': token,
        'requestId': 'validate-group-001A',
        'allPresent': true,
      };
      expect(
        (await fetch(
          'tickets/admit',
          auth: gate,
          body: {...admit, 'allPresent': false},
        )).statusCode,
        422,
      );
      final competing = await Future.wait([
        fetch('tickets/admit', auth: gate, body: admit),
        fetch(
          'tickets/admit',
          auth: gate,
          body: {...admit, 'requestId': 'validate-group-001B'},
        ),
      ]);
      expect(competing.map((r) => r.statusCode), unorderedEquals([200, 409]));
      final winner = competing.first.statusCode == 200
          ? 'validate-group-001A'
          : 'validate-group-001B';
      expect(
        (await fetch(
          'tickets/admit',
          auth: gate,
          body: {...admit, 'requestId': winner},
        )).statusCode,
        200,
      );
      final pending = json(
        await fetch(
          'sales',
          auth: loket,
          body: {
            'requestId': 'request-qris-000001',
            'quantity': 2,
            'quote': 10000,
            'method': 'qris',
            'reference': 'QRIS-77',
          },
        ),
      );
      expect(pending['token'], isNull);
      expect(pending['paidAt'], isNull);
      expect(
        (await fetch(
          'payments/verify',
          auth: loket,
          body: {'number': pending['number'], 'evidence': 'Mutasi resmi cocok'},
        )).statusCode,
        403,
      );
      final verified = json(
        await fetch(
          'payments/verify',
          auth: owner,
          body: {'number': pending['number'], 'evidence': 'Mutasi resmi cocok'},
        ),
      );
      expect(verified['paidAt'], isNotNull);
      expect(verified['token'], isNull);
      final configured = json(await fetch('settings', auth: owner));
      final changed = await fetch(
        'settings',
        auth: owner,
        body: {
          ...configured,
          'admissionRate': 12000,
          'parkingRates': [
            {'name': 'Mobil', 'price': 6000, 'active': true},
          ],
        },
      );
      expect(changed.statusCode, 200);
      expect(
        (await fetch('settings', auth: owner, body: configured)).statusCode,
        409,
      );
      expect(
        (await fetch(
          'sales',
          auth: loket,
          body: {...saleBody, 'requestId': 'request-cash-000002'},
        )).statusCode,
        422,
      );
      final parking = json(
        await fetch(
          'sales',
          auth: loket,
          body: {
            'requestId': 'request-park-000001',
            'category': 'Mobil',
            'quantity': 2,
            'quote': 6000,
            'method': 'tunai',
            'received': 20000,
          },
        ),
      );
      expect(parking['total'], 12000);
      expect(parking['token'], isNull);
      final summary = json(await fetch('summary?period=today', auth: owner));
      expect(summary['admissionIncome'], 70000);
      expect(summary['parkingIncome'], 12000);
      expect(summary['vehicles'], 2);
      expect(summary['peopleSold'], 7);
      expect(summary['peopleAdmitted'], 5);
      expect(
        (await fetch(
          'summary?period=custom&from=2026-02-30&to=2026-03-02',
          auth: owner,
        )).statusCode,
        422,
      );
      final now = DateTime.now().toUtc();
      final event = {
        'source': 'Gerbang',
        'eventId': 'counter-1',
        'metric': 'vehicles',
        'direction': 'in',
        'count': 0,
        'start': now.subtract(const Duration(minutes: 2)).toIso8601String(),
        'end': now.subtract(const Duration(minutes: 1)).toIso8601String(),
      };
      expect(
        (await fetch('camera/events', auth: owner, body: event)).statusCode,
        403,
      );
      const camera = 'camera-test-adapter-token-2026';
      expect(
        json(
          await fetch('camera/events', auth: camera, body: event),
        )['duplicate'],
        false,
      );
      expect(
        json(
          await fetch('camera/events', auth: camera, body: event),
        )['duplicate'],
        true,
      );
      expect(
        (await fetch(
          'camera/events',
          auth: camera,
          body: {...event, 'eventId': 'counter-2'},
        )).statusCode,
        409,
      );
      final cameras = json(
        await fetch('camera/summary?period=year', auth: owner),
      );
      expect((cameras['sources'] as List).single['total'], 0);
      await server.close(force: true);
      store.close();
      closed = true;
      final restarted = TicketStore(filename);
      try {
        expect(restarted.inspect(token)['usedAt'], isNotNull);
        expect(
          restarted.receipt(sale['number'] as String, 'loket')['total'],
          50000,
        );
        expect(restarted.settings()['admissionRate'], 12000);
      } finally {
        restarted.close();
      }
    },
  );

  test(
    'Payments, failures, scans, print log, corrections, backups, filters and history persist',
    () async {
      final dir = Directory.systemTemp.createTempSync('wisata-full-');
      final filename = '${dir.path}/data.json';
      final store = TicketStore(filename);
      var closed = false;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final service = Service(
        store,
        true,
        {'loket': 'test-loket', 'pintu': 'test-pintu', 'owner': 'test-owner'},
        null,
        'camera-test-adapter-token-2026',
      );
      server.listen(service.handle);
      final base = Uri.parse('http://127.0.0.1:${server.port}');
      final client = http.Client();
      addTearDown(() async {
        client.close();
        await server.close(force: true);
        if (!closed) store.close();
        dir.deleteSync(recursive: true);
      });

      Future<http.Response> fetch(String path, {Json? body, String? auth}) {
        final headers = {
          'Content-Type': 'application/json',
          if (auth != null) 'Authorization': 'Bearer $auth',
        };
        return body == null
            ? client.get(base.resolve('/api/$path'), headers: headers)
            : client.post(
                base.resolve('/api/$path'),
                headers: headers,
                body: jsonEncode(body),
              );
      }

      Json json(http.Response response) => jsonDecode(response.body) as Json;
      List<Json> list(http.Response response) =>
          (jsonDecode(response.body) as List).cast<Json>();
      Future<String> login(String user) async =>
          json(
                await fetch(
                  'login',
                  body: {'user': user, 'password': 'test-$user'},
                ),
              )['token']
              as String;

      final loket = await login('loket');
      final gate = await login('pintu');
      final owner = await login('owner');

      Future<Json> sale(Json body) async =>
          json(await fetch('sales', auth: loket, body: body));
      const cash = 'a1b2c3d4e5f6a7b8-cash-0002'; // 16-80 chars [A-Za-z0-9_-]
      final first = await sale({
        'requestId': cash,
        'quantity': 2,
        'quote': 10000,
        'method': 'tunai',
        'received': 50000,
      });
      expect(first['paymentStatus'], 'paid');
      expect(first['station'], 'Loket Utama');
      expect((first['paymentHistory'] as List).single['action'], 'paid');
      final token = first['token'] as String;

      // Scan attempts: valid check, invalid check, incomplete group, admission,
      // idempotent retry, duplicate admission.
      expect(
        (await fetch(
          'tickets/check',
          auth: gate,
          body: {'token': token},
        )).statusCode,
        200,
      );
      expect(
        (await fetch(
          'tickets/check',
          auth: gate,
          body: {'token': 'wisata:invalid-token'},
        )).statusCode,
        404,
      );
      expect(
        (await fetch(
          'tickets/admit',
          auth: gate,
          body: {
            'token': token,
            'requestId': 'admit-group-0001',
            'allPresent': false,
          },
        )).statusCode,
        422,
      );
      expect(
        (await fetch(
          'tickets/admit',
          auth: gate,
          body: {
            'token': token,
            'requestId': 'admit-group-0001',
            'allPresent': true,
          },
        )).statusCode,
        200,
      );
      expect(
        (await fetch(
          'tickets/admit',
          auth: gate,
          body: {
            'token': token,
            'requestId': 'admit-group-0001',
            'allPresent': true,
          },
        )).statusCode,
        200,
      );
      expect(
        (await fetch(
          'tickets/admit',
          auth: gate,
          body: {
            'token': token,
            'requestId': 'admit-group-0002',
            'allPresent': true,
          },
        )).statusCode,
        409,
      );
      expect((await fetch('scans', auth: loket)).statusCode, 403);
      final gateScans = list(await fetch('scans', auth: gate));
      expect(gateScans.length, 5);
      expect(gateScans.first['code'], 'already_used');
      expect(gateScans.first['result'], 'rejected');
      expect(gateScans[1]['result'], 'admitted');
      expect(gateScans[1]['people'], 2);
      expect(gateScans[1]['number'], first['number']);
      expect(gateScans[2]['code'], 'group_incomplete');
      expect(gateScans[3]['code'], 'invalid_ticket');
      expect(gateScans.last['result'], 'valid');
      expect(gateScans.every((row) => !row.containsKey('token')), isTrue);
      expect(list(await fetch('scans', auth: owner)).length, 5);

      // Pending noncash: duplicate reference rejected at creation, failed and
      // cancelled transitions close the payment without issuing a QR.
      final pending = await sale({
        'requestId': 'request-qris-000101',
        'quantity': 1,
        'quote': 10000,
        'method': 'qris',
        'reference': 'qris-abc ',
      });
      expect(pending['paymentStatus'], 'pending');
      expect(pending['token'], isNull);
      expect(pending['reference'], 'qris-abc');
      expect(
        (await fetch(
          'sales',
          auth: loket,
          body: {
            'requestId': 'request-qris-000102',
            'quantity': 1,
            'quote': 10000,
            'method': 'qris',
            'reference': 'QRIS-ABC',
          },
        )).statusCode,
        409,
      );
      expect(
        (await fetch(
          'payments/status',
          auth: owner,
          body: {
            'number': pending['number'],
            'action': 'failed',
            'reason': 'pendek',
          },
        )).statusCode,
        422,
      );
      expect(
        (await fetch(
          'payments/status',
          auth: loket,
          body: {
            'number': pending['number'],
            'action': 'failed',
            'reason': 'Dana tidak masuk pada mutasi',
          },
        )).statusCode,
        403,
      );
      final failed = json(
        await fetch(
          'payments/status',
          auth: owner,
          body: {
            'number': pending['number'],
            'action': 'failed',
            'reason': 'Dana tidak masuk pada mutasi',
          },
        ),
      );
      expect(failed['paymentStatus'], 'failed');
      expect(failed['token'], isNull);
      expect(failed['paidAt'], isNull);
      expect(
        (await fetch(
          'payments/verify',
          auth: owner,
          body: {
            'number': pending['number'],
            'evidence': 'Coba verifikasi ulang',
          },
        )).statusCode,
        409,
      );
      expect(
        (await fetch(
          'payments/status',
          auth: owner,
          body: {
            'number': pending['number'],
            'action': 'cancelled',
            'reason': 'Sudah ditandai gagal sebelumnya',
          },
        )).statusCode,
        409,
      );
      final reopened = await sale({
        'requestId': 'request-qris-000103',
        'quantity': 1,
        'quote': 10000,
        'method': 'qris',
        'reference': 'QRIS-ABC',
      });
      expect(reopened['paymentStatus'], 'pending');
      final verified = json(
        await fetch(
          'payments/verify',
          auth: owner,
          body: {
            'number': reopened['number'],
            'evidence': 'Mutasi QRIS cocok 10000',
          },
        ),
      );
      expect(verified['paymentStatus'], 'paid');
      expect(verified['paidAt'], isNotNull);
      // Token is never exposed to Owner; Loket receives it via the receipt.
      expect(verified['token'], isNull);
      expect(
        store.receipt(reopened['number'] as String, 'loket')['token'],
        startsWith('wisata:'),
      );
      expect(
        (verified['paymentHistory'] as List)
            .map((row) => (row as Json)['action'])
            .toList(),
        ['pending', 'paid'],
      );
      expect(
        (await fetch(
          'payments/status',
          auth: owner,
          body: {
            'number': first['number'],
            'action': 'failed',
            'reason': 'Transaksi tunai sudah lunas',
          },
        )).statusCode,
        409,
      );

      // Tariff and master changes are audited and keep a per-category history.
      final configured = json(await fetch('settings', auth: owner));
      final changed = await fetch(
        'settings',
        auth: owner,
        body: {
          ...configured,
          'admissionRate': 15000,
          'parkingRates': [
            {'name': 'Mobil', 'price': 5000, 'active': true},
            {'name': 'Motor', 'price': 3000, 'active': true},
          ],
        },
      );
      expect(changed.statusCode, 200);
      expect(
        (await fetch('settings', auth: owner, body: configured)).statusCode,
        409,
      );
      expect((await fetch('settings/history', auth: loket)).statusCode, 403);
      final history = list(await fetch('settings/history', auth: owner));
      expect(history.length, 3);
      expect(
        history.any(
          (row) =>
              row['kind'] == 'admission' &&
              row['before'] == 'Rp10.000' &&
              row['after'] == 'Rp15.000',
        ),
        isTrue,
      );
      expect(history.where((row) => row['kind'] == 'parking').length, 2);

      // New sales use the new tariff; old tickets keep their original price.
      expect(
        (await fetch(
          'sales',
          auth: loket,
          body: {
            'requestId': 'request-cash-000104',
            'quantity': 1,
            'quote': 10000,
            'method': 'tunai',
            'received': 20000,
          },
        )).statusCode,
        422,
      );
      final parkingPending = await sale({
        'requestId': 'request-park-000105',
        'category': 'Mobil',
        'quantity': 1,
        'quote': 5000,
        'method': 'qris',
        'reference': 'QRIS-PARK-1',
      });
      expect(parkingPending['token'], isNull);
      final parkingCancelled = json(
        await fetch(
          'payments/status',
          auth: owner,
          body: {
            'number': parkingPending['number'],
            'action': 'cancelled',
            'reason': 'Pembeli membatalkan transaksi',
          },
        ),
      );
      expect(parkingCancelled['paymentStatus'], 'cancelled');
      final parking = await sale({
        'requestId': 'request-park-000106',
        'category': 'Mobil',
        'quantity': 1,
        'quote': 5000,
        'method': 'tunai',
        'received': 10000,
      });
      expect(parking['total'], 5000);
      expect(parking['token'], isNull);
      expect(parking['change'], 5000);

      // Print logging: reprints are counted and audited, failed attempts are not.
      Future<http.Response> print(String number, String result, String auth) =>
          fetch(
            'sales/print',
            auth: auth,
            body: {'number': number, 'result': result},
          );
      expect((await print(pending['number'], 'sent', loket)).statusCode, 422);
      expect((await print(first['number'], 'sent', owner)).statusCode, 403);
      expect((await print(first['number'], 'fax', loket)).statusCode, 422);
      expect(
        json(await print(first['number'], 'downloaded', loket))['printCount'],
        1,
      );
      expect(
        json(await print(first['number'], 'sent', loket))['printCount'],
        2,
      );
      final failedPrint = json(await print(first['number'], 'failed', loket));
      expect(failedPrint['printCount'], 2);
      expect(failedPrint['lastPrintResult'], 'failed');

      // Corrections are recorded for traceability only.
      expect(
        (await fetch(
          'admin/correction',
          auth: owner,
          body: {'number': first['number'], 'reason': 'singkat'},
        )).statusCode,
        422,
      );
      expect(
        (await fetch(
          'admin/correction',
          auth: owner,
          body: {'number': 'TRX-999999', 'reason': 'Nomor tidak terdaftar'},
        )).statusCode,
        404,
      );
      final correction = json(
        await fetch(
          'admin/correction',
          auth: owner,
          body: {
            'number': first['number'],
            'reason': 'Salah catat jumlah orang pada laporan',
          },
        ),
      );
      expect(correction['id'], 'KOR-0001');
      expect(correction['status'], 'dicatat');
      expect((await fetch('corrections', auth: gate)).statusCode, 403);
      final corrections = list(await fetch('corrections', auth: owner));
      expect(corrections.single['number'], first['number']);

      // Backups are listed with real file metadata.
      final made = json(
        await fetch('admin/backup', auth: owner, body: <String, dynamic>{}),
      );
      expect(made['file'], matches(r'^wisata-[0-9]+\.sql$'));
      expect(File('${dir.path}/backup/${made['file']}').existsSync(), isTrue);
      final backups = list(await fetch('admin/backups', auth: owner));
      expect(backups.single['name'], made['file']);
      expect(backups.single['bytes'], greaterThan(0));
      expect(_hasKey(backups.single, 'modifiedAt'), isTrue);

      // Reports: filters, facets, failed/cancelled buckets and combined trend.
      Future<Json> summary(String query) async =>
          json(await fetch('summary?period=today$query', auth: owner));
      final all = await summary('');
      expect(all['income'], 35000);
      expect(all['admissionIncome'], 30000);
      expect(all['parkingIncome'], 5000);
      expect(all['peopleSold'], 3);
      expect(all['peopleAdmitted'], 2);
      expect(all['vehicles'], 1);
      expect(all['transactions'], 3);
      expect(all['pending'], 0);
      expect(all['failed'], 1);
      expect(all['cancelled'], 1);
      expect(all['rows'], hasLength(5));
      expect((all['facets'] as Json)['stations'], contains('Loket Utama'));
      expect((all['facets'] as Json)['cashiers'], contains('loket'));
      final trend = (all['trend'] as List).cast<Json>();
      expect(trend.fold<int>(0, (n, row) => n + (row['income'] as int)), 35000);
      expect(trend.fold<int>(0, (n, row) => n + (row['people'] as int)), 2);
      final parkingOnly = await summary('&type=parking');
      expect(parkingOnly['income'], 5000);
      expect(parkingOnly['transactions'], 1);
      expect(parkingOnly['admissionIncome'], 0);
      expect(parkingOnly['peopleAdmitted'], 0);
      final admissionOnly = await summary('&type=admission');
      expect(admissionOnly['income'], 30000);
      expect(admissionOnly['vehicles'], 0);
      expect(admissionOnly['peopleAdmitted'], 2);
      expect((await summary('&method=tunai'))['income'], 25000);
      final qris = await summary('&method=qris');
      expect(qris['income'], 10000);
      expect(qris['transactions'], 1);
      final failedOnly = await summary('&status=failed');
      expect(failedOnly['income'], 0);
      expect(failedOnly['failed'], 1);
      expect(failedOnly['rows'], hasLength(1));
      final cancelledOnly = await summary('&status=cancelled');
      expect(cancelledOnly['cancelled'], 1);
      expect(cancelledOnly['rows'], hasLength(1));
      expect((await summary('&status=paid'))['rows'], hasLength(3));
      final atStation = await summary('&station=Loket%20Utama');
      expect(atStation['income'], 35000);
      final otherStation = await summary('&station=Loket%20Lain');
      expect(otherStation['income'], 0);
      expect(otherStation['rows'], isEmpty);
      expect((await summary('&cashier=loket'))['income'], 35000);
      expect((await summary('&cashier=owner'))['income'], 0);
      final combined = await summary('&type=admission&method=tunai');
      expect(combined['income'], 20000);
      expect(combined['peopleAdmitted'], 2);
      expect(
        (combined['filters'] as Json)['type'] == 'admission' &&
            (combined['filters'] as Json)['method'] == 'tunai',
        isTrue,
      );
      expect(
        (await fetch(
          'summary?period=today&status=bogus',
          auth: owner,
        )).statusCode,
        422,
      );
      expect(
        (await fetch(
          'summary?period=today&type=bogus',
          auth: owner,
        )).statusCode,
        422,
      );

      // Camera integration state is explicit even without events.
      final cameras = json(
        await fetch('camera/summary?period=today', auth: owner),
      );
      expect((cameras['integration'] as Json)['configured'], isTrue);
      final now = DateTime.now().toUtc();
      final event = {
        'source': 'Gerbang',
        'eventId': 'counter-9',
        'metric': 'people',
        'direction': 'in',
        'count': 4,
        'start': now.subtract(const Duration(minutes: 2)).toIso8601String(),
        'end': now.subtract(const Duration(minutes: 1)).toIso8601String(),
      };
      expect(
        (await fetch(
          'camera/events',
          auth: 'camera-test-adapter-token-2026',
          body: event,
        )).statusCode,
        200,
      );
      final activeCameras = json(
        await fetch('camera/summary?period=today', auth: owner),
      );
      expect((activeCameras['sources'] as List).single['status'], 'active');
      expect(
        (await fetch('camera/summary?period=today', auth: owner)).body,
        isNot(contains('token')),
      );

      await server.close(force: true);
      store.close();
      closed = true;
      final restarted = TicketStore(filename);
      try {
        final receipt = restarted.receipt(first['number'] as String, 'loket');
        expect(receipt['printCount'], 2);
        expect(receipt['lastPrintResult'], 'failed');
        expect(restarted.corrections().single['id'], 'KOR-0001');
        expect(restarted.tariffHistory().length, 3);
        expect(restarted.scansFor('validasi', 'pintu').length, 5);
        expect(restarted.scansFor('loket', 'loket'), isEmpty);
        final failedRow = restarted
            .list('owner', 'owner')
            .firstWhere((row) => row['number'] == pending['number']);
        expect(failedRow['paymentStatus'], 'failed');
        expect(
          restarted
              .list('owner', 'owner')
              .firstWhere((row) => row['number'] == parking['number'])
              .containsKey('token'),
          isFalse,
        );
        expect(restarted.backups().single['name'], made['file']);
      } finally {
        restarted.close();
      }
    },
  );
}

bool _hasKey(Json row, String key) => row.containsKey(key);
