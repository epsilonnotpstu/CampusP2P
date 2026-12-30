import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../api.dart';

final _fingerprint = RegExp(r'^[0-9a-f]{64}$');

/// The number two friends compare to detect an impostor. Both see the same
/// one, whatever order the fingerprints are given in.
String safetyNumber(Fingerprint a, Fingerprint b) {
  if (!_fingerprint.hasMatch(a) || !_fingerprint.hasMatch(b)) {
    throw ArgumentError('fingerprints must be 64 lowercase hex characters');
  }
  if (a == b) throw ArgumentError('fingerprints must differ');
  // For lowercase hex, string order is byte order.
  final pair = a.compareTo(b) < 0 ? a + b : b + a;
  final digest = sha512.convert([
    ...ascii.encode('CampusP2P safety number v1'),
    0,
    for (var i = 0; i < pair.length; i += 2)
      int.parse(pair.substring(i, i + 2), radix: 16),
  ]).bytes;
  return [
    for (var i = 0; i < 60; i += 5)
      (digest.sublist(i, i + 5).fold(0, (n, byte) => n << 8 | byte) % 100000)
          .toString()
          .padLeft(5, '0'),
  ].join(' ');
}
