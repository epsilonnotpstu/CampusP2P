import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../api.dart';
import '../identity/cert_builder.dart';
import 'encrypted_store.dart';

/// One entry for everything, so that a write is all or nothing.
const _entry = 'campus_p2p.secrets';
const _version = 1;

/// Loads this device's identity and database key, creating them only on the
/// very first start.
///
/// Losing them means losing every friendship, so anything unexpected is
/// reported as a [StoreException] and never repaired by creating a new
/// identity. There is no fallback to unprotected storage.
Future<({DeviceCert identity, Uint8List databaseKey})> loadOrCreateSecrets(
  SecretStore secrets, {
  required bool databaseExists,
}) async {
  final stored = await _protected(() => secrets.read(_entry));
  if (stored != null) return _decode(stored);
  if (databaseExists) throw const StoreException('secrets-missing');

  final random = Random.secure();
  final identity = DeviceCert.generate();
  final created = jsonEncode({
    'v': _version,
    'db': base64.encode([for (var i = 0; i < 32; i++) random.nextInt(256)]),
    'cert': base64.encode(identity.certDer),
    'key': base64.encode(identity.keyDer),
  });
  await _protected(() => secrets.write(_entry, created));
  final readBack = await _protected(() => secrets.read(_entry));
  if (readBack != created) throw const StoreException('secure-storage');
  return _decode(created);
}

({DeviceCert identity, Uint8List databaseKey}) _decode(String stored) {
  try {
    if (jsonDecode(stored)
        case {
          'v': _version,
          'db': final String db,
          'cert': final String cert,
          'key': final String key,
        } && final Map<String, Object?> all when all.length == 4) {
      final databaseKey = base64.decode(db);
      if (databaseKey.length == 32) {
        return (
          identity: DeviceCert.fromDer(base64.decode(cert), base64.decode(key)),
          databaseKey: databaseKey,
        );
      }
    }
  } on FormatException {
    // Its message quotes the input, which is secret.
  }
  throw const StoreException('secrets-corrupt');
}

/// Platform errors may carry details that must not reach a log.
Future<T> _protected<T>(Future<T> Function() call) async {
  try {
    return await call();
  } catch (_) {
    throw const StoreException('secure-storage');
  }
}
