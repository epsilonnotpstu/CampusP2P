import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import '../api.dart';
import '../identity/fingerprint.dart';

/// Local storage failed. [code] is a fixed identifier, never user data.
class StoreException implements Exception {
  const StoreException(this.code);
  final String code;
  @override
  String toString() => 'StoreException($code)';
}

/// [Store] in one SQLite file, every page encrypted with ChaCha20-Poly1305.
///
/// [SqliteException] prints the failing statement and its parameters, which
/// here means the key or message text. It must never leave this file.
class EncryptedStore implements Store {
  EncryptedStore._(this._db, this._now);

  final Database _db;
  final DateTime Function() _now;
  final _changes = StreamController<Fingerprint>.broadcast();
  bool _closed = false;

  /// Opens or creates the database at [path] with a random 32-byte [key].
  ///
  /// [now] only sets the time shown next to a message.
  static EncryptedStore open({
    required String path,
    required Uint8List key,
    DateTime Function() now = DateTime.now,
  }) {
    _checkKey(key);
    final Database db;
    try {
      db = sqlite3.open(path);
    } on SqliteException {
      throw const StoreException('open-failed');
    }
    return attach(db, key: key, now: now);
  }

  /// Takes over a connection on which nothing has been read yet, and closes it
  /// if it cannot be used. Separate from [open] so that tests can pass a build
  /// without encryption.
  static EncryptedStore attach(
    Database db, {
    required Uint8List key,
    DateTime Function() now = DateTime.now,
  }) {
    try {
      _checkKey(key);
      _unlock(db, key);
      _configure(db);
      _migrate(db);
      return EncryptedStore._(db, now);
    } on SqliteException {
      db.close();
      throw const StoreException('open-failed');
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  static void _checkKey(Uint8List key) {
    if (key.length != 32) throw const StoreException('key-length');
  }

  static void _unlock(Database db, Uint8List key) {
    // A build without encryption ignores unknown pragmas and would go on to
    // write plaintext, so the answers are checked, not just the absence of errors.
    const cipher = 'chacha20';
    if (db.select('PRAGMA cipher').isEmpty ||
        _firstValue(db.select("PRAGMA cipher = '$cipher'")) != cipher) {
      throw const StoreException('no-cipher');
    }
    // "raw:" makes SQLite3MultipleCiphers use the bytes as the key itself
    // instead of stretching the text as a passphrase.
    if (_firstValue(db.select("PRAGMA key = 'raw:${_hex(key)}'")) != 'ok') {
      throw const StoreException('no-cipher');
    }
    db.execute('PRAGMA busy_timeout = 2000');
    // Setting a key never fails; only a read shows whether it is the right one.
    // This must come before anything that could write to the file.
    try {
      db.select('SELECT count(*) FROM sqlite_master');
    } on SqliteException catch (e) {
      const busy = 5, locked = 6, cannotOpen = 14;
      final unavailable = const [busy, locked, cannotOpen].contains(e.resultCode);
      throw StoreException(unavailable ? 'open-failed' : 'wrong-key-or-corrupt');
    }
  }

  static void _configure(Database db) {
    db.execute('PRAGMA temp_store = MEMORY');
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA secure_delete = ON');
    // The cipher also encrypts the pages in the WAL (proved by a test).
    if (_firstValue(db.select('PRAGMA journal_mode = WAL')) != 'wal') {
      throw const StoreException('open-failed');
    }
    // A message is acknowledged once stored, after which the friend never sends
    // it again. It must therefore survive a power cut.
    db.execute('PRAGMA synchronous = FULL');
  }

  static const _migrations = [
    '''
    CREATE TABLE friends (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      fingerprint TEXT NOT NULL UNIQUE,
      cert BLOB NOT NULL,
      name TEXT NOT NULL,
      endpoints TEXT NOT NULL,
      verified INTEGER NOT NULL DEFAULT 0 CHECK (verified IN (0, 1))
    ) STRICT;
    CREATE TABLE messages (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      friend TEXT NOT NULL REFERENCES friends (fingerprint) ON DELETE CASCADE,
      outgoing INTEGER NOT NULL CHECK (outgoing IN (0, 1)),
      id TEXT NOT NULL,
      text TEXT NOT NULL,
      shown_at INTEGER NOT NULL,
      delivered INTEGER NOT NULL DEFAULT 0 CHECK (delivered IN (0, 1)),
      UNIQUE (friend, outgoing, id)
    ) STRICT;
    CREATE INDEX messages_by_friend ON messages (friend, seq);
    CREATE TABLE settings (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    ) STRICT;
    ''',
  ];

  static void _migrate(Database db) => _inTransaction(db, () {
        final version = _firstValue(db.select('PRAGMA user_version')) as int;
        if (version > _migrations.length) {
          throw const StoreException('newer-version');
        }
        _migrations.skip(version).forEach(db.execute);
        db.execute('PRAGMA user_version = ${_migrations.length}');
      });

  @override
  Stream<Fingerprint> get changes => _changes.stream;

  @override
  List<Friend> friends() => _guard(() =>
      [for (final row in _db.select('SELECT * FROM friends ORDER BY seq')) _friendOf(row)]);

  @override
  Friend? friend(Fingerprint fingerprint) => _guard(() => _find(fingerprint));

  @override
  Friend addContact({
    required Uint8List certDer,
    required String name,
    required List<Endpoint> endpoints,
  }) {
    if (certDer.isEmpty || certDer.length > Limits.maxCertBytes) {
      throw const StoreException('cert-size');
    }
    _checkName(name);
    final encoded = _encodeEndpoints(endpoints);
    final fingerprint = fingerprintOf(certDer);
    final saved = _transaction(() {
      _db.execute(
        'INSERT INTO friends (fingerprint, cert, name, endpoints, verified) '
        'VALUES (?, ?, ?, ?, 0) '
        'ON CONFLICT (fingerprint) DO UPDATE SET endpoints = excluded.endpoints',
        [fingerprint, certDer, name, encoded],
      );
      return _find(fingerprint)!;
    });
    _changes.add(fingerprint);
    return saved;
  }

  @override
  void setVerified(Fingerprint fingerprint, bool verified) =>
      _updateFriend(fingerprint, 'verified', verified ? 1 : 0);

  @override
  void setEndpoints(Fingerprint fingerprint, List<Endpoint> endpoints) =>
      _updateFriend(fingerprint, 'endpoints', _encodeEndpoints(endpoints));

  @override
  void rename(Fingerprint fingerprint, String name) {
    _checkName(name);
    _updateFriend(fingerprint, 'name', name);
  }

  @override
  void removeFriend(Fingerprint fingerprint) {
    final removed = _transaction(() {
      _db.execute('DELETE FROM friends WHERE fingerprint = ?', [fingerprint]);
      return _db.updatedRows > 0;
    });
    if (!removed) return;
    _changes.add(fingerprint);
    // Until a checkpoint the WAL still holds the old pages, readable by anyone
    // who later obtains the key.
    _guard(() => _db.execute('PRAGMA wal_checkpoint(TRUNCATE)'));
  }

  @override
  ChatMessage queueOutgoing(Fingerprint friend, String text) {
    _checkText(text);
    final random = Random.secure();
    final id = _hex([for (var i = 0; i < 16; i++) random.nextInt(256)]);
    final saved = _transaction(() {
      _requireVerified(friend);
      return _messageOf(_db.select(
        'INSERT INTO messages (friend, outgoing, id, text, shown_at) '
        'VALUES (?, 1, ?, ?, ?) RETURNING *',
        [friend, id, text, _now().millisecondsSinceEpoch],
      ).single);
    });
    _changes.add(friend);
    return saved;
  }

  @override
  List<ChatMessage> pending(Fingerprint friend, {int limit = -1}) => _guard(() => [
        for (final row in _db.select(
          'SELECT * FROM messages WHERE friend = ? AND outgoing = 1 AND delivered = 0 '
          'ORDER BY seq LIMIT ?', // a negative limit means none
          [friend, limit],
        ))
          _messageOf(row),
      ]);

  @override
  void markDelivered(Fingerprint friend, String id) {
    final changed = _transaction(() {
      _db.execute(
        'UPDATE messages SET delivered = 1 '
        'WHERE friend = ? AND outgoing = 1 AND id = ? AND delivered = 0',
        [friend, id],
      );
      return _db.updatedRows > 0;
    });
    if (changed) _changes.add(friend);
  }

  @override
  bool storeIncoming(Fingerprint friend, String id, String text) {
    if (id.length != 32 || !_messageId.hasMatch(id)) {
      throw const StoreException('bad-id');
    }
    _checkText(text);
    final added = _transaction(() {
      _requireVerified(friend);
      _db.execute(
        'INSERT INTO messages (friend, outgoing, id, text, shown_at) '
        'VALUES (?, 0, ?, ?, ?) ON CONFLICT (friend, outgoing, id) DO NOTHING',
        [friend, id, text, _now().millisecondsSinceEpoch],
      );
      return _db.updatedRows > 0;
    });
    if (added) _changes.add(friend);
    return added;
  }

  @override
  List<ChatMessage> messages(Fingerprint friend, {int limit = 200}) => _guard(() {
        final newestFirst = _db.select(
          'SELECT * FROM messages WHERE friend = ? ORDER BY seq DESC LIMIT ?',
          [friend, limit],
        );
        return [for (final row in newestFirst.toList().reversed) _messageOf(row)];
      });

  @override
  String? setting(String key) => _guard(() {
        final rows = _db.select('SELECT value FROM settings WHERE key = ?', [key]);
        return rows.isEmpty ? null : rows.single['value'] as String;
      });

  @override
  void setSetting(String key, String value) => _transaction(() => _db.execute(
        'INSERT INTO settings (key, value) VALUES (?, ?) '
        'ON CONFLICT (key) DO UPDATE SET value = excluded.value',
        [key, value],
      ));

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _changes.close();
    _guard(_db.close);
  }

  /// [column] is always one of our own literals.
  void _updateFriend(Fingerprint fingerprint, String column, Object value) {
    final changed = _transaction(() {
      if (_find(fingerprint) == null) throw StateError('unknown friend');
      _db.execute(
        'UPDATE friends SET $column = ?1 WHERE fingerprint = ?2 AND $column <> ?1',
        [value, fingerprint],
      );
      return _db.updatedRows > 0;
    });
    if (changed) _changes.add(fingerprint);
  }

  /// Call inside the transaction that inserts, so that the answer still holds.
  void _requireVerified(Fingerprint fingerprint) {
    if (_find(fingerprint)?.verified != true) throw const NotVerifiedException();
  }

  Friend? _find(Fingerprint fingerprint) {
    final rows = _db.select('SELECT * FROM friends WHERE fingerprint = ?', [fingerprint]);
    return rows.isEmpty ? null : _friendOf(rows.single);
  }

  T _transaction<T>(T Function() body) => _guard(() => _inTransaction(_db, body));

  static T _inTransaction<T>(Database db, T Function() body) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      // Some errors make SQLite roll back by itself.
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }

  static T _guard<T>(T Function() body) {
    try {
      return body();
    } on SqliteException {
      throw const StoreException('database');
    }
  }

  static final _messageId = RegExp(r'^[0-9a-f]{32}$');

  static void _checkText(String text) {
    // UTF-8 is never shorter than UTF-16 code units, so the first test avoids
    // encoding something huge.
    if (text.length > Limits.maxTextBytes ||
        utf8.encode(text).length > Limits.maxTextBytes) {
      throw const StoreException('text-size');
    }
  }

  static void _checkName(String name) {
    if (name.runes.length > Limits.maxNameChars) {
      throw const StoreException('name-size');
    }
  }

  static String _encodeEndpoints(List<Endpoint> endpoints) {
    if (endpoints.length > Limits.maxEndpoints) {
      throw const StoreException('endpoint-count');
    }
    return jsonEncode([for (final e in endpoints) [e.host, e.port]]);
  }

  static Friend _friendOf(Row row) => Friend(
        fingerprint: row['fingerprint'] as String,
        certDer: row['cert'] as Uint8List,
        name: row['name'] as String,
        endpoints: [
          for (final e in (jsonDecode(row['endpoints'] as String) as List).cast<List>())
            Endpoint(e[0] as String, e[1] as int),
        ],
        verified: row['verified'] == 1,
      );

  static ChatMessage _messageOf(Row row) => ChatMessage(
        id: row['id'] as String,
        friend: row['friend'] as String,
        outgoing: row['outgoing'] == 1,
        text: row['text'] as String,
        shownAt: DateTime.fromMillisecondsSinceEpoch(row['shown_at'] as int),
        delivered: row['delivered'] == 1,
      );

  static Object? _firstValue(ResultSet rows) =>
      rows.isEmpty ? null : rows.first.columnAt(0);

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}
