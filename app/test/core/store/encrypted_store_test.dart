import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/store/encrypted_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

/// A SQLite build without encryption: unknown pragmas return no rows.
class _PlainSqlite implements Database {
  final statements = <String>[];
  bool closed = false;

  @override
  ResultSet select(String sql, [List<Object?> parameters = const []]) {
    statements.add(sql);
    return ResultSet([], null, []);
  }

  @override
  void execute(String sql, [List<Object?> parameters = const []]) =>
      statements.add(sql);

  @override
  void close() => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

bool _contains(List<int> bytes, String needle) =>
    latin1.decode(bytes).contains(latin1.decode(utf8.encode(needle)));

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Matcher _storeError(String code) =>
    throwsA(isA<StoreException>().having((e) => e.code, 'code', code));

void main() {
  final certA = DeviceCert.generate().certDer;
  final certB = DeviceCert.generate().certDer;
  final a = fingerprintOf(certA);
  final b = fingerprintOf(certB);
  final id1 = '1' * 32;
  final id2 = '2' * 32;

  late Directory dir;
  late String path;
  late Uint8List key;
  final opened = <EncryptedStore>[];

  EncryptedStore open({String? at, DateTime Function() now = DateTime.now}) {
    final store = EncryptedStore.open(path: at ?? path, key: key, now: now);
    opened.add(store);
    return store;
  }

  EncryptedStore openWithFriends() {
    final store = open();
    store.addContact(certDer: certA, name: 'Ana', endpoints: []);
    store.addContact(certDer: certB, name: 'Ben', endpoints: []);
    store.setVerified(a, true);
    store.setVerified(b, true);
    return store;
  }

  /// A second, independent connection that has the right key.
  Database rawConnection() {
    final db = sqlite3.open(path);
    db.select("PRAGMA cipher = 'chacha20'");
    db.select("PRAGMA key = 'raw:${_hex(key)}'");
    return db;
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('store_test');
    path = '${dir.path}/app.db';
    final random = Random.secure();
    key = Uint8List.fromList(List.generate(32, (_) => random.nextInt(256)));
  });

  tearDown(() {
    for (final store in opened) {
      store.close();
    }
    opened.clear();
    dir.deleteSync(recursive: true);
  });

  group('SEC-13 unverified contacts cannot exchange messages', () {
    test('outgoing is refused and nothing is stored', () {
      final store = open();
      store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      expect(() => store.queueOutgoing(a, 'hi'), throwsA(isA<NotVerifiedException>()));
      expect(store.messages(a), isEmpty);
      expect(store.pending(a), isEmpty);
    });

    test('incoming is refused and nothing is stored', () {
      final store = open();
      store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      expect(() => store.storeIncoming(a, id1, 'hi'), throwsA(isA<NotVerifiedException>()));
      expect(store.messages(a), isEmpty);
    });

    test('both directions are refused again after verified goes true then false', () {
      final store = open();
      store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      store.setVerified(a, true);
      store.queueOutgoing(a, 'out');
      expect(store.storeIncoming(a, id1, 'in'), isTrue);
      store.setVerified(a, false);
      expect(() => store.queueOutgoing(a, 'x'), throwsA(isA<NotVerifiedException>()));
      expect(() => store.storeIncoming(a, id2, 'x'), throwsA(isA<NotVerifiedException>()));
      expect(store.messages(a).map((m) => m.text), ['out', 'in']);
    });

    test('an unknown friend is refused in both directions', () {
      final store = open();
      expect(() => store.queueOutgoing(a, 'hi'), throwsA(isA<NotVerifiedException>()));
      expect(() => store.storeIncoming(a, id1, 'hi'), throwsA(isA<NotVerifiedException>()));
    });

    test('verifying one friend does not verify another', () {
      final store = open();
      store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      store.addContact(certDer: certB, name: 'Ben', endpoints: []);
      store.setVerified(a, true);
      expect(store.friend(b)!.verified, isFalse);
      expect(() => store.queueOutgoing(b, 'hi'), throwsA(isA<NotVerifiedException>()));
    });
  });

  group('contacts are identified by certificate only', () {
    test('a new contact is unverified and its fingerprint comes from the certificate', () {
      final friend = open().addContact(
          certDer: certA, name: 'Ana', endpoints: [Endpoint('10.1.2.3', 4000)]);
      expect(friend.verified, isFalse);
      expect(friend.fingerprint, a);
      expect(friend.certDer, certA);
      expect(friend.endpoints, [Endpoint('10.1.2.3', 4000)]);
    });

    test('adding an existing certificate changes only its endpoints', () {
      final store = openWithFriends();
      store.queueOutgoing(a, 'kept');
      final again = store.addContact(
          certDer: certA, name: 'Mallory', endpoints: [Endpoint('10.9.9.9', 9)]);
      expect(again.name, 'Ana');
      expect(again.verified, isTrue);
      expect(again.endpoints, [Endpoint('10.9.9.9', 9)]);
      expect(store.messages(a).single.text, 'kept');
      expect(store.friends(), hasLength(2));
    });

    test('adding an existing unverified certificate does not verify it', () {
      final store = open();
      store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      expect(store.addContact(certDer: certA, name: 'Ana', endpoints: []).verified, isFalse);
    });

    test('a different certificate with a known name is a separate unverified contact', () {
      final store = openWithFriends();
      final certC = DeviceCert.generate().certDer;
      final impostor = store.addContact(certDer: certC, name: 'Ana', endpoints: []);
      expect(impostor.verified, isFalse);
      expect(impostor.fingerprint, isNot(a));
      expect(store.friend(a)!.verified, isTrue);
      expect(store.friend(a)!.certDer, certA);
      expect(store.friends(), hasLength(3));
    });

    test('a removed friend who returns is unverified with no history', () {
      final store = openWithFriends();
      store.queueOutgoing(a, 'old');
      store.removeFriend(a);
      final back = store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      expect(back.verified, isFalse);
      expect(store.messages(a), isEmpty);
    });
  });

  group('message ids are scoped to friend and direction', () {
    test('a repeated incoming id is stored once and keeps the first text', () {
      final store = openWithFriends();
      expect(store.storeIncoming(a, id1, 'first'), isTrue);
      expect(store.storeIncoming(a, id1, 'second'), isFalse);
      expect(store.messages(a).single.text, 'first');
    });

    test('a repeat is still recognised after reopening', () {
      openWithFriends()
        ..storeIncoming(a, id1, 'first')
        ..close();
      expect(open().storeIncoming(a, id1, 'again'), isFalse);
    });

    test('two friends may use the same id', () {
      final store = openWithFriends();
      expect(store.storeIncoming(a, id1, 'from a'), isTrue);
      expect(store.storeIncoming(b, id1, 'from b'), isTrue);
      expect(store.messages(a).single.text, 'from a');
      expect(store.messages(b).single.text, 'from b');
    });

    test('a friend echoing our id neither collides with nor delivers our message', () {
      final store = openWithFriends();
      final ours = store.queueOutgoing(a, 'ours');
      expect(store.storeIncoming(a, ours.id, 'theirs'), isTrue);
      expect(store.messages(a).map((m) => (m.outgoing, m.text, m.delivered)),
          [(true, 'ours', false), (false, 'theirs', false)]);
      expect(store.pending(a).single.text, 'ours');
    });

    test('an ack only delivers a message queued for that friend', () {
      final store = openWithFriends();
      final forA = store.queueOutgoing(a, 'for a');
      store.markDelivered(b, forA.id);
      store.markDelivered(a, id2);
      expect(store.pending(a), hasLength(1));
      store.markDelivered(a, forA.id);
      expect(store.pending(a), isEmpty);
      expect(store.messages(a).single.delivered, isTrue);
    });

    test('an ack does not mark an incoming message', () {
      final store = openWithFriends();
      store.storeIncoming(a, id1, 'in');
      store.markDelivered(a, id1);
      expect(store.messages(a).single.delivered, isFalse);
    });

    test('our ids are random 32 character lowercase hex', () {
      final store = openWithFriends();
      final ids = {for (var i = 0; i < 50; i++) store.queueOutgoing(a, 'x').id};
      expect(ids, hasLength(50));
      expect(ids, everyElement(matches(RegExp(r'^[0-9a-f]{32}$'))));
    });

    test('a malformed incoming id is refused', () {
      final store = openWithFriends();
      for (final bad in ['', 'abc', 'A' * 32, '1' * 33, '${'1' * 32}\n']) {
        expect(() => store.storeIncoming(a, bad, 'x'), _storeError('bad-id'));
      }
      expect(store.messages(a), isEmpty);
    });
  });

  group('input limits', () {
    test('text is limited in UTF-8 bytes in both directions', () {
      final store = openWithFriends();
      final exact = 'é' * (Limits.maxTextBytes ~/ 2);
      final over = '${exact}a';
      expect(over.length, lessThan(Limits.maxTextBytes));
      expect(() => store.queueOutgoing(a, over), _storeError('text-size'));
      expect(() => store.storeIncoming(a, id1, over), _storeError('text-size'));
      expect(store.messages(a), isEmpty);
      expect(store.storeIncoming(a, id1, exact), isTrue);
      expect(store.messages(a).single.text, exact);
    });

    test('oversized certificates, names and endpoint lists are refused', () {
      final store = openWithFriends();
      final longName = 'n' * (Limits.maxNameChars + 1);
      final endpoints = [
        for (var i = 1; i <= Limits.maxEndpoints + 1; i++) Endpoint('10.0.0.1', i)
      ];
      void add({Uint8List? cert, String name = 'n', List<Endpoint> to = const []}) =>
          store.addContact(
              certDer: cert ?? DeviceCert.generate().certDer, name: name, endpoints: to);
      expect(() => add(cert: Uint8List(0)), _storeError('cert-size'));
      expect(() => add(cert: Uint8List(Limits.maxCertBytes + 1)), _storeError('cert-size'));
      expect(() => add(name: longName), _storeError('name-size'));
      expect(() => add(to: endpoints), _storeError('endpoint-count'));
      expect(() => store.rename(a, longName), _storeError('name-size'));
      expect(() => store.setEndpoints(a, endpoints), _storeError('endpoint-count'));
      expect(store.friends(), hasLength(2));
      expect(store.friend(a)!.name, 'Ana');
    });

    test('text with quotes, NUL, emoji and SQL survives unchanged', () {
      final store = openWithFriends();
      const text = "'); DROP TABLE messages;--\u0000 after nul 🙂 \" \n end";
      store.storeIncoming(a, id1, text);
      expect(store.messages(a).single.text, text);
    });
  });

  group('order does not depend on the wall clock', () {
    test('a clock that jumps back by decades does not reorder messages', () {
      var clock = DateTime(2049);
      final store = open(now: () => clock);
      store.addContact(certDer: certA, name: 'Ana', endpoints: []);
      store.setVerified(a, true);
      store.queueOutgoing(a, 'one');
      clock = DateTime(1965);
      store.storeIncoming(a, id1, 'two');
      store.queueOutgoing(a, 'three');
      clock = DateTime(2031);
      store.queueOutgoing(a, 'four');
      expect(store.messages(a).map((m) => m.text), ['one', 'two', 'three', 'four']);
      expect(store.pending(a).map((m) => m.text), ['one', 'three', 'four']);
      expect(store.messages(a)[1].shownAt, DateTime(1965));
    });

    test('limit returns the newest messages, oldest of them first', () {
      final store = openWithFriends();
      for (var i = 0; i < 5; i++) {
        store.queueOutgoing(a, '$i');
      }
      expect(store.messages(a, limit: 2).map((m) => m.text), ['3', '4']);
    });
  });

  group('friend management', () {
    test('setVerified, rename and setEndpoints on an unknown friend throw StateError', () {
      final store = open();
      expect(() => store.setVerified(a, true), throwsStateError);
      expect(() => store.rename(a, 'x'), throwsStateError);
      expect(() => store.setEndpoints(a, []), throwsStateError);
      expect(store.friends(), isEmpty);
    });

    test('rename and setEndpoints change only that field', () {
      final store = openWithFriends();
      store.rename(a, 'Anna');
      store.setEndpoints(a, [Endpoint('10.0.0.7', 7)]);
      final friend = store.friend(a)!;
      expect((friend.name, friend.verified), ('Anna', true));
      expect(friend.endpoints, [Endpoint('10.0.0.7', 7)]);
      expect(store.friend(b)!.name, 'Ben');
    });

    test('removeFriend deletes that friend and only their messages', () {
      final store = openWithFriends();
      store.queueOutgoing(a, 'gone');
      store.storeIncoming(b, id1, 'stays');
      store.removeFriend(a);
      expect(store.friend(a), isNull);
      expect(store.messages(b).single.text, 'stays');
      store.close();
      final db = rawConnection();
      addTearDown(db.close);
      expect(db.select('SELECT count(*) AS n FROM messages').single['n'], 1);
    });

    test('removeFriend leaves no old pages in the WAL', () {
      final store = openWithFriends();
      store.queueOutgoing(a, 'gone');
      expect(File('$path-wal').lengthSync(), greaterThan(0));
      store.removeFriend(a);
      expect(File('$path-wal').lengthSync(), 0);
    });

    test('settings are saved and replaced', () {
      final store = open();
      expect(store.setting('name'), isNull);
      store.setSetting('name', 'x');
      store.setSetting('name', 'y');
      expect(store.setting('name'), 'y');
    });
  });

  group('changes', () {
    test('emits once per committed change, after the commit, to every listener', () async {
      final store = openWithFriends();
      await pumpEventQueue();
      final seen = <(String, int)>[];
      final second = <String>[];
      store.changes.listen((f) => seen.add((f, store.messages(f).length)));
      store.changes.listen(second.add);
      final queued = store.queueOutgoing(a, '1');
      await pumpEventQueue();
      store.storeIncoming(b, id1, '2');
      await pumpEventQueue();
      store.markDelivered(a, queued.id);
      await pumpEventQueue();
      expect(seen, [(a, 1), (b, 1), (a, 1)]);
      expect(second, [a, b, a]);
    });

    test('emits nothing for refused, duplicate or ineffective calls', () async {
      final store = openWithFriends();
      store.storeIncoming(a, id1, 'x');
      store.setVerified(b, false);
      await pumpEventQueue();
      final seen = <String>[];
      store.changes.listen(seen.add);
      store.storeIncoming(a, id1, 'x');
      store.markDelivered(a, id2);
      store.setVerified(a, true);
      expect(() => store.queueOutgoing(b, 'x'), throwsA(isA<NotVerifiedException>()));
      store.removeFriend('0' * 64);
      await pumpEventQueue();
      expect(seen, isEmpty);
    });

    test('a failed commit emits nothing, keeps no data and hides the text', () async {
      final store = openWithFriends();
      await pumpEventQueue();
      final db = rawConnection();
      addTearDown(db.close);
      db.execute('CREATE TRIGGER refuse BEFORE INSERT ON messages '
          "BEGIN SELECT RAISE(ABORT, 'refused'); END");
      final seen = <String>[];
      store.changes.listen(seen.add);
      Object? error;
      try {
        store.queueOutgoing(a, 'PLANTED-TEXT');
      } catch (e) {
        error = e;
      }
      expect(error, isA<StoreException>());
      expect('$error', isNot(contains('PLANTED')));
      await pumpEventQueue();
      expect(seen, isEmpty);
      expect(store.messages(a), isEmpty);
      db.execute('DROP TRIGGER refuse');
      expect(store.queueOutgoing(a, 'works again').text, 'works again');
    });
  });

  group('SEC-24 everything on disk is encrypted', () {
    const text = 'PLANTED-MESSAGE-TEXT-0123456789';
    const name = 'PLANTED-NAME-0123456789';
    const header = 'SQLite format 3';

    EncryptedStore plant() {
      final store = open();
      store.addContact(certDer: certA, name: name, endpoints: []);
      store.setVerified(a, true);
      for (var i = 0; i < 50; i++) {
        store.queueOutgoing(a, '$text $i');
      }
      return store;
    }

    void expectNoPlaintext(File file) {
      final bytes = file.readAsBytesSync();
      for (final needle in [text, name, header, 'CREATE TABLE', a]) {
        expect(_contains(bytes, needle), isFalse, reason: '${file.path}: $needle');
      }
      expect(_contains(bytes, latin1.decode(certA.sublist(40, 72))), isFalse);
      expect(_contains(bytes, _hex(key)), isFalse);
    }

    test('neither the database nor its WAL and shared-memory files hold plaintext', () {
      final store = plant();
      final wal = File('$path-wal');
      expect(wal.lengthSync(), greaterThan(50 * 100), reason: 'WAL must be in use here');
      final files = dir.listSync().whereType<File>().toList();
      expect(files.map((f) => f.path), containsAll([path, wal.path]));
      files.forEach(expectNoPlaintext);
      store.close();
      dir.listSync().whereType<File>().forEach(expectNoPlaintext);
      expect(File(path).lengthSync(), greaterThan(50 * text.length));
    });

    test('the planted text is found when the same check runs on a plain database', () {
      final plain = '${dir.path}/plain.db';
      sqlite3.open(plain)
        ..execute('CREATE TABLE t(a)')
        ..execute('INSERT INTO t VALUES (?)', [text])
        ..close();
      final bytes = File(plain).readAsBytesSync();
      expect(_contains(bytes, text), isTrue);
      expect(_contains(bytes, header), isTrue);
    });

    test('opening without a key fails and leaves the file unchanged', () {
      plant().close();
      final before = File(path).readAsBytesSync();
      final db = sqlite3.open(path);
      expect(() => db.select('SELECT * FROM sqlite_master'), throwsA(isA<SqliteException>()));
      db.close();
      expect(File(path).readAsBytesSync(), before);
    });

    test('a key of the wrong length is refused before the file is touched', () {
      for (final length in [0, 16, 31, 33]) {
        expect(() => EncryptedStore.open(path: path, key: Uint8List(length)),
            _storeError('key-length'));
      }
      expect(File(path).existsSync(), isFalse);
    });

    test('opening with a wrong key fails and leaves the file unchanged', () {
      plant().close();
      final before = File(path).readAsBytesSync();
      final wrong = Uint8List.fromList(key)..[31] ^= 1;
      expect(() => EncryptedStore.open(path: path, key: wrong),
          _storeError('wrong-key-or-corrupt'));
      expect(File(path).readAsBytesSync(), before);
      expect(open().messages(a), hasLength(50));
    });

    test('a wrong key does not destroy a WAL left behind by a crash', () {
      plant();
      final crashed = '${dir.path}/crashed.db';
      File(path).copySync(crashed);
      File('$path-wal').copySync('$crashed-wal');
      final before = File(crashed).readAsBytesSync();
      final walBefore = File('$crashed-wal').readAsBytesSync();
      final wrong = Uint8List.fromList(key)..[0] ^= 1;
      expect(() => EncryptedStore.open(path: crashed, key: wrong),
          _storeError('wrong-key-or-corrupt'));
      expect(File(crashed).readAsBytesSync(), before);
      expect(File('$crashed-wal').readAsBytesSync(), walBefore);
      expect(open(at: crashed).messages(a), hasLength(50));
    });

    test('an unencrypted database or random bytes are refused and left unchanged', () {
      sqlite3.open(path)
        ..execute('CREATE TABLE friends(a)')
        ..close();
      final plain = File(path).readAsBytesSync();
      expect(open, _storeError('wrong-key-or-corrupt'));
      expect(File(path).readAsBytesSync(), plain);

      final random = Random(1);
      final noise = List.generate(8192, (_) => random.nextInt(256));
      File(path).writeAsBytesSync(noise);
      expect(open, _storeError('wrong-key-or-corrupt'));
      expect(File(path).readAsBytesSync(), noise);
    });

    test('a modified page is detected, not returned as data', () {
      plant().close();
      final bytes = File(path).readAsBytesSync();
      for (var at = 4096 + 100; at < bytes.length; at += 4096) {
        bytes[at] ^= 1;
      }
      File(path).writeAsBytesSync(bytes);
      expect(() => open().messages(a), throwsA(isA<StoreException>()));
    });

    test('a SQLite build without encryption is refused before the key is used', () {
      final plain = _PlainSqlite();
      expect(() => EncryptedStore.attach(plain, key: key), _storeError('no-cipher'));
      expect(plain.closed, isTrue);
      expect(plain.statements.join(), isNot(contains(_hex(key))));
    });

    test('no exception from opening contains the key or the path', () {
      plant().close();
      final wrong = Uint8List.fromList(key)..[0] ^= 1;
      for (final attempt in [
        () => EncryptedStore.open(path: path, key: wrong),
        () => EncryptedStore.open(path: '${dir.path}/missing/app.db', key: wrong),
      ]) {
        Object? error;
        try {
          attempt();
        } catch (e) {
          error = e;
        }
        expect(error, isA<StoreException>());
        expect('$error'.toLowerCase(), isNot(contains(_hex(wrong))));
        expect('$error', isNot(contains(dir.path)));
      }
    });

    test('connection settings are in force', () {
      final db = sqlite3.open(path);
      opened.add(EncryptedStore.attach(db, key: key));
      Object? pragma(String name) => db.select('PRAGMA $name').single.columnAt(0);
      expect(pragma('cipher'), 'chacha20');
      expect(pragma('journal_mode'), 'wal');
      expect(pragma('synchronous'), 2);
      expect(pragma('temp_store'), 2);
      expect(pragma('foreign_keys'), 1);
      expect(pragma('secure_delete'), 1);
      expect(pragma('busy_timeout'), greaterThan(0));
      expect(pragma('user_version'), 1);
    });

    test('the key is used directly, not stretched as a passphrase', () {
      plant().close();
      final salt = _hex(File(path).readAsBytesSync().sublist(0, 16));
      final db = sqlite3.open(path);
      addTearDown(db.close);
      db.select("PRAGMA cipher = 'chacha20'");
      db.select("PRAGMA key = 'raw:${_hex(key)}$salt'");
      expect(db.select('SELECT * FROM friends'), hasLength(1));
    });
  });

  group('reopening', () {
    test('keeps contacts, order, delivery state and settings', () {
      final store = openWithFriends();
      store.setEndpoints(a, [Endpoint('10.0.0.1', 1), Endpoint('10.0.0.2', 2)]);
      final first = store.queueOutgoing(a, 'one');
      store.storeIncoming(a, id1, 'two');
      store.queueOutgoing(a, 'three');
      store.markDelivered(a, first.id);
      store.setSetting('k', 'v');
      store.close();

      final again = open();
      expect(again.friends().map((f) => (f.name, f.verified)), [('Ana', true), ('Ben', true)]);
      expect(again.friend(a)!.endpoints, [Endpoint('10.0.0.1', 1), Endpoint('10.0.0.2', 2)]);
      expect(again.messages(a).map((m) => (m.text, m.outgoing, m.delivered)),
          [('one', true, true), ('two', false, false), ('three', true, false)]);
      expect(again.pending(a).single.text, 'three');
      expect(again.setting('k'), 'v');
      again.queueOutgoing(a, 'four');
      expect(again.messages(a).last.text, 'four');
    });

    test('a database from a newer app version is refused and left alone', () {
      openWithFriends().close();
      rawConnection()
        ..execute('PRAGMA user_version = 99')
        ..close();
      final before = File(path).readAsBytesSync();
      expect(open, _storeError('newer-version'));
      expect(File(path).readAsBytesSync(), before);
    });

    test('close can be called twice and ends the changes stream', () async {
      final store = open();
      final done = store.changes.drain<void>();
      store.close();
      store.close();
      await done;
    });
  });
}
