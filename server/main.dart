import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';

import 'mysql_persistence.dart' show MySqlPersistence;
import 'store.dart';

const accounts = {'loket': 'loket', 'pintu': 'validasi', 'owner': 'owner'};

bool _constantTimeTextEquals(Object? supplied, String? expected) {
  if (expected == null || (supplied != null && supplied is! String)) {
    return false;
  }
  final left = utf8.encode(supplied as String? ?? '');
  final right = utf8.encode(expected);
  var mismatch = left.length ^ right.length;
  final length = left.length > right.length ? left.length : right.length;
  for (var index = 0; index < length; index++) {
    mismatch |=
        (index < left.length ? left[index] : 0) ^
        (index < right.length ? right[index] : 0);
  }
  return mismatch == 0;
}

Future<void> main(List<String> _) async {
  final env = Platform.environment;
  final bind = env['WISATA_BIND'] ?? '127.0.0.1';
  final passwords = {
    for (final user in accounts.keys)
      user: env['WISATA_${user.toUpperCase()}_PASSWORD'] ?? '',
  };
  if (passwords.values.any((password) => password.length < 14)) {
    stderr.writeln(
      'Atur password unik minimal 14 karakter: WISATA_LOKET_PASSWORD, WISATA_PINTU_PASSWORD, WISATA_OWNER_PASSWORD.',
    );
    exitCode = 64;
    return;
  }
  if (passwords.values.toSet().length != passwords.length) {
    stderr.writeln('Setiap akun memerlukan password yang berbeda.');
    exitCode = 64;
    return;
  }
  final qrisStatic = env['WISATA_QRIS_STATIC'];
  final store = await _openMySqlStore(env, qrisStatic);
  final service = Service(
    store,
    passwords,
    env['WISATA_WEB_ORIGIN'],
    env['WISATA_CAMERA_TOKEN'],
    env['WISATA_QRIS_NOTIFY_SECRET'],
    qrisStatic,
    [
      {
        'name': env['WISATA_CAMERA_1_NAME'] ?? 'Kamera 1',
        'url': env['WISATA_CAMERA_1_URL'] ?? '',
      },
      {
        'name': env['WISATA_CAMERA_2_NAME'] ?? 'Kamera 2',
        'url': env['WISATA_CAMERA_2_URL'] ?? '',
      },
    ],
  );
  final server = await HttpServer.bind(
    bind,
    int.parse(env['WISATA_PORT'] ?? '8787'),
  );
  stdout.writeln('Wisata (MySQL): http://$bind:${server.port}');
  var inFlight = 0;
  await for (final request in server) {
    if (inFlight >= 64) {
      request.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..headers.set('Retry-After', '2')
        ..headers.set('Cache-Control', 'no-store')
        ..headers.contentType = ContentType.json
        ..write('{"ok":false,"code":"busy","message":"Server sibuk."}');
      unawaited(request.response.close());
      continue;
    }
    inFlight++;
    unawaited(
      service
          .handle(request)
          .then<void>(
            (_) => inFlight--,
            onError: (Object _, StackTrace __) => inFlight--,
          ),
    );
  }
  await store.close();
}

Future<TicketStore> _openMySqlStore(
  Map<String, String> env,
  String? staticQris,
) async {
  final dataDirectory = Directory(env['WISATA_DATA_DIR'] ?? '.wisata-data');
  final configFile = File('${dataDirectory.path}/mysql.env');
  final local = <String, String>{};
  if (configFile.existsSync()) {
    for (final line in configFile.readAsLinesSync()) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final split = trimmed.indexOf('=');
      if (split > 0) {
        local[trimmed.substring(0, split).trim()] = trimmed
            .substring(split + 1)
            .trim();
      }
    }
  }
  String setting(String envName, String key, String fallback) =>
      env[envName] ?? local[key] ?? fallback;
  final password = env['WISATA_DB_PASSWORD'] ?? local['password'];
  if (password == null || password.isEmpty) {
    throw StateError(
      'Kredensial MySQL tidak ditemukan. Atur WISATA_DB_PASSWORD atau siapkan .wisata-data/mysql.env.',
    );
  }
  final dumpExecutable = setting(
    'WISATA_MYSQLDUMP',
    'mysqldump',
    Platform.isWindows ? 'D:\\xampp\\mysql\\bin\\mysqldump.exe' : 'mysqldump',
  );
  final persistence = await MySqlPersistence.connect(
    host: setting('WISATA_DB_HOST', 'host', '127.0.0.1'),
    port: int.parse(setting('WISATA_DB_PORT', 'port', '3306')),
    database: setting('WISATA_DB_NAME', 'database', 'wisata_tiket_app'),
    user: setting('WISATA_DB_USER', 'user', 'wisata_app'),
    password: password,
    dumpExecutable: dumpExecutable,
  );
  try {
    return await TicketStore.openMySql(
      dataDirectory,
      staticQris: staticQris,
      persistence: persistence,
    );
  } catch (_) {
    await persistence.close();
    rethrow;
  }
}

class Service {
  Service(
    this.store,
    this.passwords,
    this.devOrigin,
    this.cameraToken,
    this.qrisNotifySecret,
    this.qrisStatic,
    this.cameraStreams,
  );
  final TicketStore store;
  final Map<String, String> passwords;
  final String? devOrigin;
  final String? cameraToken;
  final String? qrisNotifySecret;
  final String? qrisStatic;
  final List<Map<String, String>> cameraStreams;
  bool get qrisIntegrationConfigured =>
      qrisStatic != null &&
      qrisStatic!.trim().isNotEmpty &&
      qrisNotifySecret != null &&
      qrisNotifySecret!.length >= 24;
  bool get qrisDynamicEnabled =>
      qrisIntegrationConfigured && store.settings()['qrisAutoEnabled'] == true;
  final _sessions = <String, ({String user, String role, DateTime expires})>{};
  final _attempts = <String, ({DateTime until, int count})>{};
  String _clientAddress(HttpRequest request, {String fallback = 'unknown'}) {
    final remote = request.connectionInfo?.remoteAddress;
    final forwarded = request.headers.value('CF-Connecting-IP')?.trim();
    // Trust Cloudflare's client address only when the TCP peer is local. The
    // API is loopback-bound behind cloudflared on production.
    if (remote?.isLoopback == true &&
        forwarded != null &&
        InternetAddress.tryParse(forwarded) != null) {
      return forwarded;
    }
    return remote?.address ?? fallback;
  }

  Json? _account(String user) {
    final saved = store
        .credentials()
        .where((account) => account['user'] == user)
        .firstOrNull;
    if (saved != null) return saved;
    if (!accounts.containsKey(user)) return null;
    return {
      'user': user,
      'role': accounts[user],
      'active': true,
      'display': user,
    };
  }

  Map<String, Json> _allAccounts() => {
    for (final user in accounts.keys) user: _account(user)!,
    for (final record in store.credentials()) record['user'] as String: record,
  };

  Json _publicAccount(Json row) => {
    for (final field in [
      'user',
      'display',
      'role',
      'active',
      'station',
      'updatedAt',
      'createdAt',
    ])
      field: row[field],
  };

  Future<List<int>> _passwordBytes(String password, String salt) =>
      Isolate.run(() async {
        final kdf = Pbkdf2(
          macAlgorithm: Hmac.sha256(),
          iterations: 600000,
          bits: 256,
        );
        final key = await kdf.deriveKey(
          secretKey: SecretKey(utf8.encode(password)),
          nonce: base64Url.decode(salt),
        );
        return key.extractBytes();
      });

  Future<bool> _checkPassword(Json? account, Object? password) async {
    if (account == null ||
        account['active'] != true ||
        password is! String ||
        password.length > 200) {
      return false;
    }
    final expected = account['passwordHash'] as String?;
    if (expected == null) {
      return _constantTimeTextEquals(
        password,
        passwords[account['user'] as String?],
      );
    }
    final calculated = await _passwordBytes(
      password,
      account['salt'] as String,
    );
    final target = base64Url.decode(expected);
    if (calculated.length != target.length) return false;
    var mismatch = 0;
    for (var i = 0; i < target.length; i++) {
      mismatch |= calculated[i] ^ target[i];
    }
    return mismatch == 0;
  }

  Future<Json> _digest(String password) async {
    final salt = base64Url.normalize(newToken());
    return {
      'salt': salt,
      'passwordHash': base64Url.encode(await _passwordBytes(password, salt)),
    };
  }

  String? _station(Json account) {
    final role = account['role'];
    if (role == 'owner') return null;
    final choices = (store.settings()['stations'] as List).cast<Json>().where(
      (station) => station['kind'] == role && station['active'] == true,
    );
    final assigned = account['station'];
    final station = assigned == null
        ? choices.firstOrNull
        : choices.where((s) => s['name'] == assigned).firstOrNull;
    return station?['name'] as String?;
  }

  Future<void> handle(HttpRequest req) async {
    final r = req.response;
    r.headers.set('X-Content-Type-Options', 'nosniff');
    r.headers.set('X-Frame-Options', 'DENY');
    r.headers.set('Referrer-Policy', 'no-referrer');
    r.headers.set('Strict-Transport-Security', 'max-age=15552000');
    r.headers.set(
      'Permissions-Policy',
      'camera=(self), microphone=(), geolocation=()',
    );
    r.headers.set(
      'Content-Security-Policy',
      "frame-ancestors 'none'; base-uri 'self'; object-src 'none'; form-action 'self'",
    );
    if (devOrigin != null && req.headers.value('Origin') == devOrigin) {
      r.headers.set('Access-Control-Allow-Origin', devOrigin!);
      r.headers.set('Vary', 'Origin');
      r.headers.set(
        'Access-Control-Allow-Headers',
        'Content-Type, Authorization',
      );
      r.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    }
    if (req.method == 'OPTIONS') {
      r.statusCode = HttpStatus.noContent;
      await r.close();
      return;
    }
    final isCameraAlarm =
        req.uri.path.startsWith('/api/camera/alarm/') ||
        req.uri.path.startsWith('/api/camera/dahua/');
    if (isCameraAlarm) {
      stderr.writeln(
        'CCTV alarm masuk: method=${req.method} '
        'contentType=${req.headers.contentType?.mimeType ?? '-'} '
        'contentLength=${req.contentLength}',
      );
    }
    try {
      if (!req.uri.path.startsWith('/api/')) {
        await _static(req);
      } else {
        r.headers.set('Cache-Control', 'no-store');
        final result = await _api(req);
        await store.flush();
        r.headers.contentType = ContentType.json;
        r.write(jsonEncode(result));
        if (isCameraAlarm) stderr.writeln('CCTV alarm diterima: status=200');
      }
    } on ApiError catch (error) {
      if (isCameraAlarm) {
        stderr.writeln(
          'CCTV alarm ditolak: status=${error.status} code=${error.code}',
        );
      }
      try {
        await store.flush();
      } catch (persistError, stack) {
        stderr.writeln(
          'Penyimpanan MySQL gagal: ${persistError.runtimeType}\n$stack',
        );
        r.statusCode = HttpStatus.internalServerError;
        r.headers.contentType = ContentType.json;
        r.write(
          jsonEncode({
            'code': 'server_error',
            'message': 'Hasil belum dikonfirmasi. Periksa status transaksi.',
          }),
        );
        return;
      }
      r.statusCode = error.status;
      r.headers.contentType = ContentType.json;
      r.write(jsonEncode({'code': error.code, 'message': error.message}));
    } on FormatException {
      if (isCameraAlarm) {
        stderr.writeln('CCTV alarm ditolak: status=400 code=invalid_input');
      }
      r.statusCode = 400;
      r.headers.contentType = ContentType.json;
      r.write(
        jsonEncode({
          'code': 'invalid_input',
          'message': 'Format data tidak valid.',
        }),
      );
    } catch (error, stack) {
      stderr.writeln('Kesalahan server: ${error.runtimeType}\n$stack');
      r.statusCode = 500;
      r.headers.contentType = ContentType.json;
      r.write(
        jsonEncode({
          'code': 'server_error',
          'message': 'Hasil belum dikonfirmasi. Periksa status transaksi.',
        }),
      );
    } finally {
      await r.close();
    }
  }

  Future<Json> _body(HttpRequest req, {int maxBytes = 8192}) async {
    final bytes = <int>[];
    await for (final chunk in req.timeout(const Duration(seconds: 12))) {
      if (bytes.length + chunk.length > maxBytes) {
        throw const ApiError(413, 'too_large', 'Data terlalu besar.');
      }
      bytes.addAll(chunk);
    }
    final raw = utf8.decode(bytes);
    if (req.headers.contentType?.mimeType ==
        'application/x-www-form-urlencoded') {
      return Uri.splitQueryString(raw).cast<String, dynamic>();
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Json) throw const FormatException('Expected object');
    return decoded;
  }

  /// Body alarm kamera. Kamera dapat mengirim JSON polos, atau
  /// multipart/form-data berisi bagian JSON alarm plus foto bukti (JPEG/PNG)
  /// bila lampiran gambar diaktifkan di kamera. Hasilnya disamakan dengan
  /// payload JSON: field alarm di level atas, foto sebagai base64 di
  /// 'snapshot' agar jalur penyimpanan foto yang sudah ada tetap dipakai.
  Future<Json> _cameraAlarmBody(HttpRequest req) async {
    final bytes = <int>[];
    Object? readError;
    StackTrace? readStack;
    try {
      await for (final chunk in req.timeout(const Duration(seconds: 12))) {
        if (bytes.length + chunk.length > 8000000) {
          throw const ApiError(413, 'too_large', 'Data terlalu besar.');
        }
        bytes.addAll(chunk);
      }
    } on HttpException catch (error, stack) {
      // Kamera/koneksi kadang memutus body multipart di tengah foto
      // (teramati 2 Jan 2027: contentLength 40-64 KB, koneksi tertutup
      // sebelum body utuh). Byte yang sudah diterima jangan dibuang:
      // bagian event JSON biasanya tiba lebih dulu dan masih bisa
      // diselamatkan di bawah, walau foto buktinya tidak utuh.
      readError = error;
      readStack = stack;
    } on TimeoutException catch (error, stack) {
      readError = error;
      readStack = stack;
    }
    final contentType = req.headers.contentType;
    if (contentType?.mimeType == 'multipart/form-data') {
      final boundary = contentType?.parameters['boundary'];
      if (boundary == null || boundary.isEmpty) {
        throw const FormatException('Multipart tanpa boundary');
      }
      final parsed = _parseMultipartAlarm(bytes, boundary);
      if (readError != null) {
        final events = parsed['event_list'];
        if (events is List && events.isNotEmpty) {
          stderr.writeln(
            'CCTV alarm multipart terputus: diterima=${bytes.length} '
            'dari contentLength=${req.contentLength}; event diselamatkan '
            'dari bagian yang utuh, foto tidak utuh tidak disimpan.',
          );
          return parsed;
        }
        Error.throwWithStackTrace(readError, readStack ?? StackTrace.current);
      }
      return parsed;
    }
    if (readError != null) {
      Error.throwWithStackTrace(readError, readStack ?? StackTrace.current);
    }
    final raw = utf8.decode(bytes);
    if (contentType?.mimeType == 'application/x-www-form-urlencoded') {
      return Uri.splitQueryString(raw).cast<String, dynamic>();
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Json) throw const FormatException('Expected object');
    return decoded;
  }

  Json _parseMultipartAlarm(List<int> bytes, String boundary) {
    final delimiter = utf8.encode('--$boundary');
    final result = <String, dynamic>{};
    final summary = <String>[];
    var cursor = _indexOfBytes(bytes, delimiter, 0);
    while (cursor >= 0) {
      final segmentStart = cursor + delimiter.length;
      final next = _indexOfBytes(bytes, delimiter, segmentStart);
      if (next < 0) break;
      var segment = bytes.sublist(segmentStart, next);
      cursor = next;
      // Segmen penutup diawali '--'; abaikan.
      if (segment.length >= 2 && segment[0] == 0x2d && segment[1] == 0x2d) {
        continue;
      }
      // Buang CRLF pembuka dan CRLF penutup segmen.
      if (segment.length >= 2 && segment[0] == 0x0d && segment[1] == 0x0a) {
        segment = segment.sublist(2);
      } else if (segment.isNotEmpty && segment[0] == 0x0a) {
        segment = segment.sublist(1);
      }
      if (segment.length >= 2 &&
          segment[segment.length - 2] == 0x0d &&
          segment[segment.length - 1] == 0x0a) {
        segment = segment.sublist(0, segment.length - 2);
      } else if (segment.isNotEmpty && segment[segment.length - 1] == 0x0a) {
        segment = segment.sublist(0, segment.length - 1);
      }
      var split = _indexOfBytes(segment, const [0x0d, 0x0a, 0x0d, 0x0a], 0);
      var headerLength = 4;
      if (split < 0) {
        split = _indexOfBytes(segment, const [0x0a, 0x0a], 0);
        headerLength = 2;
      }
      if (split < 0) continue;
      final headers = latin1.decode(segment.sublist(0, split)).toLowerCase();
      final body = segment.sublist(split + headerLength);
      final name = RegExp(
        r'(?:^|;)\s*name="([^"]*)"',
      ).firstMatch(headers)?.group(1);
      final filename = RegExp(
        r'(?:^|;)\s*filename="([^"]*)"',
      ).firstMatch(headers)?.group(1);
      final partType = RegExp(
        r'content-type:\s*([^\r\n;]+)',
      ).firstMatch(headers)?.group(1)?.trim();
      summary.add('${name ?? '-'}:${partType ?? '-'}:${body.length}');
      final isImage =
          (partType != null && partType.startsWith('image/')) ||
          (filename != null &&
              RegExp(r'\.(jpe?g|png)$').hasMatch(filename)) ||
          (body.length >= 3 &&
              body[0] == 0xff &&
              body[1] == 0xd8 &&
              body[2] == 0xff) ||
          (body.length >= 4 &&
              body[0] == 0x89 &&
              body[1] == 0x50 &&
              body[2] == 0x4e &&
              body[3] == 0x47);
      if (isImage) {
        if (result['snapshot'] == null && body.length >= 100) {
          result['snapshot'] = base64Encode(body);
        }
        continue;
      }
      final text = utf8.decode(body, allowMalformed: true).trim();
      if (text.isEmpty) continue;
      if (text.startsWith('{')) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is Json) {
            decoded.forEach((key, value) {
              if (key == 'snapshot' && result.containsKey('snapshot')) return;
              result[key] = value;
            });
            continue;
          }
        } on FormatException {
          // Bukan JSON utuh; perlakukan sebagai field teks di bawah.
        }
      }
      if (text.startsWith('[') && name != null) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is List) {
            result.putIfAbsent(name, () => decoded);
            continue;
          }
        } on FormatException {
          // Bukan JSON utuh; perlakukan sebagai field teks di bawah.
        }
      }
      if (name != null) {
        result.putIfAbsent(name, () => text);
      } else if (text.contains('=')) {
        try {
          Uri.splitQueryString(text).forEach((key, value) {
            result.putIfAbsent(key, () => value);
          });
        } on FormatException {
          // Abaikan bagian yang tidak terbaca.
        }
      }
    }
    stderr.writeln('CCTV alarm multipart: parts=${summary.join(',')}');
    // Samakan alias identitas bila kamera memakai nama field lain.
    result.putIfAbsent('device_name', () => result['deviceName']);
    result.putIfAbsent('ip', () => result['device_ip']);
    result.putIfAbsent('mac', () => result['device_mac'] ?? result['mac_address']);
    result.removeWhere((key, value) => value == null);
    // Bila alarm datang sebagai field lepas (tanpa event_list), susun satu
    // event dari field tersebut agar jalur pencatatan yang sama dipakai.
    if (result['event_list'] is! List) {
      final eventType =
          result['event_type'] ?? result['eventType'] ?? result['type'];
      final dateTime =
          result['dateTime'] ??
          result['date_time'] ??
          result['time'] ??
          result['timestamp'];
      if (eventType is String && dateTime is String) {
        result['event_list'] = [
          {
            'event_type': eventType,
            'dateTime': dateTime,
            if (result['direction'] != null)
              'direction': result['direction'],
            if (result['obj_num'] != null) 'obj_num': result['obj_num'],
            if (result['track_id'] != null) 'track_id': result['track_id'],
            if (result['camera'] != null) 'camera': result['camera'],
          },
        ];
      }
    }
    // obj_num dari form field datang sebagai teks; ubah ke angka.
    final events = result['event_list'];
    if (events is List) {
      for (final event in events) {
        if (event is Json && event['obj_num'] is String) {
          final parsed = int.tryParse(event['obj_num'] as String);
          if (parsed != null) event['obj_num'] = parsed;
        }
      }
    }
    return result;
  }

  int _indexOfBytes(List<int> haystack, List<int> needle, int start) {
    if (needle.isEmpty) return start;
    for (var i = start; i + needle.length <= haystack.length; i++) {
      var matched = true;
      for (var j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          matched = false;
          break;
        }
      }
      if (matched) return i;
    }
    return -1;
  }

  String _text(Json body, String key, {int min = 1, int max = 150}) {
    final value = body[key];
    if (value is! String || value.trim().length < min || value.length > max) {
      throw const ApiError(422, 'invalid_input', 'Periksa kembali isian.');
    }
    return value.trim();
  }

  Future<Object?> _api(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    if (method == 'GET' && path == '/api/status') return {'ok': true};
    if (method == 'POST' && path.startsWith('/api/camera/alarm/')) {
      final supplied = path.substring('/api/camera/alarm/'.length);
      if (cameraToken == null ||
          cameraToken!.length < 32 ||
          !_constantTimeTextEquals(supplied, cameraToken)) {
        throw const ApiError(
          403,
          'forbidden',
          'Sumber kamera belum terdaftar.',
        );
      }
      final alarmMime = req.headers.contentType?.mimeType;
      if (alarmMime != 'application/json' &&
          alarmMime != 'multipart/form-data') {
        throw const ApiError(
          415,
          'unsupported_media_type',
          'Alarm kamera harus dikirim sebagai JSON atau multipart.',
        );
      }
      return store.recordVigiAlarm(await _cameraAlarmBody(req));
    }
    if (method == 'POST' && path.startsWith('/api/camera/dahua/')) {
      final supplied = path.substring('/api/camera/dahua/'.length);
      if (cameraToken == null ||
          cameraToken!.length < 32 ||
          !_constantTimeTextEquals(supplied, cameraToken)) {
        throw const ApiError(403, 'forbidden', 'Sumber kamera belum terdaftar.');
      }
      return store.recordDahuaAlarm(await _cameraAlarmBody(req));
    }
    if (method == 'POST' && path == '/api/camera/events') {
      if (cameraToken == null ||
          cameraToken!.length < 24 ||
          !_constantTimeTextEquals(
            req.headers.value(HttpHeaders.authorizationHeader),
            'Bearer $cameraToken',
          )) {
        throw const ApiError(
          403,
          'forbidden',
          'Sumber kamera belum terdaftar.',
        );
      }
      return store.recordCamera(await _body(req));
    }
    if (method == 'POST' && path == '/api/payments/notiflow') {
      final input = await _body(req);
      final auth = req.headers.value(HttpHeaders.authorizationHeader);
      final headerSecret =
          req.headers.value('x-secret') ?? req.headers.value('x-dana-secret');
      final bodySecret = input['secret'] ?? input['key'] ?? input['token'];
      final authorized =
          qrisIntegrationConfigured &&
          (_constantTimeTextEquals(auth, 'Bearer $qrisNotifySecret') ||
              _constantTimeTextEquals(auth, qrisNotifySecret) ||
              _constantTimeTextEquals(headerSecret, qrisNotifySecret) ||
              _constantTimeTextEquals(bodySecret, qrisNotifySecret));
      if (!authorized) {
        throw const ApiError(
          401,
          'webhook_unauthorized',
          'Secret Notiflow tidak cocok.',
        );
      }
      final direction = (input['direction'] ?? '')
          .toString()
          .trim()
          .toUpperCase();
      if (direction == 'OUT' || direction == 'DEBIT') {
        return {'ok': true, 'ignored': true};
      }
      final text = [
        input['title'],
        input['not_title'],
        input['text'],
        input['not_text'],
        input['message'],
        input['content'],
        input['notification'],
        input['not_body'],
        input['body'],
      ].whereType<String>().join(' ');
      final lower = text.toLowerCase();
      final outgoing = RegExp(
        r'berhasil dikirim|mengirim uang|kirim uang|kamu telah membayar|pembayaran ke',
      ).hasMatch(lower);
      if (outgoing) return {'ok': true, 'ignored': true};
      final incoming =
          direction == 'IN' ||
          direction == 'CREDIT' ||
          RegExp(
            r'menerima|diterima|uang masuk|pembayaran masuk|qris berhasil|received|incoming payment|money received',
          ).hasMatch(lower);
      if (!incoming) {
        throw const ApiError(
          422,
          'notification_not_incoming',
          'Notifikasi bukan konfirmasi dana masuk.',
        );
      }
      int? parseAmount(Object? value) {
        if (value == null) return null;
        var cleaned = value.toString().trim().replaceAll(
          RegExp(r'[\s.,]+$'),
          '',
        );
        if (RegExp(r'[.,]00$').hasMatch(cleaned)) {
          cleaned = cleaned.substring(0, cleaned.length - 3);
        }
        final digits = cleaned.replaceAll(RegExp(r'[^0-9]'), '');
        return digits.isEmpty ? null : int.tryParse(digits);
      }

      final rawAmount = input['amount'];
      var amount = parseAmount(rawAmount);
      if (amount == null || amount <= 0) {
        final match = RegExp(
          r'Rp\.?\s*([0-9][0-9.,]*)',
          caseSensitive: false,
        ).firstMatch(text);
        amount = parseAmount(match?.group(1));
      }
      if (amount == null || amount <= 0) {
        throw const ApiError(
          422,
          'notification_amount_missing',
          'Nominal tidak ditemukan di notifikasi.',
        );
      }
      return store.settleQrisNotification(amount, 'Notiflow');
    }
    if (method == 'POST' && path == '/api/login') {
      final body = await _body(req);
      final user = _text(body, 'user', max: 40).toLowerCase();
      final now = DateTime.now();
      _attempts.removeWhere((_, attempt) => now.isAfter(attempt.until));
      final address = _clientAddress(req, fallback: 'local');
      final attempt = _attempts[address];
      if (attempt != null && attempt.count >= 8) {
        throw const ApiError(
          429,
          'limited',
          'Terlalu banyak percobaan. Coba kembali dalam satu menit.',
        );
      }
      final account = _account(user);
      final correct = await _checkPassword(account, body['password']);
      if (!correct ||
          account!['active'] != true ||
          !identical(account, _account(user)) &&
              store.credentials().any((row) => row['user'] == user)) {
        final latest = _attempts[address];
        _attempts[address] = (
          count: (latest?.count ?? 0) + 1,
          until: latest?.until ?? now.add(const Duration(minutes: 1)),
        );
        if (_attempts.length > 10000) _attempts.remove(_attempts.keys.first);
        throw const ApiError(
          401,
          'invalid_login',
          'Nama pengguna atau kata sandi salah.',
        );
      }
      _attempts.remove(address);
      _sessions.removeWhere((_, session) => now.isAfter(session.expires));
      final token = newToken();
      final role = account['role'] as String;
      _sessions[token] = (
        user: user,
        role: role,
        expires: now.add(const Duration(hours: 8)),
      );
      return {
        'token': token,
        'user': user,
        'role': role,
        'display': account['display'],
        'station': _station(account),
      };
    }
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    final token = auth != null && auth.startsWith('Bearer ')
        ? auth.substring(7)
        : null;
    final session = _sessions[token];
    if (session == null || DateTime.now().isAfter(session.expires)) {
      _sessions.remove(token);
      throw const ApiError(
        401,
        'session_required',
        'Sesi berakhir. Masuk kembali.',
      );
    }
    final account = _account(session.user);
    if (account == null ||
        account['active'] != true ||
        account['role'] != session.role) {
      _sessions.remove(token);
      throw const ApiError(
        401,
        'session_required',
        'Akses akun berubah. Masuk kembali.',
      );
    }
    if (session.role != 'owner' &&
        _station(account) == null &&
        path != '/api/logout' &&
        path != '/api/account/password') {
      throw const ApiError(
        403,
        'station_inactive',
        'Stasiun tidak aktif. Hubungi Owner.',
      );
    }
    void require(String role) {
      if (session.role != role) {
        throw const ApiError(
          403,
          'forbidden',
          'Akun Anda tidak memiliki akses ke tindakan ini.',
        );
      }
    }

    if (method == 'POST' && path == '/api/logout') {
      _sessions.remove(token);
      return {'ok': true};
    }
    if (method == 'POST' && path == '/api/account/password') {
      final input = await _body(req);
      final updated = _text(input, 'newPassword', min: 14, max: 150);
      if (!await _checkPassword(account, input['oldPassword'])) {
        throw const ApiError(
          422,
          'invalid_password',
          'Kata sandi saat ini tidak sesuai.',
        );
      }
      final digest = await _digest(updated);
      if (_account(session.user)?['passwordHash'] != account['passwordHash'] ||
          _account(session.user)?['active'] != account['active']) {
        throw const ApiError(
          409,
          'account_changed',
          'Akun berubah. Masuk kembali.',
        );
      }
      store.saveUser({..._account(session.user)!, ...digest}, session.user);
      _sessions.removeWhere((_, entry) => entry.user == session.user);
      return {'ok': true};
    }
    if (method == 'GET' && path == '/api/settings') {
      final settings = store.settings();
      if (session.role != 'owner') {
        settings.remove('cashVarianceTolerance');
      }
      return {
        ...settings,
        'qrisIntegrationConfigured': qrisIntegrationConfigured,
        'qrisStaticConfigured':
            qrisStatic != null && qrisStatic!.trim().isNotEmpty,
        'qrisDynamicEnabled': qrisDynamicEnabled,
        if (session.role == 'owner' || session.role == 'loket')
          'qrisStaticPayload': qrisStatic,
      };
    }
    if (method == 'GET' && path == '/api/shifts/current') {
      require('loket');
      final station = _station(account)!;
      final shift = store.currentShift(station);
      return {'shift': store.cashierShiftSummary(shift)};
    }
    if (method == 'POST' && path == '/api/shifts/open') {
      require('loket');
      final shift = store.openShift(
        await _body(req),
        session.user,
        _station(account)!,
      );
      return store.cashierShiftSummary(shift)!;
    }
    if (method == 'POST' && path == '/api/shifts/close') {
      require('loket');
      final input = await _body(req);
      final station = _station(account)!;
      final closed = store.closeShift(input, session.user, station);
      return store.cashierShiftSummary(closed)!;
    }
    if (method == 'GET' && path == '/api/shifts/alerts') {
      require('owner');
      return store.shiftAlerts();
    }
    if (method == 'GET' && path == '/api/shifts/reports') {
      require('owner');
      final from = req.uri.queryParameters['from'] ?? '';
      final to = req.uri.queryParameters['to'] ?? '';
      if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(from) ||
          !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(to) ||
          from.compareTo(to) > 0) {
        throw const ApiError(
          422,
          'invalid_period',
          'Periode laporan tidak valid.',
        );
      }
      return store.shiftReports(from, to);
    }
    if (method == 'POST' && path == '/api/settings') {
      require('owner');
      return store.saveSettings(await _body(req), session.user);
    }
    if (method == 'GET' && path == '/api/camera/sources') {
      require('owner');
      return {'sources': store.settings()['cameraSources'] ?? <Json>[]};
    }
    if (method == 'POST' && path == '/api/camera/sources') {
      require('owner');
      return store.saveCameraSources(await _body(req), session.user);
    }
    if (method == 'POST' && path == '/api/camera/reid/correct') {
      require('owner');
      return store.correctCameraReid(await _body(req), session.user);
    }
    if (method == 'POST' && path == '/api/camera/labels') {
      require('owner');
      return store.recordCameraLabelledPair(await _body(req), session.user);
    }
    if (method == 'GET' && path == '/api/camera/tests') {
      require('owner');
      return {'runs': store.cameraTestRuns()};
    }
    if (method == 'POST' && path == '/api/camera/tests/start') {
      require('owner');
      return store.startCameraTest(await _body(req), session.user);
    }
    if (method == 'POST' && path == '/api/camera/tests/finish') {
      require('owner');
      return store.finishCameraTest(await _body(req), session.user);
    }
    if (method == 'POST' && path == '/api/camera/tests/cancel') {
      require('owner');
      return store.cancelCameraTest(await _body(req), session.user);
    }
    if (method == 'GET' && path == '/api/settings/history') {
      require('owner');
      return store.tariffHistory();
    }
    if (method == 'GET' && path == '/api/admin/audit') {
      require('owner');
      return store.audit();
    }
    if (method == 'GET' && path == '/api/admin/backups') {
      require('owner');
      return store.backups();
    }
    if (method == 'POST' && path == '/api/admin/backup') {
      require('owner');
      return {'file': await store.backup(session.user)};
    }
    if (method == 'GET' && path == '/api/corrections') {
      require('owner');
      return store.corrections();
    }
    if (method == 'POST' && path == '/api/admin/correction') {
      require('owner');
      final input = await _body(req);
      final record = store.requestCorrection(
        _text(input, 'number'),
        session.user,
        _text(input, 'reason', min: 8, max: 400),
      );
      return record;
    }
    if (method == 'GET' && path == '/api/admin/users') {
      require('owner');
      return _allAccounts().values.map(_publicAccount).toList();
    }
    if (method == 'POST' && path == '/api/admin/users') {
      require('owner');
      final input = await _body(req);
      final user = _text(input, 'user', max: 40).toLowerCase();
      final role = input['role'];
      final active = input['active'];
      final station = input['station'];
      final display = _text(input, 'display', max: 80);
      if (!RegExp(r'^[a-z0-9._-]{2,40}$').hasMatch(user) ||
          !accounts.containsValue(role) ||
          active is! bool ||
          (station != null &&
              (role == 'owner' ||
                  !(store.settings()['stations'] as List).cast<Json>().any(
                    (s) => s['name'] == station && s['kind'] == role,
                  )))) {
        throw const ApiError(
          422,
          'invalid_account',
          'Periksa peran, nama pengguna, dan stasiun akun.',
        );
      }
      final before = _account(user);
      if (input['newAccount'] == true && before != null) {
        throw const ApiError(
          409,
          'account_exists',
          'Nama pengguna sudah terdaftar.',
        );
      }
      final password = input['password'];
      final hasPassword = password is String && password.isNotEmpty;
      if ((before == null || hasPassword) &&
          (password is! String ||
              password.length < 14 ||
              password.length > 150)) {
        throw const ApiError(
          422,
          'weak_password',
          'Kata sandi baru minimal 14 karakter.',
        );
      }
      final digest = hasPassword
          ? await _digest(password)
          : <String, dynamic>{};
      final all = _allAccounts();
      if (input['newAccount'] == true && all.containsKey(user)) {
        throw const ApiError(
          409,
          'account_exists',
          'Nama pengguna sudah terdaftar.',
        );
      }
      final updated = <String, dynamic>{
        ...?all[user],
        'user': user,
        'role': role,
        'display': display,
        'active': active,
        'station': station,
        ...digest,
      };
      all[user] = updated;
      if (!all.values.any(
        (row) => row['role'] == 'owner' && row['active'] == true,
      )) {
        throw const ApiError(
          422,
          'last_owner',
          'Minimal satu akun Owner harus aktif.',
        );
      }
      store.saveUser(updated, session.user);
      _sessions.removeWhere((_, entry) => entry.user == user);
      return _publicAccount(updated);
    }
    if (method == 'GET' && path == '/api/history') {
      if (session.role == 'loket' &&
          store.currentShift(_station(account)!) == null) {
        throw const ApiError(
          403,
          'shift_required',
          'Buka shift untuk melihat riwayat transaksi loket.',
        );
      }
      return store.list(session.role, session.user);
    }
    if (method == 'POST' && path == '/api/sales') {
      require('loket');
      return store.create(
        await _body(req),
        session.user,
        station: _station(account),
      );
    }
    if (method == 'POST' && path == '/api/sales/cart') {
      require('loket');
      final input = await _body(req, maxBytes: 1600000);
      if (input['method'] == 'qris' && !qrisDynamicEnabled) {
        if (store.settings()['qrisAutoEnabled'] == true) {
          throw const ApiError(
            503,
            'qris_unconfigured',
            'Integrasi QRIS otomatis belum dikonfigurasi di server.',
          );
        }
      }
      return store.createCart(input, session.user, station: _station(account));
    }
    if (method == 'POST' && path == '/api/sales/print') {
      require('loket');
      final input = await _body(req);
      return store.recordPrint(
        _text(input, 'number'),
        session.user,
        _text(input, 'result', max: 20),
        requestKey: input['requestKey'] is String
            ? _text(input, 'requestKey', max: 80)
            : null,
      );
    }
    if (method == 'GET' && path == '/api/sales/status') {
      require('loket');
      return store.saleStatus(
        req.uri.queryParameters['requestId'] ?? '',
        session.user,
      );
    }
    if (method == 'GET' && path == '/api/sales/cart/status') {
      require('loket');
      return store.saleCartStatus(
        req.uri.queryParameters['orderId'] ?? '',
        session.user,
      );
    }
    if (method == 'GET' && path == '/api/sales/receipt') {
      require('loket');
      return store.receipt(
        req.uri.queryParameters['number'] ?? '',
        session.user,
      );
    }
    if (method == 'GET' && path == '/api/payments/proof') {
      require('owner');
      return store.paymentProof(req.uri.queryParameters['number'] ?? '');
    }
    if (method == 'POST' && path == '/api/payments/verify') {
      require('owner');
      final body = await _body(req);
      return store.verifyPayment(
        _text(body, 'number'),
        session.user,
        _text(body, 'evidence', min: 8, max: 300),
      );
    }
    if (method == 'POST' && path == '/api/payments/status') {
      require('owner');
      final input = await _body(req);
      return store.markPayment(
        _text(input, 'number'),
        session.user,
        _text(input, 'action', max: 20),
        _text(input, 'reason', min: 8, max: 300),
      );
    }
    if (method == 'GET' && path == '/api/scans') {
      if (session.role != 'owner' && session.role != 'validasi') {
        throw const ApiError(
          403,
          'forbidden',
          'Akun Anda tidak memiliki akses ke riwayat pemindaian.',
        );
      }
      return store.scansFor(session.role, session.user);
    }
    if (method == 'POST' && path == '/api/tickets/check') {
      require('validasi');
      return store.checkTicket(
        _text(await _body(req), 'token'),
        session.user,
        _station(account),
      );
    }
    if (method == 'POST' && path == '/api/tickets/admit') {
      require('validasi');
      final body = await _body(req);
      final station = _station(account);
      if (body['allPresent'] != true) {
        const error = ApiError(
          422,
          'group_incomplete',
          'Seluruh anggota rombongan harus hadir.',
        );
        store.recordRejection(session.user, station, 'admit', error);
        throw error;
      }
      return store.admitTicket(
        _text(body, 'token'),
        _text(body, 'requestId', min: 16, max: 80),
        session.user,
        station,
      );
    }
    if (method == 'GET' && path == '/api/summary') {
      require('owner');
      final query = req.uri.queryParameters;
      return store.summary(
        query['period'] ?? 'today',
        fromDate: query['from'],
        toDate: query['to'],
        type: query['type'],
        status: query['status'],
        station: query['station'],
        cashier: query['cashier'],
        method: query['method'],
      );
    }
    if (method == 'GET' && path == '/api/camera/image') {
      require('owner');
      final file = store.cameraImageFile(req.uri.queryParameters['id'] ?? '');
      if (file == null) {
        throw const ApiError(404, 'image_not_found', 'Foto bukti tidak ada.');
      }
      return {'image': base64Encode(file.readAsBytesSync())};
    }
    if (method == 'GET' && path == '/api/camera/summary') {
      require('owner');
      final query = req.uri.queryParameters;
      return {
        ...store.cameraSummary(
          query['period'] ?? 'today',
          fromDate: query['from'],
          toDate: query['to'],
          sourceFilter: query['source'],
        ),
        'integration': {
          'configured': cameraToken != null && cameraToken!.length >= 24,
        },
        'streams': [
          for (final stream in cameraStreams)
            {
              'name': stream['name'],
              if (_validCameraUrl(stream['url'] ?? '')) 'url': stream['url'],
            },
        ],
      };
    }
    throw const ApiError(404, 'not_found', 'Halaman tidak ditemukan.');
  }

  Future<void> _static(HttpRequest req) async {
    final r = req.response;
    final segments = req.uri.pathSegments.where(
      (segment) => segment.isNotEmpty,
    );
    if (req.method != 'GET' ||
        segments.any(
          (s) => !RegExp(r'^[\w.-]+$').hasMatch(s) || s == '..' || s == '.',
        )) {
      r.statusCode = 404;
      return;
    }
    final file = File(
      'build/web/${segments.isEmpty ? 'index.html' : segments.join('/')}',
    );
    if (!file.existsSync()) {
      r.statusCode = 404;
      r.write('Build web belum tersedia. Jalankan flutter build web.');
      return;
    }
    final mime = switch (file.path.split('.').last) {
      'html' => 'text/html',
      'js' || 'mjs' => 'application/javascript',
      'json' => 'application/json',
      'wasm' => 'application/wasm',
      'png' => 'image/png',
      'jpg' || 'jpeg' => 'image/jpeg',
      'svg' => 'image/svg+xml',
      'otf' => 'font/otf',
      'ttf' => 'font/ttf',
      _ => 'application/octet-stream',
    };
    r.headers.contentType = ContentType.parse(mime);
    r.headers.set('Cache-Control', 'no-cache');
    await r.addStream(file.openRead());
  }
}

bool _validCameraUrl(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      (uri.scheme == 'rtsp' ||
          uri.scheme == 'rtsps' ||
          uri.scheme == 'http' ||
          uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}
