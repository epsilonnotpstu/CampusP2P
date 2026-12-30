import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../core/api.dart';

/// Android Keystore, the Linux keyring or Windows credential storage.
/// Errors propagate: there is no unprotected fallback.
class SecureSecretStore implements SecretStore {
  SecureSecretStore({this.prefix = ''});
  final String prefix;
  // By default the plugin deletes everything when the Keystore reports an error.
  // That would end our identity and every chat because of a passing fault.
  static const _storage =
      FlutterSecureStorage(aOptions: AndroidOptions(resetOnError: false));

  @override
  Future<String?> read(String key) => _storage.read(key: '$prefix$key');

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: '$prefix$key', value: value);
}
