import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:campus_p2p/core/protocol/invite_codec.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/end_to_end_test.dart' show Device, until;

/// A stranger or contact with software of its own against one complete core.
void main() {
  late Device a;
  late DeviceCert evil;
  late TlsTransport evilTransport;
  late Endpoint target;

  setUp(() async {
    a = Device('a');
    await a.boot();
    a.core.ownName = 'a';
    target = Endpoint('127.0.0.1', a.core.listenPort);
    evil = DeviceCert.generate();
    evilTransport = TlsTransport(identity: evil, trustedCerts: () => const []);
  });
  tearDown(() async {
    await evilTransport.close();
    await a.core.shutdown();
    a.dir.deleteSync(recursive: true);
  });

  Future<List<Frame>> ask(Uint8List secret) async {
    final (link, _) = await evilTransport.dialPairing(target, fingerprint: a.core.self);
    final frames = <Frame>[];
    link.frames.listen(frames.add, onError: (Object _) {});
    link.send(PairRequestFrame(
        secret: secret, certDer: evil.certDer, name: 'evil', endpoints: const []));
    await link.done.timeout(const Duration(seconds: 5));
    return frames;
  }

  Uint8List newInvite() => decodeInvite(a.core.pairing
          .createInvite(ttl: Limits.linkInviteTtl, endpoints: [target]))
      .secret;

  Future<FriendLink> dial() async {
    final certDer = await _certOf(evilTransport, target, a.core.self);
    final link = await evilTransport.dial(target, certDer: certDer);
    link.frames.listen((_) {}, onError: (Object _) {});
    link.send(const WelcomeFrame(ready: true));
    return link;
  }

  test('SEC-15 a removed contact does not return through an approval given before', () async {
    a.core.pairing.requests.listen((r) => r.approve());
    final fp = fingerprintOf(evil.certDer);
    expect((await ask(newInvite())).last, isA<PairAcceptedFrame>());
    final first = await dial();
    await until(() => a.core.store.friend(fp) != null, 'the contact was saved');
    // Pairs once more, but does not connect with the new approval yet.
    expect((await ask(newInvite())).last, isA<PairAcceptedFrame>());
    await a.core.connections.removeFriend(fp);
    await first.done.timeout(const Duration(seconds: 3));
    expect(a.core.store.friend(fp), isNull);

    final again = await dial();
    await again.done.timeout(const Duration(seconds: 1), onTimeout: () {});
    expect(a.core.store.friend(fp), isNull, reason: 'the removed contact is back');
  });

  test('a stranger without the secret cannot cancel a live invite', () async {
    final secret = newInvite();
    for (var i = 0; i < 20; i++) {
      await ask(Uint8List(16)..[0] = i);
    }
    a.core.pairing.requests.listen((r) => r.approve());
    expect((await ask(secret)).last, isA<PairAcceptedFrame>());
  });
}

Future<Uint8List> _certOf(TlsTransport t, Endpoint e, Fingerprint fp) async {
  final (link, der) = await t.dialPairing(e, fingerprint: fp);
  await link.close();
  return der;
}
