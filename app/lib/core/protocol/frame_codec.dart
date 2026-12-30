import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../api.dart';

const _maxDepth = 4;

final _idPattern = RegExp(r'^[0-9a-f]{32}$');
/// All but tab and line breaks. Besides being unprintable, they grow sixfold in
/// JSON, so a text within the limit could exceed the frame size.
final _control = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]');
final _loneSurrogate = RegExp(r'\p{Cs}', unicode: true);

/// Characters that could hide or reorder parts of a displayed name: controls,
/// line separators, lone surrogates, and all format characters (bidi controls,
/// zero-width) except ZWNJ and ZWJ, which Bangla needs.
final _unsafeInName = RegExp(
  r'[\p{Cc}\p{Zl}\p{Zp}\p{Cs}]|(?![\u200c\u200d])\p{Cf}',
  unicode: true,
);

/// At least one character that is drawn. U+2800 is the empty Braille pattern.
final _visible = RegExp(r'[^\s\u2800\p{Default_Ignorable_Code_Point}]', unicode: true);

/// The wire form of [frame]. Throws [ProtocolException] for a frame that a peer
/// would have to reject.
Uint8List encodeFrame(Frame frame) {
  final body = utf8.encode(jsonEncode(_toJson(frame)));
  if (body.length > Limits.maxFrameBytes) {
    throw const ProtocolException('frame-size');
  }
  // Running the decoder keeps both directions under exactly the same rules.
  _decodeBody(body);
  final out = Uint8List(4 + body.length);
  ByteData.sublistView(out).setUint32(0, body.length);
  out.setAll(4, body);
  return out;
}

/// Splits a byte stream into frames. After the first error it stays unusable.
class FrameDecoder {
  FrameDecoder({required this.maxFrameBytes});

  /// Largest accepted body, not counting the 4-byte length.
  final int maxFrameBytes;

  int _length = 0;
  int _lengthBytes = 0;
  Uint8List? _body;
  int _filled = 0;
  ProtocolException? _error;

  /// Returns the frames completed by [chunk].
  ///
  /// If valid frames precede an error in the same chunk they are returned, and
  /// the error is thrown by the next call; an empty chunk is enough to get it.
  List<Frame> add(Uint8List chunk) {
    final earlier = _error;
    if (earlier != null) throw earlier;
    final frames = <Frame>[];
    try {
      var i = 0;
      while (i < chunk.length) {
        final body = _body;
        if (body == null) {
          _length = _length << 8 | chunk[i++];
          if (++_lengthBytes < 4) continue;
          if (_length == 0 || _length > maxFrameBytes) {
            throw const ProtocolException('frame-size');
          }
          _body = Uint8List(_length);
          _filled = 0;
          continue;
        }
        final n = min(body.length - _filled, chunk.length - i);
        body.setRange(_filled, _filled + n, chunk, i);
        _filled += n;
        i += n;
        if (_filled == body.length) {
          _body = null;
          _length = 0;
          _lengthBytes = 0;
          frames.add(_decodeBody(body));
        }
      }
    } on ProtocolException catch (e) {
      _error = e;
      _body = null;
      if (frames.isEmpty) rethrow;
    }
    return frames;
  }
}

String encodeBase64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// Accepts only the exact text that [encodeBase64Url] produces.
Uint8List decodeBase64Url(String text) {
  final Uint8List bytes;
  try {
    bytes = base64Url.decode(text.padRight((text.length + 3) ~/ 4 * 4, '='));
  } on FormatException {
    // The original exception quotes its input, which may be a secret.
    throw const ProtocolException('base64');
  }
  if (encodeBase64Url(bytes) != text) throw const ProtocolException('base64');
  return bytes;
}

Map<String, Object> _toJson(Frame frame) => switch (frame) {
      WelcomeFrame f => {'t': 'welcome', 'ready': f.ready},
      ReadyFrame f => {'t': 'ready', 'ready': f.ready},
      MessageFrame f => {'t': 'message', 'id': f.id, 'text': f.text},
      AckFrame f => {'t': 'ack', 'id': f.id},
      EndpointsFrame f => {'t': 'endpoints', 'endpoints': _endpointsJson(f.endpoints)},
      PingFrame() => {'t': 'ping'},
      PongFrame() => {'t': 'pong'},
      PairRequestFrame f => {
          't': 'pairRequest',
          'secret': encodeBase64Url(f.secret),
          'certDer': encodeBase64Url(f.certDer),
          'name': f.name,
          'endpoints': _endpointsJson(f.endpoints),
        },
      PairPendingFrame() => {'t': 'pairPending'},
      PairAcceptedFrame f => {
          't': 'pairAccepted',
          'name': f.name,
          'endpoints': _endpointsJson(f.endpoints),
        },
      PairRefusedFrame f => {
          't': 'pairRefused',
          'reason': switch (f.reason) {
            PairRefusal.invalid => 'invalid',
            PairRefusal.declined => 'declined',
          },
        },
    };

List<Object> _endpointsJson(List<Endpoint> endpoints) => [
      for (final e in endpoints) [e.host, e.port],
    ];

Frame _decodeBody(Uint8List body) {
  final members = _countMembers(body);
  final Object? json;
  try {
    json = jsonDecode(utf8.decode(body));
  } on FormatException {
    throw const ProtocolException('json');
  }
  if (json is! Map<String, Object?>) throw const ProtocolException('json');
  final frame = _toFrame(json);
  // jsonDecode silently keeps the last of two equal keys. No schema contains a
  // nested object, so every member counted in the text must be in this map.
  if (members != json.length) throw const ProtocolException('keys');
  return frame;
}

/// Counts the `name: value` members and enforces the nesting limit before the
/// real parser runs. Only meaningful for text which that parser then accepts.
int _countMembers(Uint8List body) {
  // utf8.decode would silently drop a byte order mark.
  if (body[0] == 0xef) throw const ProtocolException('json');
  var members = 0;
  var depth = 0;
  var inString = false;
  for (var i = 0; i < body.length; i++) {
    final c = body[i];
    if (inString) {
      if (c == 0x5c) {
        i++; // the character after a backslash never ends the string
      } else if (c == 0x22) {
        inString = false;
      }
      continue;
    }
    switch (c) {
      case 0x22: // "
        inString = true;
      case 0x3a: // :
        members++;
      case 0x5b || 0x7b: // [ {
        if (++depth > _maxDepth) throw const ProtocolException('json-depth');
      case 0x5d || 0x7d: // ] }
        depth--;
    }
  }
  return members;
}

Frame _toFrame(Map<String, Object?> json) {
  void keys(List<String> names) {
    if (json.length != names.length + 1 || !names.every(json.containsKey)) {
      throw const ProtocolException('keys');
    }
  }

  switch (json['t']) {
    case 'welcome':
      keys(const ['ready']);
      return WelcomeFrame(ready: _typed(json['ready']));
    case 'ready':
      keys(const ['ready']);
      return ReadyFrame(ready: _typed(json['ready']));
    case 'message':
      keys(const ['id', 'text']);
      return MessageFrame(id: _id(json['id']), text: _text(json['text']));
    case 'ack':
      keys(const ['id']);
      return AckFrame(_id(json['id']));
    case 'endpoints':
      keys(const ['endpoints']);
      return EndpointsFrame(_endpoints(json['endpoints']));
    case 'ping':
      keys(const []);
      return const PingFrame();
    case 'pong':
      keys(const []);
      return const PongFrame();
    case 'pairRequest':
      keys(const ['secret', 'certDer', 'name', 'endpoints']);
      return PairRequestFrame(
        secret: _bytes(json['secret'], min: 16, max: 16),
        certDer: _bytes(json['certDer'], min: 1, max: Limits.maxCertBytes),
        name: _name(json['name']),
        endpoints: _endpoints(json['endpoints']),
      );
    case 'pairPending':
      keys(const []);
      return const PairPendingFrame();
    case 'pairAccepted':
      keys(const ['name', 'endpoints']);
      return PairAcceptedFrame(
        name: _name(json['name']),
        endpoints: _endpoints(json['endpoints']),
      );
    case 'pairRefused':
      keys(const ['reason']);
      return PairRefusedFrame(switch (json['reason']) {
        'invalid' => PairRefusal.invalid,
        'declined' => PairRefusal.declined,
        _ => throw const ProtocolException('reason'),
      });
    default:
      throw const ProtocolException('type');
  }
}

T _typed<T>(Object? value) =>
    value is T ? value : throw const ProtocolException('value-type');

String _id(Object? value) {
  final id = _typed<String>(value);
  if (!_idPattern.hasMatch(id)) throw const ProtocolException('id');
  return id;
}

String _text(Object? value) {
  final text = _typed<String>(value);
  // The surrogate check must come first: utf8.encode would replace them.
  if (text.trim().isEmpty ||
      text.contains(_control) ||
      text.contains(_loneSurrogate) ||
      utf8.encode(text).length > Limits.maxTextBytes) {
    throw const ProtocolException('text');
  }
  return text;
}

/// Whether a peer would accept [name].
bool isValidName(String name) {
  try {
    _name(name);
    return true;
  } on ProtocolException {
    return false;
  }
}

String _name(Object? value) {
  final raw = _typed<String>(value);
  final name = raw.trim();
  if (raw.contains(_unsafeInName) ||
      !name.contains(_visible) ||
      name.runes.length > Limits.maxNameChars) {
    throw const ProtocolException('name');
  }
  return name;
}

List<Endpoint> _endpoints(Object? value) {
  final list = _typed<List<Object?>>(value);
  if (list.length > Limits.maxEndpoints) throw const ProtocolException('endpoints');
  final endpoints = <Endpoint>{};
  for (final item in list) {
    final pair = _typed<List<Object?>>(item);
    if (pair.length != 2) throw const ProtocolException('endpoints');
    final endpoint = Endpoint(_typed(pair[0]), _typed(pair[1]));
    ipv4Bytes(endpoint);
    if (!endpoints.add(endpoint)) throw const ProtocolException('endpoints');
  }
  return List.unmodifiable(endpoints);
}

/// The four address bytes. [Endpoint] alone lets text after a NUL through,
/// because dart:io parses up to the NUL but reports the whole string back.
Uint8List ipv4Bytes(Endpoint endpoint) {
  final bytes = InternetAddress(endpoint.host).rawAddress;
  if (bytes.join('.') != endpoint.host) {
    throw const ProtocolException('endpoint-host');
  }
  return bytes;
}

Uint8List _bytes(Object? value, {required int min, required int max}) {
  final bytes = decodeBase64Url(_typed(value));
  if (bytes.length < min || bytes.length > max) {
    throw const ProtocolException('bytes-length');
  }
  return bytes;
}
