import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/protocol/invite_codec.dart';
import 'package:flutter_test/flutter_test.dart';

const _prefix = 'campusp2p:1:';
final _fingerprint = List.generate(32, (i) => (i * 7 + 3).toRadixString(16).padLeft(2, '0')).join();
final _secret = Uint8List.fromList(List.generate(16, (i) => 0xf0 - i));

Invite _invite({
  String? fingerprint,
  Uint8List? secret,
  List<Endpoint>? endpoints,
}) =>
    Invite(
      fingerprint: fingerprint ?? _fingerprint,
      secret: secret ?? _secret,
      endpoints: endpoints ?? [Endpoint('10.20.30.40', 45678)],
    );

List<Endpoint> _many(int n) =>
    [for (var i = 0; i < n; i++) Endpoint('192.168.0.${i + 1}', 40000 + i)];

final _fails = throwsA(isA<ProtocolException>());

Uint8List _binaryOf(String text) =>
    base64Url.decode(base64Url.normalize(text.substring(_prefix.length)));

String _textOf(List<int> binary) =>
    _prefix + base64Url.encode(binary).replaceAll('=', '');

void main() {
  group('invite round trip', () {
    for (var n = 1; n <= 4; n++) {
      test('$n endpoints', () {
        final decoded = decodeInvite(encodeInvite(_invite(endpoints: _many(n))));
        expect(decoded.fingerprint, _fingerprint);
        expect(decoded.secret, _secret);
        expect(decoded.endpoints, _many(n));
      });
    }

    test('binary layout', () {
      final binary = _binaryOf(encodeInvite(_invite()));
      expect(binary, [
        1,
        for (var i = 0; i < 32; i++) i * 7 + 3,
        ..._secret,
        1,
        10, 20, 30, 40, 45678 >> 8, 45678 & 0xff, //
      ]);
    });

    test('whitespace around and inside is removed', () {
      final text = encodeInvite(_invite(endpoints: _many(4)));
      final wrapped = [
        for (var i = 0; i < text.length; i += 20)
          text.substring(i, min(i + 20, text.length)),
      ].join('\r\n ');
      expect(decodeInvite(' \n\t$wrapped\u00a0\n').secret, _secret);
    });
  });

  group('invite rejection', () {
    final good = encodeInvite(_invite(endpoints: _many(2)));
    final binary = _binaryOf(good);

    test('prefix must match exactly', () {
      final body = good.substring(_prefix.length);
      for (final prefix in [
        '',
        'campusp2p:',
        'campusp2p:2:',
        'campusp2p:01:',
        'CampusP2P:1:',
        'xcampusp2p:1:',
        'https://campusp2p:1:',
      ]) {
        expect(() => decodeInvite('$prefix$body'), _fails, reason: prefix);
      }
      expect(() => decodeInvite(''), _fails);
      expect(() => decodeInvite(_prefix), _fails);
    });

    test('input over 400 characters, even if it is only whitespace', () {
      expect(decodeInvite(good.padRight(400)).secret, _secret);
      expect(() => decodeInvite(good.padRight(401)), _fails);
      expect(() => decodeInvite('a' * 5000000), _fails);
    });

    test('unknown version', () {
      for (final v in [0, 2, 255]) {
        expect(() => decodeInvite(_textOf([v, ...binary.skip(1)])), _fails);
      }
    });

    test('trailing and missing bytes', () {
      expect(() => decodeInvite(_textOf([...binary, 0])), _fails);
      expect(() => decodeInvite(_textOf([...binary, 10, 0, 0, 1, 0, 1])), _fails);
      for (var n = 0; n < binary.length; n++) {
        expect(() => decodeInvite(_textOf(binary.sublist(0, n))), _fails, reason: '$n');
      }
    });

    test('endpoint count must be 1 to 4 and match the length', () {
      final head = binary.sublist(0, 49);
      List<int> endpoint(int i) => [10, 0, 0, 1, 0, i + 1];
      for (final n in [0, 5]) {
        final body = [...head, n, for (var i = 0; i < n; i++) ...endpoint(i)];
        expect(() => decodeInvite(_textOf(body)), _fails, reason: '$n');
      }
      for (final n in [0, 1, 3, 255]) {
        final body = [...head, n, ...endpoint(0), ...endpoint(1)];
        expect(() => decodeInvite(_textOf(body)), _fails, reason: '$n');
      }
    });

    test('bad endpoints', () {
      final head = [...binary.sublist(0, 49), 1];
      for (final e in [
        [10, 0, 0, 1, 0, 0],
        [0, 0, 0, 1, 0, 1],
        [224, 0, 0, 1, 0, 1],
        [255, 255, 255, 255, 0, 1],
      ]) {
        expect(() => decodeInvite(_textOf([...head, ...e])), _fails, reason: '$e');
      }
    });

    test('duplicate endpoints', () {
      const e = [10, 0, 0, 1, 0, 1];
      expect(() => decodeInvite(_textOf([...binary.sublist(0, 49), 2, ...e, ...e])),
          _fails);
      expect(() => encodeInvite(_invite(endpoints: [..._many(1), ..._many(1)])), _fails);
    });

    test('base64url must be canonical', () {
      // 56 bytes in 75 characters leave two spare bits, which must be zero.
      final one = encodeInvite(_invite());
      const alphabet =
          'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
      final last = alphabet.indexOf(one[one.length - 1]);
      expect(last % 4, 0);
      for (var spare = 1; spare < 4; spare++) {
        final twin = one.substring(0, one.length - 1) + alphabet[last + spare];
        expect(() => decodeInvite(twin), _fails);
      }
      expect(() => decodeInvite('$one='), _fails);
      expect(() => decodeInvite('$one#'), _fails);
      final slashes = encodeInvite(_invite(secret: Uint8List(16)..fillRange(0, 16, 255)));
      expect(slashes, contains('_'));
      expect(() => decodeInvite(slashes.replaceAll('_', '/')), _fails);
    });

    test('encoding validates its input', () {
      for (final bad in [
        _invite(fingerprint: _fingerprint.substring(2)),
        _invite(fingerprint: _fingerprint.toUpperCase()),
        _invite(fingerprint: 'g${_fingerprint.substring(1)}'),
        _invite(secret: Uint8List(15)),
        _invite(secret: Uint8List(17)),
        _invite(endpoints: []),
        _invite(endpoints: _many(5)),
        _invite(endpoints: [Endpoint('10.0.0.1\u0000x', 1)]),
      ]) {
        expect(() => encodeInvite(bad), _fails);
      }
    });
  });

  test('the secret is never in a toString or an exception', () {
    final secret = Uint8List.fromList(ascii.encode('SECRETSECRETSECR'));
    final text = encodeInvite(_invite(secret: secret));
    final body = text.substring(_prefix.length);
    void clean(String s) {
      expect(s, isNot(contains('SECRET')));
      expect(s, isNot(contains(body.substring(44, 64))));
      expect(s, isNot(contains(secret.join(', '))));
    }

    clean(decodeInvite(text).toString());
    for (final bad in ['$text!', '${text}AAAA', text.substring(0, text.length - 1)]) {
      try {
        decodeInvite(bad);
        fail('accepted');
      } on ProtocolException catch (e) {
        clean(e.toString());
      }
    }
  });

  group('SEC-20 invite fuzzing: only ProtocolException escapes', () {
    final random = Random(21);
    final valid = [for (var n = 1; n <= 4; n++) encodeInvite(_invite(endpoints: _many(n)))];

    /// Whatever decodes must be the canonical text of what it decoded to.
    void feed(String text) {
      final Invite invite;
      try {
        invite = decodeInvite(text);
      } on ProtocolException {
        return;
      }
      expect(encodeInvite(invite), text.replaceAll(RegExp(r'\s'), ''));
    }

    test('random text and random binary', () {
      for (var i = 0; i < 5000; i++) {
        final units = List.generate(random.nextInt(120), (_) => random.nextInt(0x10000));
        feed(String.fromCharCodes(units));
        feed(_prefix + String.fromCharCodes(units));
        feed(_textOf([1, ...List.generate(random.nextInt(90), (_) => random.nextInt(256))]));
      }
    });

    test('truncations', () {
      for (final text in valid) {
        for (var n = 0; n < text.length; n++) {
          expect(() => decodeInvite(text.substring(0, n)), _fails);
        }
      }
    });

    test('single-character and single-byte mutations', () {
      for (var i = 0; i < 6000; i++) {
        final text = valid[random.nextInt(valid.length)];
        final at = random.nextInt(text.length);
        final c = String.fromCharCode(random.nextInt(i.isEven ? 0x80 : 0x10000));
        feed(text.replaceRange(at, at + 1, c));
        final binary = _binaryOf(text);
        binary[random.nextInt(binary.length)] = random.nextInt(256);
        feed(_textOf(binary));
      }
    });
  });
}
