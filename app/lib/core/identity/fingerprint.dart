import 'package:crypto/crypto.dart';

import '../api.dart';

Fingerprint fingerprintOf(List<int> certDer) => sha256.convert(certDer).toString();

/// Constant-time comparison. Null never matches.
bool sameBytes(List<int>? a, List<int>? b) {
  if (a == null || b == null || a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
