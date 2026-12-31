import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:mysql1/mysql1.dart';

typedef Json = Map<String, dynamic>;

String _mysqlText(Object? value) => switch (value) {
  String text => text,
  Blob blob => blob.toString(),
  _ => throw const FormatException('MySQL returned a non-text value.'),
};

String mysqlRecordKey(String type, Json row, int index) => switch (type) {
  'tickets' => row['number']?.toString() ?? '$index',
  'users' => row['user']?.toString() ?? '$index',
  'cameraAlerts' => row['id']?.toString() ?? '$index',
  'corrections' || 'shifts' => row['id']?.toString() ?? '$index',
  _ => index.toString().padLeft(12, '0'),
};

class MySqlRecordChange {
  const MySqlRecordChange(this.type, this.key, this.position, this.value);

  final String type;
  final String key;
  final int position;
  final Json? value;
  String get compoundKey => '$type\u0000$key';
}

class MySqlPersistence {
  MySqlPersistence._(
    this._connection, {
    required this.host,
    required this.port,
    required this.database,
    required this.user,
    required this.password,
    required this.dumpExecutable,
  });

  MySqlConnection _connection;
  final String host;
  final int port;
  final String database;
  final String user;
  final String password;
  final String dumpExecutable;
  final Map<String, Map<String, _StoredRecord>> _stored = {};
  final Map<String, String> _proofVersions = {};
  Future<void> _saveTail = Future<void>.value();
  Future<void>? _reconnecting;

  ConnectionSettings get _settings => ConnectionSettings(
    host: host,
    port: port,
    db: database,
    user: user,
    password: password,
    timeout: const Duration(seconds: 8),
  );

  bool _isConnectionFailure(Object error) =>
      error is SocketException ||
      error is TimeoutException ||
      error is HandshakeException ||
      error is StateError;

  Future<void> _reconnect() {
    final active = _reconnecting;
    if (active != null) return active;
    late final Future<void> attempt;
    attempt =
        () async {
          try {
            await _connection.close();
          } catch (_) {}
          _connection = await MySqlConnection.connect(_settings);
        }().whenComplete(() {
          if (identical(_reconnecting, attempt)) _reconnecting = null;
        });
    _reconnecting = attempt;
    return attempt;
  }

  Future<T> _withReconnect<T>(
    Future<T> Function(MySqlConnection connection) operation,
  ) async {
    try {
      return await operation(_connection);
    } catch (error) {
      // SQL errors are real failures and must not be hidden by a retry.
      if (error is MySqlException || !_isConnectionFailure(error)) rethrow;
      await _reconnect();
      return operation(_connection);
    }
  }

  static Future<MySqlPersistence> connect({
    required String host,
    required int port,
    required String database,
    required String user,
    required String password,
    required String dumpExecutable,
  }) async {
    final connection = await MySqlConnection.connect(
      ConnectionSettings(
        host: host,
        port: port,
        db: database,
        user: user,
        password: password,
        timeout: const Duration(seconds: 8),
      ),
    );
    final persistence = MySqlPersistence._(
      connection,
      host: host,
      port: port,
      database: database,
      user: user,
      password: password,
      dumpExecutable: dumpExecutable,
    );
    try {
      await persistence._load();
      return persistence;
    } catch (_) {
      await connection.close();
      rethrow;
    }
  }

  bool get isEmpty => _stored.isEmpty;

  Future<Json?> loadState() async {
    if (_stored.isEmpty) {
      final proofs = await _withReconnect(
        (connection) =>
            connection.query('SELECT COUNT(*) FROM app_payment_proofs'),
      );
      if (int.parse(proofs.first[0].toString()) != 0) {
        throw StateError('Bukti pembayaran ada tanpa data transaksi MySQL.');
      }
      return null;
    }
    if (_stored['settings']?['main'] == null) {
      throw StateError('Record MySQL tidak lengkap: pengaturan utama hilang.');
    }
    List<Json> rows(String type) => [
      for (final record
          in (_stored[type] ?? {}).values.toList()
            ..sort((a, b) => a.position.compareTo(b.position)))
        record.value as Json,
    ];
    final settings = _stored['settings']?['main'];
    final shiftPin = _stored['shiftPin']?['main'];
    return {
      'tickets': rows('tickets'),
      'camera': rows('camera'),
      'cameraAlerts': rows('cameraAlerts'),
      'settings': settings == null ? <String, dynamic>{} : settings.value,
      'users': rows('users'),
      'audit': rows('audit'),
      'scans': rows('scans'),
      'corrections': rows('corrections'),
      'tariffHistory': rows('tariffHistory'),
      'shifts': rows('shifts'),
      if (shiftPin != null) 'shiftPin': shiftPin.value,
    };
  }

  Future<void> saveState(Json state) {
    final next = _saveTail
        .catchError((Object _) {})
        .then((_) => _saveState(state));
    _saveTail = next;
    return next;
  }

  Future<void> saveChanges(List<MySqlRecordChange> changes) {
    final next = _saveTail
        .catchError((Object _) {})
        .then((_) => _applyChanges(changes));
    _saveTail = next;
    return next;
  }

  Future<void> _applyChanges(List<MySqlRecordChange> changes) async {
    if (changes.isEmpty) return;
    final writes = <(MySqlRecordChange, String?, String?, String?, String?)>[];
    for (final change in changes) {
      final value = change.value;
      if (value == null) {
        writes.add((change, null, null, null, null));
        continue;
      }
      var persisted = value;
      String? proofImage;
      String? capturedAt;
      String? capturedBy;
      if (change.type == 'tickets' && value['paymentProofImage'] is String) {
        proofImage = value['paymentProofImage'] as String;
        capturedAt = value['paymentProofAt']?.toString() ?? '';
        capturedBy = value['paymentProofBy']?.toString() ?? '';
        persisted = Map<String, dynamic>.of(value)..remove('paymentProofImage');
      }
      writes.add((
        change,
        jsonEncode(persisted),
        proofImage,
        capturedAt,
        capturedBy,
      ));
    }
    await _withReconnect(
      (connection) => connection.transaction((transaction) async {
        for (var start = 0; start < writes.length; start += 8) {
          final batch = writes.skip(start).take(8).toList();
          final deleted = batch.where((row) => row.$2 == null).toList();
          if (deleted.isNotEmpty) {
            final markers = List.filled(deleted.length, '(?, ?)').join(',');
            await transaction.query(
              'DELETE FROM app_records WHERE (record_type, record_key) IN ($markers)',
              [
                for (final row in deleted) ...[row.$1.type, row.$1.key],
              ],
            );
          }
          final upserts = batch.where((row) => row.$2 != null).toList();
          if (upserts.isNotEmpty) {
            final markers = List.filled(
              upserts.length,
              '(?, ?, ?, ?)',
            ).join(',');
            await transaction.query(
              'INSERT INTO app_records (record_type, record_key, position, payload) '
              'VALUES $markers ON DUPLICATE KEY UPDATE '
              'position = VALUES(position), payload = VALUES(payload)',
              [
                for (final row in upserts) ...[
                  row.$1.type,
                  row.$1.key,
                  row.$1.position,
                  row.$2,
                ],
              ],
            );
          }
          final proofs = batch.where((row) => row.$3 != null).toList();
          if (proofs.isNotEmpty) {
            final markers = List.filled(
              proofs.length,
              '(?, ?, ?, ?)',
            ).join(',');
            await transaction.query(
              'INSERT INTO app_payment_proofs '
              '(ticket_number, image, captured_at, captured_by) VALUES $markers '
              'ON DUPLICATE KEY UPDATE image = VALUES(image), '
              'captured_at = VALUES(captured_at), captured_by = VALUES(captured_by)',
              [
                for (final row in proofs) ...[
                  row.$1.key,
                  row.$3,
                  row.$4,
                  row.$5,
                ],
              ],
            );
          }
        }
      }),
    );
    for (final write in writes) {
      final change = write.$1;
      if (write.$2 == null) {
        _stored[change.type]?.remove(change.key);
        continue;
      }
      final persisted = change.value!;
      final storedValue =
          change.type == 'tickets' && persisted['paymentProofImage'] is String
          ? (Map<String, dynamic>.of(persisted)..remove('paymentProofImage'))
          : persisted;
      _stored.putIfAbsent(change.type, () => {})[change.key] = _StoredRecord(
        change.position,
        write.$2!,
        storedValue,
      );
      if (write.$3 != null) {
        _proofVersions[change.key] =
            '${write.$4}\n${write.$5}\n${write.$3!.length}';
      }
    }
  }

  Future<void> _saveState(Json state) async {
    final desired = <String, Map<String, _StoredRecord>>{};
    final changedProofs = <(String, String, String, String)>[];
    void add(String type, String key, int position, Object? value) {
      final previous = _stored[type]?[key];
      desired.putIfAbsent(type, () => {})[key] = _StoredRecord(
        position,
        previous != null && identical(previous.value, value)
            ? previous.payload
            : jsonEncode(value),
        value,
      );
    }

    void addList(String type, Object? raw, {String? idField}) {
      final rows = (raw as List? ?? []).cast<Json>();
      for (var index = 0; index < rows.length; index++) {
        var row = rows[index];
        if (type == 'tickets' && row['paymentProofImage'] is String) {
          final image = row['paymentProofImage'] as String;
          final number = row['number'].toString();
          final capturedAt = row['paymentProofAt']?.toString() ?? '';
          final capturedBy = row['paymentProofBy']?.toString() ?? '';
          final signature = '$capturedAt\n$capturedBy\n${image.length}';
          if (_proofVersions[number] != signature) {
            changedProofs.add((number, image, capturedAt, capturedBy));
          }
          row = Map<String, dynamic>.of(row)..remove('paymentProofImage');
        }
        final key = idField == null
            ? index.toString().padLeft(12, '0')
            : (row[idField]?.toString() ?? index.toString());
        add(type, key, index, row);
      }
    }

    addList('tickets', state['tickets'], idField: 'number');
    addList('camera', state['camera']);
    addList('cameraAlerts', state['cameraAlerts'], idField: 'id');
    add('settings', 'main', 0, state['settings'] ?? <String, dynamic>{});
    addList('users', state['users'], idField: 'user');
    addList('audit', state['audit']);
    addList('scans', state['scans']);
    addList('corrections', state['corrections'], idField: 'id');
    addList('tariffHistory', state['tariffHistory']);
    addList('shifts', state['shifts'], idField: 'id');
    if (state['shiftPin'] != null) {
      add('shiftPin', 'main', 0, state['shiftPin']);
    }

    final inserts = <(String, String, int, String)>[];
    final deletes = <(String, String)>[];
    for (final type in {..._stored.keys, ...desired.keys}) {
      final oldRows = _stored[type] ?? const <String, _StoredRecord>{};
      final newRows = desired[type] ?? const <String, _StoredRecord>{};
      for (final entry in oldRows.entries) {
        if (!newRows.containsKey(entry.key)) deletes.add((type, entry.key));
      }
      for (final entry in newRows.entries) {
        final old = oldRows[entry.key];
        final next = entry.value;
        if (old == null ||
            old.position != next.position ||
            (!identical(old.value, next.value) &&
                old.payload != next.payload)) {
          inserts.add((type, entry.key, next.position, next.payload));
        }
      }
    }
    if (inserts.isEmpty && deletes.isEmpty && changedProofs.isEmpty) return;

    await _withReconnect(
      (connection) => connection.transaction((transaction) async {
        const batchSize = 8;
        for (var start = 0; start < deletes.length; start += batchSize) {
          final batch = deletes.skip(start).take(batchSize).toList();
          final markers = List.filled(batch.length, '(?, ?)').join(',');
          await transaction.query(
            'DELETE FROM app_records WHERE (record_type, record_key) IN ($markers)',
            [
              for (final row in batch) ...[row.$1, row.$2],
            ],
          );
        }
        for (var start = 0; start < inserts.length; start += batchSize) {
          final batch = inserts.skip(start).take(batchSize).toList();
          final markers = List.filled(batch.length, '(?, ?, ?, ?)').join(',');
          await transaction.query(
            'INSERT INTO app_records (record_type, record_key, position, payload) '
            'VALUES $markers ON DUPLICATE KEY UPDATE '
            'position = VALUES(position), payload = VALUES(payload)',
            [
              for (final row in batch) ...[row.$1, row.$2, row.$3, row.$4],
            ],
          );
        }
        for (var start = 0; start < changedProofs.length; start += batchSize) {
          final batch = changedProofs.skip(start).take(batchSize).toList();
          final markers = List.filled(batch.length, '(?, ?, ?, ?)').join(',');
          await transaction.query(
            'INSERT INTO app_payment_proofs '
            '(ticket_number, image, captured_at, captured_by) VALUES $markers '
            'ON DUPLICATE KEY UPDATE image = VALUES(image), '
            'captured_at = VALUES(captured_at), captured_by = VALUES(captured_by)',
            [
              for (final row in batch) ...[row.$1, row.$2, row.$3, row.$4],
            ],
          );
        }
      }),
    );
    _stored
      ..clear()
      ..addAll(desired);
    for (final row in changedProofs) {
      _proofVersions[row.$1] = '${row.$3}\n${row.$4}\n${row.$2.length}';
    }
  }

  Future<Json?> paymentProof(String number) async {
    final rows = await _withReconnect(
      (connection) => connection.query(
        'SELECT ticket_number, image, captured_at, captured_by '
        'FROM app_payment_proofs WHERE ticket_number = ? LIMIT 1',
        [number],
      ),
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return {
      'number': row[0],
      'image': _mysqlText(row[1]),
      'at': row[2],
      'by': row[3],
    };
  }

  Future<Map<String, String>> allPaymentProofs() async {
    final rows = await _withReconnect(
      (connection) => connection.query(
        'SELECT ticket_number, image FROM app_payment_proofs',
      ),
    );
    return {for (final row in rows) _mysqlText(row[0]): _mysqlText(row[1])};
  }

  Future<void> backupTo(String path) async {
    final output = File(path);
    final process = await Process.start(
      dumpExecutable,
      [
        '--no-tablespaces',
        '--single-transaction',
        '--skip-lock-tables',
        '--host=$host',
        '--port=$port',
        '--user=$user',
        database,
        'app_records',
        'app_payment_proofs',
      ],
      environment: {...Platform.environment, 'MYSQL_PWD': password},
      runInShell: Platform.isWindows,
    );
    final sink = output.openWrite();
    final stderrText = StringBuffer();
    final stderrDone = process.stderr
        .transform(utf8.decoder)
        .forEach(stderrText.write);
    try {
      await process.stdout.pipe(sink);
      await stderrDone;
      final code = await process.exitCode;
      if (code != 0) {
        throw StateError('mysqldump gagal (kode $code).');
      }
    } catch (_) {
      await sink.close();
      if (await output.exists()) await output.delete();
      rethrow;
    }
  }

  Future<void> _load() async {
    final result = await _connection.query(
      'SELECT record_type, record_key, position, payload '
      'FROM app_records ORDER BY record_type, position, record_key',
    );
    for (final row in result) {
      final type = row[0] as String;
      final key = row[1] as String;
      final position = int.parse(row[2].toString());
      final payload = _mysqlText(row[3]);
      _stored.putIfAbsent(type, () => {})[key] = _StoredRecord(
        position,
        payload,
        jsonDecode(payload),
      );
    }
    final proofs = await _connection.query(
      'SELECT ticket_number, captured_at, captured_by, OCTET_LENGTH(image) '
      'FROM app_payment_proofs',
    );
    for (final row in proofs) {
      final number = row[0] as String;
      _proofVersions[number] = '${row[1] ?? ''}\n${row[2] ?? ''}\n${row[3]}';
    }
  }

  Future<void> close() => _connection.close();
}

class _StoredRecord {
  const _StoredRecord(this.position, this.payload, this.value);

  final int position;
  final String payload;
  final Object? value;
}
