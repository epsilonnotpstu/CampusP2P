import 'dart:convert';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/store/encrypted_store.dart';
import 'package:campus_p2p/core/store/identity_loader.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeSecrets implements SecretStore {
  final values = <String, String>{};
  int writes = 0;
  bool failRead = false;
  bool failWrite = false;

  /// What the platform actually keeps; null drops the write.
  String? Function(String value) keep = (value) => value;

  @override
  Future<String?> read(String key) async {
    if (failRead) throw StateError('PLATFORM-DETAIL');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    if (failWrite) throw Exception('PLATFORM-DETAIL $value');
    final kept = keep(value);
    if (kept != null) values[key] = kept;
  }
}

Future<Object?> _errorOf(Future<Object?> future) async {
  try {
    await future;
  } catch (e) {
    return e;
  }
  return null;
}

Matcher _code(String code) => isA<StoreException>()
    .having((e) => e.code, 'code', code)
    .having((e) => '$e', 'text', 'StoreException($code)');

void main() {
  late _FakeSecrets secrets;
  setUp(() => secrets = _FakeSecrets());

  /// Runs a first start and returns the single entry it stored.
  Future<Map<String, Object?>> storedEntry() async {
    await loadOrCreateSecrets(secrets, databaseExists: false);
    return jsonDecode(secrets.values.values.single) as Map<String, Object?>;
  }

  test('first start creates secrets in one write; later starts return the same', () async {
    final first = await loadOrCreateSecrets(secrets, databaseExists: false);
    expect(first.databaseKey, hasLength(32));
    expect(first.databaseKey.toSet().length, greaterThan(8));
    expect(secrets.writes, 1);
    expect(secrets.values, hasLength(1));
    for (final exists in [true, false]) {
      final later = await loadOrCreateSecrets(secrets, databaseExists: exists);
      expect(later.identity.certDer, first.identity.certDer);
      expect(later.identity.keyDer, first.identity.keyDer);
      expect(later.databaseKey, first.databaseKey);
    }
    expect(secrets.writes, 1);
  });

  test('two devices get different secrets', () async {
    final one = await loadOrCreateSecrets(secrets, databaseExists: false);
    final two = await loadOrCreateSecrets(_FakeSecrets(), databaseExists: false);
    expect(one.databaseKey, isNot(two.databaseKey));
    expect(one.identity.certDer, isNot(two.identity.certDer));
  });

  test('missing secrets with an existing database never create a new identity', () async {
    final error = await _errorOf(loadOrCreateSecrets(secrets, databaseExists: true));
    expect(error, _code('secrets-missing'));
    expect(secrets.writes, 0);
  });

  test('partial or malformed secrets are refused and never replaced', () async {
    final good = await storedEntry();
    final entry = secrets.values.keys.single;
    final other = DeviceCert.generate();
    final malformed = <String, String>{
      'empty': '',
      'not json': '{',
      'wrong type': '[]',
      'null': 'null',
      'extra field': jsonEncode({...good, 'x': 1}),
      'wrong version': jsonEncode({...good, 'v': 2}),
      'truncated': jsonEncode(good).substring(0, 200),
      'short database key': jsonEncode({...good, 'db': base64.encode(Uint8List(31))}),
      'bad base64': jsonEncode({...good, 'db': '***'}),
      'other certificate': jsonEncode({...good, 'cert': base64.encode(other.certDer)}),
      for (final field in good.keys) ...{
        'no $field': jsonEncode({...good}..remove(field)),
        '$field is null': jsonEncode({...good, field: null}),
        '$field is a list': jsonEncode({...good, field: []}),
      },
    };
    for (final MapEntry(key: label, :value) in malformed.entries) {
      for (final exists in [true, false]) {
        final store = _FakeSecrets()..values[entry] = value;
        final error = await _errorOf(loadOrCreateSecrets(store, databaseExists: exists));
        expect(error, _code('secrets-corrupt'), reason: label);
        expect(store.writes, 0, reason: label);
        expect(store.values[entry], value, reason: label);
      }
    }
  });

  group('SEC-25 secure storage failures never fall back', () {
    test('a read failure is reported without details and nothing is written', () async {
      secrets.failRead = true;
      for (final exists in [true, false]) {
        final error = await _errorOf(loadOrCreateSecrets(secrets, databaseExists: exists));
        expect(error, _code('secure-storage'));
      }
      expect(secrets.writes, 0);
    });

    test('a write failure is reported without details', () async {
      secrets.failWrite = true;
      final error = await _errorOf(loadOrCreateSecrets(secrets, databaseExists: false));
      expect(error, _code('secure-storage'));
      expect(secrets.values, isEmpty);
    });

    test('a write that is dropped or altered is detected by reading back', () async {
      final other = _FakeSecrets();
      await loadOrCreateSecrets(other, databaseExists: false);
      final foreign = other.values.values.single;
      for (final keep in <String? Function(String)>[
        (_) => null,
        (value) => value.substring(0, value.length - 5),
        (_) => foreign,
      ]) {
        final store = _FakeSecrets()..keep = keep;
        final error = await _errorOf(loadOrCreateSecrets(store, databaseExists: false));
        expect(error, _code('secure-storage'));
      }
    });
  });

  test('a first start interrupted before or after the write recovers', () async {
    secrets.failWrite = true;
    await _errorOf(loadOrCreateSecrets(secrets, databaseExists: false));
    secrets.failWrite = false;
    final created = await loadOrCreateSecrets(secrets, databaseExists: false);
    // The process died before the database was created.
    final again = await loadOrCreateSecrets(secrets, databaseExists: false);
    expect(again.identity.certDer, created.identity.certDer);
  });

  group('DeviceCert.fromDer', () {
    final cert = DeviceCert.generate();
    final other = DeviceCert.generate();

    void refused(Uint8List certDer, Uint8List keyDer, String why) => expect(
          () => DeviceCert.fromDer(certDer, keyDer),
          throwsA(isA<FormatException>()
              .having((e) => e.source, 'source', isNull)
              .having((e) => e.message, 'message', 'invalid identity')),
          reason: why,
        );

    test('restores a generated identity', () {
      for (var i = 0; i < 5; i++) {
        final original = DeviceCert.generate();
        final restored = DeviceCert.fromDer(original.certDer, original.keyDer);
        expect(restored.certDer, original.certDer);
        expect(restored.keyDer, original.keyDer);
      }
    });

    test('rejects a key that belongs to another certificate', () {
      refused(cert.certDer, other.keyDer, 'other key');
      refused(other.certDer, cert.keyDer, 'other certificate');
    });

    test('rejects a key whose embedded public point hides a different scalar', () {
      final mixed = Uint8List.fromList(cert.keyDer)
        ..setRange(7, 39, other.keyDer.sublist(7, 39));
      refused(cert.certDer, mixed, 'scalar of other, point of cert');
      refused(other.certDer, mixed, 'scalar of other, certificate of other');
    });

    test('rejects a certificate that only mentions the key outside its key field', () {
      // The signature is long enough to hide the 65-byte point in.
      final point = cert.keyDer.sublist(cert.keyDer.length - 65);
      final decoy = Uint8List.fromList(other.certDer)
        ..setAll(other.certDer.length - 65, point);
      refused(decoy, cert.keyDer, 'decoy');
    });

    test('rejects zero and out-of-range scalars', () {
      for (final fill in [0x00, 0xff]) {
        refused(cert.certDer, Uint8List.fromList(cert.keyDer)..fillRange(7, 39, fill), '$fill');
      }
    });

    test('rejects truncated, extended and empty input with FormatException only', () {
      for (var n = 0; n < cert.certDer.length; n++) {
        refused(Uint8List.sublistView(cert.certDer, 0, n), cert.keyDer, 'cert $n');
      }
      for (var n = 0; n < cert.keyDer.length; n++) {
        refused(cert.certDer, Uint8List.sublistView(cert.keyDer, 0, n), 'key $n');
      }
      refused(Uint8List.fromList([...cert.certDer, 0]), cert.keyDer, 'cert + 1');
      refused(cert.certDer, Uint8List.fromList([...cert.keyDer, 0]), 'key + 1');
    });
  });
}
