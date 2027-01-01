import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:cryptography/cryptography.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

typedef Json = Map<String, dynamic>;

Future<List<int>> _deriveOfflinePasswordBytes(
  String password,
  String salt,
) async {
  final key =
      await Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: 600000,
        bits: 256,
      ).deriveKey(
        secretKey: SecretKey(utf8.encode(password)),
        nonce: base64Url.decode(salt),
      );
  return key.extractBytes();
}

/// Stores account verifiers, private API cache and pending payment drafts in
/// platform-backed encrypted storage. Migrates existing values on first read.
class SecureLocalStore {
  static const _secure = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static final _legacy = SharedPreferencesAsync();

  Future<String?> read(String key) async {
    if (kIsWeb) return _legacy.getString(key);
    try {
      final value = await _secure.read(key: key);
      if (value != null) return value;
    } catch (_) {
      return _legacy.getString(key);
    }
    final oldValue = await _legacy.getString(key);
    if (oldValue != null) {
      try {
        await _secure.write(key: key, value: oldValue);
        await _legacy.remove(key);
      } catch (_) {}
    }
    return oldValue;
  }

  Future<void> write(String key, String value) async {
    if (kIsWeb) {
      await _legacy.setString(key, value);
      return;
    }
    try {
      await _secure.write(key: key, value: value);
    } catch (_) {
      await _legacy.setString(key, value);
    }
  }

  Future<void> delete(String key) async {
    if (!kIsWeb) {
      try {
        await _secure.delete(key: key);
      } catch (_) {}
    }
    await _legacy.remove(key);
  }
}

class Failure implements Exception {
  const Failure(this.code, this.message);
  final String code;
  final String message;
  bool get uncertain => code == 'connection' || code == 'server_error';
}

String requestId() {
  final random = Random.secure();
  return base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
}

String rupiah(int value) {
  return 'Rp${groupThousands('$value')}';
}

String groupThousands(String value) {
  final negative = value.startsWith('-');
  final digits = value.replaceAll(RegExp(r'\D'), '');
  if (digits.isEmpty) return '';
  final result = StringBuffer(negative ? '-' : '');
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) result.write('.');
    result.write(digits[i]);
  }
  return result.toString();
}

int? parseNominal(String value) =>
    int.tryParse(value.replaceAll('.', '').trim());

String timeWib(String value) {
  final date = DateTime.parse(value).toUtc().add(const Duration(hours: 7));
  String pad(int v) => '$v'.padLeft(2, '0');
  return '${pad(date.day)}/${pad(date.month)}/${date.year} · ${pad(date.hour)}.${pad(date.minute)} WIB';
}

String dateWib(String value) {
  final date = DateTime.parse(value).toUtc().add(const Duration(hours: 7));
  String pad(int v) => '$v'.padLeft(2, '0');
  return '${pad(date.day)}/${pad(date.month)}/${date.year}';
}

enum Role {
  loket('Loket', 'Loket Utama'),
  validasi('Validasi', 'Pintu Utama'),
  owner('Owner', 'Pengelola');

  const Role(this.label, this.station);
  final String label;
  final String station;
}

class Session {
  Session(Json json)
    : token = json['token'] as String,
      user = json['user'] as String,
      display = json['display'] as String? ?? json['user'] as String,
      station = json['station'] as String?,
      role = Role.values.byName(json['role'] as String),
      offline = json['offline'] == true;
  final String token;
  final String user;
  final String display;
  final String? station;
  final Role role;
  final bool offline;
}

class Ticket {
  Ticket(this.data);
  final Json data;

  String get number => data['number'] as String;
  int get quantity => data['quantity'] as int;
  int get unitPrice => data['unitPrice'] as int;
  int get total => data['total'] as int;
  bool get paid => data['paidAt'] != null;
  String? get token => data['token'] as String?;
  String get method => data['method'] as String;
  String? get category => data['category'] as String?;
  String get unit => category == null ? 'orang' : 'kendaraan';
  String get methodLabel => method == 'qris'
      ? 'QRIS'
      : method == 'tunai'
      ? 'Tunai'
      : 'Transfer';
  String? get reference => data['reference'] as String?;
  String get createdAt => data['createdAt'] as String;
  String? get usedAt => data['usedAt'] as String?;
  String get status => usedAt != null
      ? 'Sudah digunakan'
      : paid
      ? 'Lunas'
      : paymentStatus == 'failed'
      ? 'Gagal'
      : paymentStatus == 'cancelled'
      ? 'Dibatalkan'
      : 'Tertunda';
  String get paymentStatus =>
      data['paymentStatus'] as String? ?? (paid ? 'paid' : 'pending');
  String get paymentLabel => switch (paymentStatus) {
    'paid' => 'Lunas',
    'failed' => 'Gagal',
    'cancelled' => 'Dibatalkan',
    _ => 'Menunggu verifikasi',
  };
  String? get station => data['station'] as String?;
  String get cashier => data['cashier'] as String? ?? '—';
  int get printCount => data['printCount'] as int? ?? 0;
  String? get lastPrintResult => data['lastPrintResult'] as String?;
  List<Json> get paymentHistory =>
      ((data['paymentHistory'] as List?) ?? []).cast<Json>();
}

class Api {
  Api({http.Client? client, String? baseUrl})
    : _client = client ?? http.Client(),
      base = Uri.parse(baseUrl ?? _defaultUrl);

  static String get _defaultUrl {
    const configured = String.fromEnvironment('WISATA_API');
    if (configured.isNotEmpty) return configured;
    if (kIsWeb) return Uri.base.origin;
    return defaultTargetPlatform == TargetPlatform.android
        ? 'http://127.0.0.1:8787'
        : 'http://127.0.0.1:8787';
  }

  final http.Client _client;
  final Uri base;
  Session? session;
  String? _offlineReauthPassword;
  bool _reconnectingOffline = false;
  bool serverOffline = false;
  bool get offlineMode => serverOffline || session?.offline == true;
  final SecureLocalStore _preferences = SecureLocalStore();

  String _localAccountKey(String user) =>
      'wisata.local-account.${base.authority}.$user';
  String _reconnectPasswordKey(String user) =>
      'wisata.reconnect-password.${base.authority}.$user';

  String _readCacheKey(String path, Map<String, String>? query) {
    final request = '$path?${Uri(queryParameters: query).query}';
    final encoded = base64Url.encode(utf8.encode(request));
    return 'wisata.read.${base.authority}.${session!.user}.$encoded';
  }

  Future<({bool found, dynamic value})> _readCached(
    String path,
    Map<String, String>? query,
  ) async {
    if (session == null || path == 'status') return (found: false, value: null);
    try {
      final raw = await _preferences.read(_readCacheKey(path, query));
      return raw == null
          ? (found: false, value: null)
          : (found: true, value: jsonDecode(raw));
    } catch (_) {
      return (found: false, value: null);
    }
  }

  Future<void> _cacheRead(
    String path,
    Map<String, String>? query,
    dynamic value,
  ) async {
    if (session == null || path == 'status') return;
    try {
      final cached = path == 'history' && value is List
          ? value.take(500).toList()
          : value;
      await _preferences.write(_readCacheKey(path, query), jsonEncode(cached));
    } catch (_) {}
  }

  Future<Session?> _offlineLogin(String user, String password) async {
    if (kIsWeb) return null;
    try {
      final raw = await _preferences.read(_localAccountKey(user));
      if (raw == null) return null;
      final saved = jsonDecode(raw) as Json;
      final savedAt = DateTime.parse(saved['savedAt'] as String);
      if (DateTime.now().difference(savedAt) > const Duration(days: 14)) {
        return null;
      }
      final salt = saved['salt'] as String;
      final bytes = await Isolate.run(
        () => _deriveOfflinePasswordBytes(password, salt),
      );
      final expected = base64Url.decode(saved['verifier'] as String);
      if (bytes.length != expected.length) return null;
      var mismatch = 0;
      for (var index = 0; index < bytes.length; index++) {
        mismatch |= bytes[index] ^ expected[index];
      }
      if (mismatch != 0) return null;
      return Session({
        'token': 'offline-${requestId()}',
        'user': saved['user'],
        'display': saved['display'],
        'role': saved['role'],
        'station': saved['station'],
        'offline': true,
      });
    } catch (_) {
      return null;
    }
  }

  Future<void> _rememberOfflineLogin(String password, Session value) async {
    // Offline login stays native-only. PBKDF2 runs in a background isolate so
    // it does not hold the first screen's animation or input thread.
    if (kIsWeb) return;
    try {
      await _preferences.write(_reconnectPasswordKey(value.user), password);
      final salt = base64Url.normalize(
        base64Url.encode(
          List.generate(24, (_) => Random.secure().nextInt(256)),
        ),
      );
      await _preferences.write(
        _localAccountKey(value.user),
        jsonEncode({
          'user': value.user,
          'display': value.display,
          'role': value.role.name,
          'station': value.station,
          'salt': salt,
          'verifier': base64Url.encode(
            await Isolate.run(
              () => _deriveOfflinePasswordBytes(password, salt),
            ),
          ),
          'savedAt': DateTime.now().toIso8601String(),
        }),
      );
    } catch (_) {}
  }

  Future<dynamic> _send(
    String path, {
    Json? body,
    Map<String, String>? query,
  }) async {
    final current = session;
    if (current?.offline == true) {
      serverOffline = true;
      if (body != null) {
        throw const Failure('offline_read_only', 'Offline');
      }
      final cached = await _readCached(path, query);
      if (cached.found) return cached.value;
      throw const Failure('offline_cache_missing', 'Offline');
    }
    final uri = base.resolve('/api/$path').replace(queryParameters: query);
    final headers = {
      if (session != null) 'Authorization': 'Bearer ${session!.token}',
      if (body != null) 'Content-Type': 'application/json',
    };
    try {
      final future = body == null
          ? _client.get(uri, headers: headers)
          : _client.post(uri, headers: headers, body: jsonEncode(body));
      final response = await future.timeout(const Duration(seconds: 8));
      if (response.statusCode >= 500) {
        serverOffline = true;
        final cached = body == null ? await _readCached(path, query) : null;
        if (cached?.found == true) return cached!.value;
        throw const Failure('server_error', 'Offline');
      }
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      if (response.statusCode >= 400) {
        throw Failure(data['code'] as String, data['message'] as String);
      }
      if (body == null) await _cacheRead(path, query, data);
      serverOffline = false;
      return data;
    } on TimeoutException {
      serverOffline = true;
      final cached = body == null ? await _readCached(path, query) : null;
      if (cached?.found == true) return cached!.value;
      throw const Failure('connection', 'Offline');
    } on http.ClientException {
      serverOffline = true;
      final cached = body == null ? await _readCached(path, query) : null;
      if (cached?.found == true) return cached!.value;
      throw const Failure('connection', 'Offline');
    } on FormatException {
      throw const Failure('connection', 'Offline');
    }
  }

  Future<void> checkServer() async {
    final response = await _send('status');
    if (response['ok'] != true) {
      throw const Failure('connection', 'Offline');
    }
    final current = session;
    if (current == null || current.offline) return;
    try {
      await _send('settings');
    } on Failure catch (failure) {
      if (failure.code != 'session_required') rethrow;
      serverOffline = true;
      final password = await _preferences.read(
        _reconnectPasswordKey(current.user),
      );
      if (password == null) throw const Failure('connection', 'Offline');
      final online = Session(
        await _send('login', body: {'user': current.user, 'password': password})
            as Json,
      );
      session = online;
      serverOffline = false;
      await _rememberOfflineLogin(password, online);
      unawaited(history().catchError((_) => <Ticket>[]));
    }
  }

  Future<Session> login(String user, String password) async {
    final previous = session;
    session = null;
    try {
      session = Session(
        await _send('login', body: {'user': user, 'password': password})
            as Json,
      );
      serverOffline = false;
      _offlineReauthPassword = null;
      // Web cannot use offline re-authentication. Keep browser login on the
      // successful API response path instead of waiting for secure storage.
      if (!kIsWeb) {
        await _preferences.write(_reconnectPasswordKey(user), password);
      }
      unawaited(_rememberOfflineLogin(password, session!));
      unawaited(history().catchError((_) => <Ticket>[]));
      return session!;
    } on Failure catch (failure) {
      if (failure.code == 'connection') {
        final local = await _offlineLogin(user, password);
        if (local != null) {
          session = local;
          serverOffline = true;
          _offlineReauthPassword = password;
          return local;
        }
      }
      session = previous;
      rethrow;
    }
  }

  Future<Session?> tryOfflineReconnect() async {
    final previous = session;
    final password = _offlineReauthPassword;
    if (previous?.offline != true || password == null || _reconnectingOffline) {
      return null;
    }
    _reconnectingOffline = true;
    session = null;
    try {
      final online = Session(
        await _send(
              'login',
              body: {'user': previous!.user, 'password': password},
            )
            as Json,
      );
      session = online;
      serverOffline = false;
      _offlineReauthPassword = null;
      await _preferences.write(_reconnectPasswordKey(online.user), password);
      unawaited(_rememberOfflineLogin(password, online));
      unawaited(history().catchError((_) => <Ticket>[]));
      return online;
    } on Failure catch (failure) {
      session = previous;
      if (failure.code == 'connection') serverOffline = true;
      return null;
    } finally {
      _reconnectingOffline = false;
    }
  }

  Future<void> logout() async {
    final user = session?.user;
    try {
      if (session?.offline != true) await _send('logout', body: {});
    } finally {
      _offlineReauthPassword = null;
      session = null;
      if (user != null) {
        await _preferences.delete(_reconnectPasswordKey(user));
      }
    }
  }

  Future<Ticket> sell(Json body) async =>
      Ticket(await _send('sales', body: body) as Json);

  Future<Json> sellCart(Json body) async =>
      await _send('sales/cart', body: body) as Json;

  Future<Json?> saleCartStatus(String orderId) async =>
      await _send('sales/cart/status', query: {'orderId': orderId}) as Json?;

  Future<Ticket?> saleStatus(String id) async {
    final result = await _send('sales/status', query: {'requestId': id});
    return result == null ? null : Ticket(result as Json);
  }

  Future<Ticket> receipt(String number) async =>
      Ticket(await _send('sales/receipt', query: {'number': number}) as Json);

  Future<Ticket> check(String token) async =>
      Ticket(await _send('tickets/check', body: {'token': token}) as Json);

  Future<Ticket> admit(String token, String id) async => Ticket(
    await _send(
          'tickets/admit',
          body: {'token': token, 'requestId': id, 'allPresent': true},
        )
        as Json,
  );

  Future<List<Ticket>> history() async => (await _send('history') as List)
      .map((row) => Ticket(row as Json))
      .toList();

  Map<String, String> _period(String period) {
    final items = period.split('/');
    return {
      'period': items.first,
      if (items.length == 3) 'from': items[1],
      if (items.length == 3) 'to': items[2],
    };
  }

  Future<Json> summary(String period, {Map<String, String>? filters}) async =>
      await _send('summary', query: {..._period(period), ...?filters}) as Json;

  Future<Json> camera(String period, {String? source}) async =>
      await _send(
            'camera/summary',
            query: {
              ..._period(period),
              if (source != null && source.isNotEmpty) 'source': source,
            },
          )
          as Json;

  Future<String?> cameraImage(String id) async =>
      (await _send('camera/image', query: {'id': id}) as Json)['image']
          as String?;

  Future<Json> correctCameraReid(String eventId, String decision) async =>
      await _send(
            'camera/reid/correct',
            body: {'eventId': eventId, 'decision': decision},
          )
          as Json;

  Future<List<Json>> cameraSources() async =>
      ((await _send('camera/sources') as Json)['sources'] as List).cast<Json>();

  Future<List<Json>> saveCameraSources(List<Json> sources) async =>
      ((await _send('camera/sources', body: {'sources': sources})
                  as Json)['sources']
              as List)
          .cast<Json>();

  Future<List<Json>> cameraTestRuns() async =>
      ((await _send('camera/tests') as Json)['runs'] as List).cast<Json>();

  Future<Json> startCameraTest({
    required String name,
    required String source,
    required int target,
    String note = '',
  }) async =>
      await _send(
            'camera/tests/start',
            body: {
              'name': name,
              'source': source,
              'target': target,
              'note': note,
            },
          )
          as Json;

  Future<Json> finishCameraTest(String id, {String note = ''}) async =>
      await _send('camera/tests/finish', body: {'id': id, 'note': note})
          as Json;

  Future<Json> cancelCameraTest(String id) async =>
      await _send('camera/tests/cancel', body: {'id': id}) as Json;

  Future<Json> currentShift() async => await _send('shifts/current') as Json;

  Future<Json> openShift(int openingCash, String id) async =>
      await _send(
            'shifts/open',
            body: {'openingCash': openingCash, 'requestId': id},
          )
          as Json;

  Future<Json> closeShift(int closingCash, String id) async =>
      await _send(
            'shifts/close',
            body: {'closingCash': closingCash, 'requestId': id},
          )
          as Json;

  Future<List<Json>> shiftAlerts({bool dashboard = false}) async =>
      (await _send(
                'shifts/alerts',
                query: dashboard ? const {'surface': 'dashboard'} : null,
              )
              as List)
          .cast<Json>();

  Future<List<Json>> shiftReports(String from, String to) async =>
      (await _send('shifts/reports', query: {'from': from, 'to': to}) as List)
          .cast<Json>();

  Future<List<Json>> scans() async =>
      (await _send('scans') as List).cast<Json>();

  Future<Ticket> verify(String number, String evidence) async => Ticket(
    await _send(
          'payments/verify',
          body: {'number': number, 'evidence': evidence},
        )
        as Json,
  );

  Future<Ticket> markPayment(
    String number,
    String action,
    String reason,
  ) async => Ticket(
    await _send(
          'payments/status',
          body: {'number': number, 'action': action, 'reason': reason},
        )
        as Json,
  );

  Future<Json?> paymentProof(String number) async =>
      await _send('payments/proof', query: {'number': number}) as Json?;

  Future<Ticket> recordPrint(
    String number,
    String result, {
    String? requestKey,
  }) async => Ticket(
    await _send(
          'sales/print',
          body: {
            'number': number,
            'result': result,
            'requestKey': requestKey ?? requestId(),
          },
        )
        as Json,
  );

  Future<Json> settings() async => await _send('settings') as Json;
  Future<Json> saveSettings(Json settings) async =>
      await _send('settings', body: settings) as Json;
  Future<List<Json>> tariffHistory() async =>
      (await _send('settings/history') as List).cast<Json>();
  Future<List<Json>> audit() async =>
      (await _send('admin/audit') as List).cast<Json>();
  Future<List<Json>> users() async =>
      (await _send('admin/users') as List).cast<Json>();
  Future<Json> saveUser(Json user) async =>
      await _send('admin/users', body: user) as Json;
  Future<Json> backup() async => await _send('admin/backup', body: {}) as Json;
  Future<List<Json>> backups() async =>
      (await _send('admin/backups') as List).cast<Json>();
  Future<Json> correction(String number, String reason) async =>
      await _send(
            'admin/correction',
            body: {'number': number, 'reason': reason},
          )
          as Json;
  Future<List<Json>> corrections() async =>
      (await _send('corrections') as List).cast<Json>();
  Future<void> changePassword(String oldPassword, String newPassword) async {
    await _send(
      'account/password',
      body: {'oldPassword': oldPassword, 'newPassword': newPassword},
    );
    final current = session;
    if (current != null) await _rememberOfflineLogin(newPassword, current);
  }

  void close() => _client.close();
}
