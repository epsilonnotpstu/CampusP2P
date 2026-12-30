// Phase 0 experiment: can dart:io do pinned mutual TLS 1.3 with self-signed identities?
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/identity/cert_builder.dart';

class SpikeId {
  SpikeId(this.cn, this.cert);
  final String cn;
  final DeviceCert cert;
  String get certPem => cert.certPem;
  String get keyPem => cert.keyPem;
  Uint8List get der => cert.certDer;
}

String _hex(int n) => List.generate(n, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join();

SpikeId makeId({String? cn, DateTime? from, DateTime? to, SpikeId? signedBy}) {
  final name = cn ?? _hex(16);
  return SpikeId(name, DeviceCert.generate(subject: name, notBefore: from, notAfter: to,
      issuer: signedBy == null ? null : (subject: signedBy.cn, cert: signedBy.cert)));
}

bool same(List<int>? a, List<int> b) {
  if (a == null || a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < b.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

SecurityContext ctx(SpikeId? me, [List<SpikeId> trust = const []]) {
  final c = SecurityContext(withTrustedRoots: false)..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
  if (me != null) {
    c.useCertificateChainBytes(utf8.encode(me.certPem));
    c.usePrivateKeyBytes(utf8.encode(me.keyPem));
  }
  for (final t in trust) {
    c.setTrustedCertificatesBytes(utf8.encode(t.certPem));
  }
  return c;
}

/// Server verdicts: FRIEND, NOCERT, MISMATCH, REFUSED.
class SpikeServer {
  SpikeServer(this.me, this.friends);
  final SpikeId me;
  List<SpikeId> friends;
  late ServerSocket raw;
  final verdicts = StreamController<String>.broadcast();

  Future<void> start([int port = 0]) async {
    raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
    raw.listen((s) async {
      try {
        final t = await SecureSocket.secureServer(s, ctx(me, friends), requestClientCertificate: true)
            .timeout(const Duration(seconds: 5));
        final der = t.peerCertificate?.der;
        final v = der == null ? 'NOCERT' : friends.any((f) => same(der, f.der)) ? 'FRIEND' : 'MISMATCH';
        if (v == 'FRIEND') t.write('WELCOME');
        await t.flush();
        verdicts.add(v);
        await t.close();
      } catch (e) {
        s.destroy();
        verdicts.add('REFUSED ${e.runtimeType}');
      }
    });
  }

  /// Returns "server verdict / what the client received".
  Future<String> dial(SpikeId? as, SpikeId expect) async {
    final verdict = verdicts.stream.first.timeout(const Duration(seconds: 6), onTimeout: () => 'TIMEOUT');
    var got = '';
    try {
      final c = await SecureSocket.connect(InternetAddress.loopbackIPv4, raw.port,
          context: ctx(as), onBadCertificate: (x) => same(x.der, expect.der), timeout: const Duration(seconds: 5));
      if (!same(c.peerCertificate?.der, expect.der)) throw StateError('pin');
      got = await utf8.decoder.bind(c).join().timeout(const Duration(seconds: 5));
      c.destroy();
    } catch (e) {
      got = 'ERR ${e.runtimeType}';
    }
    return '${await verdict} / $got';
  }
}

Future<Map<String, String>> runTlsSpike() async {
  final sw = Stopwatch()..start();
  final server = makeId(), alice = makeId(), bob = makeId(), stranger = makeId();
  final keygenMs = sw.elapsedMilliseconds ~/ 4;
  final s = SpikeServer(server, [alice, bob]);
  await s.start();
  final r = <String, String>{'clock': DateTime.now().toIso8601String(), 'keygen_ms': '$keygenMs'};
  r['friend alice'] = await s.dial(alice, server);
  r['friend bob'] = await s.dial(bob, server);
  r['stranger'] = await s.dial(stranger, server);
  r['same name, other key'] = await s.dial(makeId(cn: alice.cn), server);
  r['cert signed by alice'] = await s.dial(makeId(signedBy: alice), server);
  r['no certificate'] = await s.dial(null, server);
  r['client sees wrong server'] = await s.dial(alice, stranger);
  s.friends = [bob];
  r['removed friend'] = await s.dial(alice, server);
  r['other friend still ok'] = await s.dial(bob, server);
  final old = makeId(from: DateTime.utc(2000), to: DateTime.utc(2001));
  s.friends = [old];
  r['expired cert (info)'] = await s.dial(old, server);
  await s.raw.close();
  return r;
}

/// Empty list means the experiment passed.
List<String> judge(Map<String, String> r) {
  final bad = <String>[];
  void want(String k, bool Function(String) ok) {
    if (!ok(r[k]!)) bad.add('$k => ${r[k]}');
  }
  bool friend(String v) => v == 'FRIEND / WELCOME';
  bool refused(String v) => !v.contains('FRIEND') && !v.contains('WELCOME') && !v.contains('TIMEOUT');
  want('friend alice', friend);
  want('friend bob', friend);
  want('other friend still ok', friend);
  for (final k in ['stranger', 'same name, other key', 'cert signed by alice', 'removed friend']) {
    want(k, refused);
  }
  want('no certificate', (v) => v == 'NOCERT / ');
  want('client sees wrong server', (v) => v.contains('ERR HandshakeException') && !v.contains('WELCOME'));
  return bad;
}

Future<void> main(List<String> a) async {
  if (a.isNotEmpty && a.first == 'serve') {
    final d = Directory(a[1]), me = makeId(), friend = makeId();
    File('${d.path}/friend.pem').writeAsStringSync(friend.certPem);
    File('${d.path}/friend.key').writeAsStringSync(friend.keyPem);
    File('${d.path}/server.pem').writeAsStringSync(me.certPem);
    final s = SpikeServer(me, [friend]);
    s.verdicts.stream.listen((v) => stdout.writeln('server verdict: $v'));
    await s.start(47811);
    stdout.writeln('READY');
    await Future<void>.delayed(const Duration(seconds: 12));
    exit(0);
  }
  final r = await runTlsSpike();
  r.forEach((k, v) => stdout.writeln('${k.padRight(26)} $v'));
  final bad = judge(r);
  stdout.writeln(bad.isEmpty ? 'SPIKE PASS' : 'SPIKE FAIL\n${bad.join('\n')}');
  exit(bad.isEmpty ? 0 : 1);
}
