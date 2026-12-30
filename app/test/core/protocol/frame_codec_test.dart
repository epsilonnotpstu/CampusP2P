import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/protocol/frame_codec.dart';
import 'package:flutter_test/flutter_test.dart';

const _id = '0123456789abcdef0123456789abcdef';
final _secret = Uint8List.fromList(List.generate(16, (i) => i * 16 + 15));
final _cert = Uint8List.fromList(List.generate(400, (i) => i & 0xff));
final _endpoints = [Endpoint('10.20.30.40', 45678), Endpoint('192.168.0.5', 1)];

final _pairRequest = PairRequestFrame(
  secret: _secret,
  certDer: _cert,
  name: 'রহিম',
  endpoints: _endpoints,
);

final _validFrames = <Frame>[
  const WelcomeFrame(ready: true),
  const WelcomeFrame(ready: false),
  const ReadyFrame(ready: true),
  const MessageFrame(id: _id, text: 'hello "there"\n\\ ক্ষ 😀 {[:]}'),
  const AckFrame(_id),
  EndpointsFrame(_endpoints),
  const EndpointsFrame([]),
  const PingFrame(),
  const PongFrame(),
  _pairRequest,
  const PairPendingFrame(),
  PairAcceptedFrame(name: 'Alice', endpoints: _endpoints),
  const PairRefusedFrame(PairRefusal.invalid),
  const PairRefusedFrame(PairRefusal.declined),
];

Matcher _fails([String? code]) => throwsA(code == null
    ? isA<ProtocolException>()
    : isA<ProtocolException>().having((e) => e.code, 'code', code));

FrameDecoder _decoder([int max = Limits.maxFrameBytes]) =>
    FrameDecoder(maxFrameBytes: max);

Uint8List _raw(List<int> body) {
  final out = Uint8List(4 + body.length)..setAll(4, body);
  ByteData.sublistView(out).setUint32(0, body.length);
  return out;
}

Frame _decodeText(String json) => _decoder().add(_raw(utf8.encode(json))).single;

Map<String, Object?> _jsonOf(Frame frame) =>
    jsonDecode(utf8.decode(encodeFrame(frame).sublist(4))) as Map<String, Object?>;

/// The JSON of [frame] with [changes] applied.
String _changed(Frame frame, Map<String, Object?> changes) =>
    jsonEncode({..._jsonOf(frame), ...changes});

String _describe(Frame frame) => jsonEncode(_jsonOf(frame));

void main() {
  group('round trip', () {
    for (final frame in _validFrames) {
      test('${frame.runtimeType}', () {
        final decoded = _decoder().add(encodeFrame(frame)).single;
        expect(decoded.runtimeType, frame.runtimeType);
        expect(_describe(decoded), _describe(frame));
      });
    }

    test('keeps every field', () {
      final f = _decoder().add(encodeFrame(_pairRequest)).single as PairRequestFrame;
      expect(f.secret, _secret);
      expect(f.certDer, _cert);
      expect(f.name, 'রহিম');
      expect(f.endpoints, _endpoints);
    });

    test('the length prefix is big-endian and counts the body only', () {
      final bytes = encodeFrame(const PingFrame());
      expect(bytes.sublist(0, 4), [0, 0, 0, bytes.length - 4]);
    });
  });

  group('delivery', () {
    final all = [for (final f in _validFrames) ...encodeFrame(f)];
    final expected = _validFrames.map(_describe).toList();

    test('byte by byte', () {
      final decoder = _decoder();
      final got = [
        for (final b in all) ...decoder.add(Uint8List.fromList([b])),
      ];
      expect(got.map(_describe), expected);
    });

    test('several frames in one chunk', () {
      final got = _decoder().add(Uint8List.fromList(all));
      expect(got.map(_describe), expected);
    });

    test('random chunk sizes', () {
      final random = Random(7);
      final decoder = _decoder();
      final got = <Frame>[];
      for (var i = 0; i < all.length;) {
        final end = min(i + random.nextInt(50), all.length);
        got.addAll(decoder.add(Uint8List.fromList(all.sublist(i, end))));
        i = end;
      }
      expect(got.map(_describe), expected);
    });

    test('valid frame then garbage: frame is returned, next add throws', () {
      final decoder = _decoder();
      final got = decoder.add(Uint8List.fromList(
          [...encodeFrame(const PingFrame()), 0xff, 0xff, 0xff, 0xff]));
      expect(got.single, isA<PingFrame>());
      expect(() => decoder.add(Uint8List(0)), _fails('frame-size'));
      expect(() => decoder.add(encodeFrame(const PingFrame())), _fails('frame-size'));
    });

    test('nothing after an error in the same chunk is delivered', () {
      final decoder = _decoder();
      final got = decoder.add(Uint8List.fromList([
        ...encodeFrame(const PingFrame()),
        ..._raw(utf8.encode('{"t":"nope"}')),
        ...encodeFrame(const PongFrame()),
      ]));
      expect(got.single, isA<PingFrame>());
      expect(() => decoder.add(Uint8List(0)), _fails());
    });

    test('a decoder is dead after an error', () {
      final decoder = _decoder();
      expect(() => decoder.add(_raw(utf8.encode('{}'))), _fails());
      for (var i = 0; i < 3; i++) {
        expect(() => decoder.add(encodeFrame(const PingFrame())), _fails());
      }
    });

    test('one-byte chunks of large frames take linear time', () {
      final bytes = encodeFrame(MessageFrame(id: _id, text: 'a' * Limits.maxTextBytes));
      final chunks = [for (final b in bytes) Uint8List.fromList([b])];
      final decoder = _decoder();
      final watch = Stopwatch()..start();
      var count = 0;
      for (var i = 0; i < 40; i++) {
        for (final c in chunks) {
          count += decoder.add(c).length;
        }
      }
      expect(count, 40);
      // Re-copying the buffer on each chunk would move more than 5 GB here.
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });
  });

  group('SEC-16 no sender claims', () {
    for (final key in ['from', 'sender', 'name', 'T', '']) {
      test('extra key "$key" is rejected in every frame type', () {
        for (final frame in _validFrames) {
          if (_jsonOf(frame).containsKey(key)) continue;
          expect(() => _decodeText(_changed(frame, {key: 'x'})), _fails('keys'),
              reason: '${frame.runtimeType}');
        }
      });
    }
  });

  group('SEC-19 frame size', () {
    test('0xFFFFFFFF fails as soon as the fourth byte arrives', () {
      final decoder = _decoder();
      final ff = Uint8List.fromList([0xff]);
      for (var i = 0; i < 3; i++) {
        expect(decoder.add(ff), isEmpty);
      }
      expect(() => decoder.add(ff), _fails('frame-size'));
    });

    test('zero length is an error', () {
      expect(() => _decoder().add(Uint8List(4)), _fails('frame-size'));
    });

    for (final limit in [Limits.maxPairingFrameBytes, Limits.maxFrameBytes]) {
      test('limit $limit is exact', () {
        Uint8List prefix(int n) => _raw(Uint8List(n)).sublist(0, 4);
        expect(_decoder(limit).add(prefix(limit)), isEmpty);
        expect(() => _decoder(limit).add(prefix(limit + 1)), _fails('frame-size'));
      });
    }

    test('a message valid on a friend link is too big for a pairing link', () {
      final bytes = encodeFrame(MessageFrame(id: _id, text: 'a' * 5000));
      expect(_decoder().add(bytes), hasLength(1));
      expect(() => _decoder(Limits.maxPairingFrameBytes).add(bytes), _fails('frame-size'));
    });

    test('the largest pairing request fits the pairing limit', () {
      final bytes = encodeFrame(PairRequestFrame(
        secret: _secret,
        certDer: Uint8List(Limits.maxCertBytes),
        name: '😀' * Limits.maxNameChars,
        endpoints: [
          for (var i = 0; i < 4; i++) Endpoint('192.168.100.10$i', 65535),
        ],
      ));
      expect(_decoder(Limits.maxPairingFrameBytes).add(bytes), hasLength(1));
    });

    test('text whose escaping exceeds the frame limit is not emitted', () {
      final text = '\u0001' * Limits.maxTextBytes;
      expect(() => encodeFrame(MessageFrame(id: _id, text: text)), _fails('frame-size'));
    });
  });

  group('malformed JSON', () {
    void rejects(String name, List<int> body) =>
        test(name, () => expect(() => _decoder().add(_raw(body)), _fails()));

    rejects('not JSON', utf8.encode('hello'));
    rejects('array', utf8.encode('["t","ping"]'));
    rejects('null', utf8.encode('null'));
    rejects('empty object', utf8.encode('{}'));
    rejects('trailing data', utf8.encode('{"t":"ping"}{}'));
    rejects('byte order mark', [0xef, 0xbb, 0xbf, ...utf8.encode('{"t":"ping"}')]);
    rejects('invalid UTF-8', [...utf8.encode('{"t":"ping'), 0xff, 0x22, 0x7d]);
    rejects('overlong UTF-8', [...utf8.encode('{"t":"ping'), 0xc0, 0x80, 0x22, 0x7d]);
    rejects('UTF-8 surrogate',
        [...utf8.encode('{"t":"ping'), 0xed, 0xa0, 0x80, 0x22, 0x7d]);
    rejects('duplicate type', utf8.encode('{"t":"ping","t":"ping"}'));
    rejects('duplicate key', utf8.encode('{"t":"welcome","ready":false,"ready":true}'));
    rejects('duplicate key hidden by an escape',
        utf8.encode(r'{"t":"welcome","ready":false,"\u0072eady":true}'));

    test('nesting', () {
      String nested(int n) => '{"t":"ping","x":${'[' * n}${']' * n}}';
      expect(() => _decodeText(nested(3)), _fails('keys'));
      expect(() => _decodeText(nested(4)), _fails('json-depth'));
      expect(() => _decoder().add(_raw(utf8.encode('[' * 60000))), _fails('json-depth'));
      expect(() => _decoder().add(_raw(utf8.encode('{"a":' * 12000))),
          _fails('json-depth'));
    });

    test('brackets, colons and escapes inside text are not structure', () {
      const text = r'[[[[[[{{{{{{ :::: "\" \\';
      final f = _decoder().add(encodeFrame(const MessageFrame(id: _id, text: text)));
      expect((f.single as MessageFrame).text, text);
    });
  });

  group('strict schemas', () {
    test('every missing key is rejected', () {
      for (final frame in _validFrames) {
        final json = _jsonOf(frame);
        for (final key in json.keys) {
          final less = {...json}..remove(key);
          expect(() => _decodeText(jsonEncode(less)), _fails(),
              reason: '${frame.runtimeType} without $key');
        }
      }
    });

    test('every wrong value type is rejected', () {
      for (final frame in _validFrames) {
        for (final key in _jsonOf(frame).keys) {
          final freeText = key == 'text' || key == 'name';
          for (final bad in [
            null, 1, 1.0, <int>[1], <String, int>{}, //
            if (!freeText) 'zz',
          ]) {
            expect(() => _decodeText(_changed(frame, {key: bad})), _fails(),
                reason: '${frame.runtimeType}.$key = $bad');
          }
        }
      }
    });

    test('unknown types', () {
      for (final t in ['', 'Ping', 'ping ', 'hello', 'MessageFrame']) {
        expect(() => _decodeText('{"t":${jsonEncode(t)}}'), _fails('type'));
      }
    });

    test('unknown refusal reason', () {
      expect(() => _decodeText('{"t":"pairRefused","reason":"expired"}'), _fails());
    });

    test('ids', () {
      for (final id in [
        '',
        _id.substring(1),
        '${_id}0',
        _id.toUpperCase(),
        '$_id\n',
        'g${_id.substring(1)}',
      ]) {
        expect(() => encodeFrame(AckFrame(id)), _fails('id'));
        expect(() => _decodeText(jsonEncode({'t': 'ack', 'id': id})), _fails('id'));
        expect(() => _decodeText(jsonEncode({'t': 'message', 'id': id, 'text': 'a'})),
            _fails('id'));
      }
    });

    void checkText(String text, bool ok) {
      final json = jsonEncode({'t': 'message', 'id': _id, 'text': text});
      final frame = MessageFrame(id: _id, text: text);
      if (ok) {
        expect((_decodeText(json) as MessageFrame).text, text);
        expect(encodeFrame(frame), isNotEmpty);
      } else {
        expect(() => _decodeText(json), _fails('text'));
        expect(() => encodeFrame(frame), _fails('text'));
      }
    }

    test('text limits count UTF-8 bytes', () {
      checkText('a' * Limits.maxTextBytes, true);
      checkText('a' * (Limits.maxTextBytes + 1), false);
      checkText('ক' * (Limits.maxTextBytes ~/ 3), true);
      checkText('ক' * (Limits.maxTextBytes ~/ 3 + 1), false);
    });

    test('text content', () {
      checkText(' a\n', true);
      checkText('', false);
      checkText(' \n\t\u00a0\u2003', false);
      checkText('a\u0000b', false);
      checkText('a\ud800', false);
      checkText('\udc00\ud800', false);
      checkText('\ud83d\ude00', true);
    });

    void checkName(String name, bool ok) {
      final json = jsonEncode({'t': 'pairAccepted', 'name': name, 'endpoints': []});
      final frame = PairAcceptedFrame(name: name, endpoints: const []);
      if (ok) {
        expect((_decodeText(json) as PairAcceptedFrame).name, name.trim());
        expect(encodeFrame(frame), isNotEmpty);
      } else {
        final why = name.runes.map((r) => r.toRadixString(16)).join(' ');
        expect(() => _decodeText(json), _fails('name'), reason: why);
        expect(() => encodeFrame(frame), _fails('name'), reason: why);
      }
    }

    test('name length', () {
      checkName('a' * Limits.maxNameChars, true);
      checkName('  ${'a' * Limits.maxNameChars}  ', true);
      checkName('a' * (Limits.maxNameChars + 1), false);
      checkName('😀' * Limits.maxNameChars, true);
      checkName('😀' * (Limits.maxNameChars + 1), false);
      checkName('', false);
      checkName('   ', false);
    });

    test('names cannot hide or reorder characters', () {
      final forbidden = [
        for (var c = 0; c < 0x20; c++) c,
        for (var c = 0x7f; c < 0xa0; c++) c,
        for (var c = 0x202a; c <= 0x202e; c++) c,
        for (var c = 0x2066; c <= 0x2069; c++) c,
        0x200e, 0x200f, 0x061c, // directional marks
        0x200b, 0x2060, 0xfeff, 0x180e, 0x00ad, // invisible
        0x2028, 0x2029, // line separators
      ];
      for (final c in forbidden) {
        final s = String.fromCharCode(c);
        checkName('a${s}b', false);
        checkName('${s}ab', false);
        checkName('ab$s', false);
      }
      checkName('a\ud800', false);
    });

    test('Bangla joiners are allowed, but not a name made only of them', () {
      checkName('র\u200d্যাম', true);
      checkName('ক্\u200cষ', true);
      checkName('👩\u200d💻', true);
      checkName('\u200d\u200c', false);
      checkName('\u200d \u200c', false);
      checkName('\u3164', false); // Hangul filler, drawn as nothing
    });

    test('endpoints', () {
      String json(Object? list) => jsonEncode({'t': 'endpoints', 'endpoints': list});
      List<Object> entries(int n) => [
            for (var i = 0; i < n; i++) ['10.0.0.1', i + 1],
          ];
      expect((_decodeText(json(entries(4))) as EndpointsFrame).endpoints, hasLength(4));
      expect(() => _decodeText(json(entries(5))), _fails('endpoints'));
      for (final bad in <Object?>[
        '10.0.0.1:1',
        ['10.0.0.1'],
        ['10.0.0.1', 1, 2],
        [1, '10.0.0.1'],
        ['10.0.0.1', 1.0],
        ['10.0.0.1', '1'],
        ['10.0.0.1', 0],
        ['10.0.0.1', 65536],
        ['10.0.0.1', -1],
        ['0.0.0.0', 1],
        ['255.255.255.255', 1],
        ['224.0.0.1', 1],
        ['10.0.0.01', 1],
        ['10.1', 1],
        ['::1', 1],
        ['localhost', 1],
        [' 10.0.0.1', 1],
        ['10.0.0.1\u0000', 1],
        ['10.0.0.1\u0000.example', 1],
        {'host': '10.0.0.1', 'port': 1},
      ]) {
        expect(() => _decodeText(json([bad])), _fails(), reason: '$bad');
      }
      for (final port in ['1e999', '99999999999999999999999', '1e2', '-0']) {
        expect(
            () => _decodeText('{"t":"endpoints","endpoints":[["10.0.0.1",$port]]}'),
            _fails(),
            reason: port);
      }
    });

    test('duplicate endpoints', () {
      final twice = [Endpoint('10.0.0.1', 5), Endpoint('10.0.0.1', 5)];
      expect(() => encodeFrame(EndpointsFrame(twice)), _fails('endpoints'));
      expect(
          () => _decodeText(
              '{"t":"endpoints","endpoints":[["10.0.0.1",5],["10.0.0.1",5]]}'),
          _fails('endpoints'));
    });

    test('secret and certificate sizes', () {
      PairRequestFrame request({int secret = 16, int cert = 400}) => PairRequestFrame(
            secret: Uint8List(secret),
            certDer: Uint8List(cert),
            name: 'a',
            endpoints: const [],
          );
      expect(encodeFrame(request(cert: 1)), isNotEmpty);
      expect(encodeFrame(request(cert: 1024)), isNotEmpty);
      for (final bad in [
        request(secret: 0),
        request(secret: 15),
        request(secret: 17),
        request(cert: 0),
        request(cert: 1025),
      ]) {
        expect(() => encodeFrame(bad), _fails());
      }
    });

    test('base64url must be canonical', () {
      final good = _jsonOf(_pairRequest)['secret']! as String;
      expect(good, hasLength(22));
      final bads = [
        '$good==',
        '$good=',
        '${good.substring(0, 21)}=',
        good.replaceAll('_', '/').replaceAll('-', '+'),
        ' ${good.substring(1)}',
        '${good.substring(0, 21)}\n',
        // The last character carries four unused bits, which must be zero.
        for (final c in ['x', 'y', 'z', '9']) good.substring(0, 21) + c,
      ];
      expect(good, contains('_'));
      for (final bad in bads) {
        expect(() => _decodeText(_changed(_pairRequest, {'secret': bad})), _fails(),
            reason: bad);
      }
      expect(() => _decodeText(_changed(_pairRequest, {'certDer': 'AAAAA'})), _fails());
      expect(() => _decodeText(_changed(_pairRequest, {'certDer': 'AB'})), _fails());
    });

    test('errors never contain peer data', () {
      try {
        _decodeText(_changed(_pairRequest, {'secret': 'SENSITIVE!SENSITIVE!!!'}));
        fail('accepted');
      } on ProtocolException catch (e) {
        expect(e.toString(), isNot(contains('SENSITIVE')));
      }
    });
  });

  group('SEC-20 fuzzing: only ProtocolException escapes', () {
    final random = Random(20);
    final valid = _validFrames.map(encodeFrame).toList();

    /// Any other exception type fails the test. Whatever is accepted must also
    /// be something we would send ourselves.
    void feed(Uint8List bytes) {
      final List<Frame> frames;
      try {
        frames = _decoder().add(bytes);
      } on ProtocolException {
        return;
      }
      for (final f in frames) {
        expect(encodeFrame(f), isNotEmpty);
      }
    }

    Uint8List noise(int max) => Uint8List.fromList(
        List.generate(random.nextInt(max), (_) => random.nextInt(256)));

    test('random bytes', () {
      for (var i = 0; i < 5000; i++) {
        feed(noise(64));
        feed(_raw(noise(64)));
      }
    });

    test('random JSON-like bodies', () {
      const parts = [
        '{', '}', '[', ']', ':', ',', '"', '\\', '"t"', '"ping"', '"ready"', 'true',
        'null', '1', '1.0', '-', '1e999', r'"\ud800"', '\u202e', '"id"', ' ', '"text"',
      ];
      for (var i = 0; i < 5000; i++) {
        final body = List.generate(
            1 + random.nextInt(15), (_) => parts[random.nextInt(parts.length)]).join();
        feed(_raw(utf8.encode(body)));
      }
    });

    test('truncations', () {
      for (final bytes in valid) {
        for (var n = 0; n < bytes.length; n++) {
          final cut = Uint8List.sublistView(bytes, 0, n);
          expect(_decoder().add(cut), isEmpty);
          // The same cut with a length prefix that matches it.
          if (n > 4) {
            expect(() => _decoder().add(_raw(cut.sublist(4))), _fails());
          }
        }
      }
    });

    test('single-byte mutations', () {
      for (var i = 0; i < 15000; i++) {
        final bytes = Uint8List.fromList(valid[random.nextInt(valid.length)]);
        // Mostly the body: a changed prefix rarely gets past the length check.
        final at = random.nextInt(10) == 0
            ? random.nextInt(4)
            : 4 + random.nextInt(bytes.length - 4);
        bytes[at] = random.nextInt(256);
        feed(bytes);
      }
    });
  });

  test('control characters are refused, line breaks and tabs are not', () {
    final id = 'a' * 32;
    for (final c in ['\u0000', '\u0007', '\u001b', '\u001f']) {
      expect(() => encodeFrame(MessageFrame(id: id, text: 'x$c')), throwsA(isA<ProtocolException>()));
    }
    encodeFrame(MessageFrame(id: id, text: 'এক\nদুই\tতিন'));
    // The worst text that is still allowed must fit in a frame.
    encodeFrame(MessageFrame(id: id, text: '"' * Limits.maxTextBytes));
  });
}
