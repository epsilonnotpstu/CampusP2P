import '../api.dart';
import 'frame_codec.dart' show decodeBase64Url, encodeBase64Url, ipv4Bytes;

const _prefix = 'campusp2p:1:';
const _maxChars = 400;
const _version = 1;
const _countAt = 1 + 32 + 16;
const _headBytes = _countAt + 1;
const _endpointBytes = 6;

final _whitespace = RegExp(r'\s+');
final _fingerprint = RegExp(r'^[0-9a-f]{64}$');

/// The text shown as a QR code or shared as a link. It contains the secret.
String encodeInvite(Invite invite) {
  final endpoints = invite.endpoints;
  if (!_fingerprint.hasMatch(invite.fingerprint) || invite.secret.length != 16) {
    throw const ProtocolException('invite');
  }
  _checkEndpoints(endpoints);
  return _prefix +
      encodeBase64Url([
        _version,
        for (var i = 0; i < 64; i += 2)
          int.parse(invite.fingerprint.substring(i, i + 2), radix: 16),
        ...invite.secret,
        endpoints.length,
        for (final e in endpoints) ...[
          ...ipv4Bytes(e),
          e.port >> 8,
          e.port & 0xff,
        ],
      ]);
}

/// Throws [ProtocolException] for anything [encodeInvite] would not produce,
/// apart from whitespace, which chat apps add when they wrap lines.
Invite decodeInvite(String input) {
  if (input.length > _maxChars) throw const ProtocolException('invite-size');
  final text = input.replaceAll(_whitespace, '');
  if (!text.startsWith(_prefix)) throw const ProtocolException('invite-prefix');
  final bytes = decodeBase64Url(text.substring(_prefix.length));
  if (bytes.length < _headBytes || bytes[0] != _version) {
    throw const ProtocolException('invite');
  }
  if (bytes.length != _headBytes + bytes[_countAt] * _endpointBytes) {
    throw const ProtocolException('invite-size');
  }
  final endpoints = [
    for (var i = _headBytes; i < bytes.length; i += _endpointBytes)
      Endpoint(bytes.sublist(i, i + 4).join('.'), bytes[i + 4] << 8 | bytes[i + 5]),
  ];
  _checkEndpoints(endpoints);
  return Invite(
    fingerprint: [
      for (final b in bytes.sublist(1, 33)) b.toRadixString(16).padLeft(2, '0'),
    ].join(),
    secret: bytes.sublist(33, _countAt),
    endpoints: List.unmodifiable(endpoints),
  );
}

void _checkEndpoints(List<Endpoint> endpoints) {
  if (endpoints.isEmpty ||
      endpoints.length > Limits.maxEndpoints ||
      endpoints.toSet().length != endpoints.length) {
    throw const ProtocolException('endpoints');
  }
}
