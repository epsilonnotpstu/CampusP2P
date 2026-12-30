import 'dart:convert';

import 'package:campus_p2p/core/identity/safety_number.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

String _hex(Iterable<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

final _low = List.generate(32, (i) => i);
final _high = List.generate(32, (i) => 255 - i);

void main() {
  test('fixed vector', () {
    final digest = sha512.convert([
      ...ascii.encode('CampusP2P safety number v1'),
      0,
      ..._low,
      ..._high,
    ]).toString();
    // Works on the hex digest with BigInt, unlike the implementation.
    final expected = [
      for (var i = 0; i < 12; i++)
        (BigInt.parse(digest.substring(i * 10, i * 10 + 10), radix: 16) %
                BigInt.from(100000))
            .toString()
            .padLeft(5, '0'),
    ].join(' ');
    expect(safetyNumber(_hex(_low), _hex(_high)), expected);
    expect(
        expected,
        '00111 22235 11295 18640 33949 61880 '
        '94821 74106 50654 30103 41234 95511');
  });

  test('vector computed with Python hashlib', () {
    expect(
        safetyNumber('aa' * 32, 'bb' * 32),
        '05163 08121 93036 42596 94166 95778 '
        '46936 80868 34033 37922 33873 67767');
  });

  test('both sides see the same number', () {
    expect(safetyNumber(_hex(_high), _hex(_low)), safetyNumber(_hex(_low), _hex(_high)));
  });

  test('format is 12 groups of 5 digits, for many inputs', () {
    final format = RegExp(r'^\d{5}( \d{5}){11}$');
    final seen = <String>{};
    for (var i = 0; i < 200; i++) {
      final other = sha256.convert([i]).toString();
      final number = safetyNumber(_hex(_low), other);
      expect(number, matches(format));
      seen.add(number);
    }
    expect(seen, hasLength(200));
  });

  test('invalid or equal fingerprints are refused without echoing them', () {
    final good = _hex(_low);
    final other = _hex(_high);
    for (final (a, b) in [
      (good, good),
      ('', other),
      (good.substring(1), other),
      ('${good}0', other),
      (good, other.toUpperCase()),
      (good, 'g${other.substring(1)}'),
      ('$good\n', other),
    ]) {
      expect(
        () => safetyNumber(a, b),
        throwsA(isA<ArgumentError>()
            .having((e) => e.toString(), 'text', isNot(contains(good.substring(8, 24))))
            .having((e) => e.toString(), 'text', isNot(contains(other.substring(8, 24))))
            .having((e) => e.invalidValue, 'value', isNull)),
      );
    }
  });
}
