import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// Builds the self-signed P-256 certificate that identifies one device.
///
/// This file only writes DER. Key generation and ECDSA come from pointycastle,
/// and all randomness from [Random.secure].
class DeviceCert {
  DeviceCert._(this.certDer, this.keyDer);

  /// X.509 v3 certificate. Peers pin these exact bytes.
  final Uint8List certDer;

  /// SEC 1 ECPrivateKey (RFC 5915). Secret.
  final Uint8List keyDer;

  String get certPem => _pem('CERTIFICATE', certDer);
  String get keyPem => _pem('EC PRIVATE KEY', keyDer);

  static String certToPem(Uint8List der) => _pem('CERTIFICATE', der);

  /// Creates a new identity. The subject is random so that it reveals nothing
  /// and never collides with another trusted certificate's subject.
  ///
  /// Validity covers 1970 to 2049 because devices may have a wrong clock.
  /// [subject], [notBefore], [notAfter] and [issuer] exist for negative tests.
  static DeviceCert generate({
    String? subject,
    DateTime? notBefore,
    DateTime? notAfter,
    ({String subject, DeviceCert cert})? issuer,
  }) {
    final curve = ECCurve_secp256r1();
    final random = FortunaRandom()..seed(KeyParameter(_randomBytes(32)));
    final pair = (ECKeyGenerator()
          ..init(ParametersWithRandom(ECKeyGeneratorParameters(curve), random)))
        .generateKeyPair();
    final d = _fixed32(pair.privateKey.d!);
    final q = pair.publicKey.Q!.getEncoded(false);

    final name = subject ?? _hex(_randomBytes(16));
    final serial = _randomBytes(16);
    serial[0] = (serial[0] & 0x3f) | 0x40; // positive, minimal, 16 bytes
    final algorithm = _seq([_oid(_ecdsaWithSha256)]);
    final tbs = _seq([
      _tlv(0xa0, _tlv(0x02, [2])), // version 3
      _tlv(0x02, serial),
      algorithm,
      _name(issuer?.subject ?? name),
      _seq([
        _utcTime(notBefore ?? DateTime.utc(1970)),
        _utcTime(notAfter ?? DateTime.utc(2049, 12, 31)),
      ]),
      _name(name),
      _seq([
        _seq([_oid(_ecPublicKey), _oid(_prime256v1)]),
        _bitString(q),
      ]),
      _tlv(
        0xa3,
        _seq([
          // Not a CA. No keyUsage: BoringSSL rejects a pinned self-signed client
          // certificate whose keyUsage lacks keyCertSign (measured in phase 0).
          _seq([_oid(_basicConstraints), _true, _tlv(0x04, _seq([]))]),
        ]),
      ),
    ]);

    final signingKey = issuer == null
        ? pair.privateKey
        : ECPrivateKey(_scalarOf(issuer.cert.keyDer), curve);
    // Deterministic nonce (RFC 6979): no dependence on randomness when signing.
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter<ECPrivateKey>(signingKey));
    final sig = signer.generateSignature(tbs) as ECSignature;

    final certDer = _seq([
      tbs,
      algorithm,
      _bitString(_seq([_integer(sig.r), _integer(sig.s)])),
    ]);
    final keyDer = _seq([
      _tlv(0x02, [1]),
      _tlv(0x04, d),
      _tlv(0xa0, _oid(_prime256v1)),
      _tlv(0xa1, _bitString(q)),
    ]);
    return DeviceCert._(certDer, keyDer);
  }

  /// Restores a stored identity. Throws a [FormatException] without content
  /// unless [keyDer] is a key in our own layout and its public point, computed
  /// again from the secret scalar, is the public key of [certDer].
  factory DeviceCert.fromDer(Uint8List certDer, Uint8List keyDer) {
    const invalid = FormatException('invalid identity');
    if (keyDer.length != 121) throw invalid;
    final curve = ECCurve_secp256r1();
    final d = _scalarOf(keyDer);
    if (d == BigInt.zero || d >= curve.n) throw invalid;
    final q = (curve.G * d)!.getEncoded(false);
    final expectedKey = _seq([
      _tlv(0x02, [1]),
      _tlv(0x04, _fixed32(d)),
      _tlv(0xa0, _oid(_prime256v1)),
      _tlv(0xa1, _bitString(q)),
    ]);
    if (_hex(keyDer) != _hex(expectedKey)) throw invalid;

    // Reads the header of the DER element at [at], which must end by [limit].
    ({int body, int end}) element(int at, int limit) {
      if (at + 2 > limit) throw invalid;
      var body = at + 2;
      var length = certDer[at + 1];
      if (length >= 0x80) {
        final count = length - 0x80;
        if (count < 1 || count > 2 || body + count > limit) throw invalid;
        length = 0;
        for (var i = 0; i < count; i++) {
          length = length << 8 | certDer[body++];
        }
      }
      if (body + length > limit) throw invalid;
      return (body: body, end: body + length);
    }

    final certificate = element(0, certDer.length);
    if (certificate.end != certDer.length) throw invalid;
    final tbs = element(certificate.body, certificate.end);
    // Version, serial, algorithm, issuer, validity and subject come first.
    var at = tbs.body;
    for (var i = 0; i < 6; i++) {
      at = element(at, tbs.end).end;
    }
    final publicKey = certDer.sublist(at, element(at, tbs.end).end);
    final expectedPublicKey = _seq([
      _seq([_oid(_ecPublicKey), _oid(_prime256v1)]),
      _bitString(q),
    ]);
    if (_hex(publicKey) != _hex(expectedPublicKey)) throw invalid;
    return DeviceCert._(Uint8List.fromList(certDer), Uint8List.fromList(keyDer));
  }

  static const _ecdsaWithSha256 = [0x2a, 0x86, 0x48, 0xce, 0x3d, 4, 3, 2];
  static const _ecPublicKey = [0x2a, 0x86, 0x48, 0xce, 0x3d, 2, 1];
  static const _prime256v1 = [0x2a, 0x86, 0x48, 0xce, 0x3d, 3, 1, 7];
  static const _commonName = [0x55, 4, 3];
  static const _basicConstraints = [0x55, 0x1d, 0x13];
  static final _true = _tlv(0x01, [0xff]);

  static Uint8List _tlv(int tag, List<int> body) {
    final n = body.length;
    if (n > 0xffff) throw ArgumentError('DER body too long');
    return Uint8List.fromList([
      tag,
      if (n < 0x80) n else if (n < 0x100) ...[0x81, n] else ...[0x82, n >> 8, n & 0xff],
      ...body,
    ]);
  }

  static Uint8List _seq(List<List<int>> parts) =>
      _tlv(0x30, [for (final p in parts) ...p]);
  static Uint8List _oid(List<int> body) => _tlv(0x06, body);
  static Uint8List _bitString(List<int> body) => _tlv(0x03, [0, ...body]);
  static Uint8List _name(String cn) => _seq([
        _tlv(0x31, _seq([_oid(_commonName), _tlv(0x0c, utf8.encode(cn))])),
      ]);

  static Uint8List _integer(BigInt v) {
    var bytes = _fixed32(v).skipWhile((b) => b == 0).toList();
    if (bytes.isEmpty || bytes.first >= 0x80) bytes = [0, ...bytes];
    return _tlv(0x02, bytes);
  }

  static Uint8List _utcTime(DateTime t) {
    if (t.year < 1950 || t.year > 2049) throw ArgumentError('UTCTime range');
    String two(int v) => v.toString().padLeft(2, '0');
    return _tlv(
      0x17,
      ascii.encode('${two(t.year % 100)}${two(t.month)}${two(t.day)}'
          '${two(t.hour)}${two(t.minute)}${two(t.second)}Z'),
    );
  }

  static Uint8List _fixed32(BigInt v) {
    final out = Uint8List(32);
    for (var i = 31; i >= 0; i--) {
      out[i] = (v & BigInt.from(0xff)).toInt();
      v >>= 8;
    }
    if (v != BigInt.zero) throw ArgumentError('value exceeds 32 bytes');
    return out;
  }

  // In our own fixed layout the scalar sits at bytes 7..38.
  static BigInt _scalarOf(Uint8List keyDer) =>
      BigInt.parse(_hex(keyDer.sublist(7, 39)), radix: 16);

  static Uint8List _randomBytes(int n) {
    final r = Random.secure();
    return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
  }

  static String _hex(List<int> b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  static String _pem(String label, Uint8List der) {
    final b64 = base64.encode(der);
    final lines = [
      for (var i = 0; i < b64.length; i += 64)
        b64.substring(i, min(i + 64, b64.length)),
    ];
    return '-----BEGIN $label-----\n${lines.join('\n')}\n-----END $label-----\n';
  }
}
