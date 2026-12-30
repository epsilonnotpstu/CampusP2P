import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:campus_p2p/core/pairing/pairing_service.dart';
import 'package:campus_p2p/core/protocol/invite_codec.dart';
import 'package:campus_p2p/core/store/encrypted_store.dart';
import 'package:flutter_test/flutter_test.dart';

final loopback = InternetAddress.loopbackIPv4;

/// A device whose friend links are handled as the connection manager does.
class Peer {
  Peer({DeviceCert? identity, this.name = 'Rafi'}) : id = identity ?? DeviceCert.generate() {
    final dir = Directory.systemTemp.createTempSync('a_pairing');
    store = EncryptedStore.open(path: '${dir.path}/db', key: Uint8List(32));
    transport = TlsTransport(
      identity: id,
      trustedCerts: () => [
        for (final f in store.friends()) f.certDer,
        ...pairing.provisionalCerts,
      ],
      preAuthTimeout: const Duration(seconds: 3),
    );
    pairing = DefaultPairingService(
      transport: transport,
      store: store,
      identity: id,
      ownName: () => name,
      ownEndpoints: () => ownEndpoints,
      welcomeTimeout: const Duration(seconds: 1),
    );
    pairing.requests.listen((r) => r.approve());
    transport.friendLinks.listen((link) {
      link.frames.listen((_) {}, onError: (Object _) {});
      pairing.promote(link.peerCertDer);
      if (store.friend(link.peer) == null) {
        unawaited(link.close());
      } else {
        link.send(const WelcomeFrame(ready: false));
      }
    });
    addTearDown(() async {
      await transport.close();
      store.close();
      dir.deleteSync(recursive: true);
    });
  }

  final DeviceCert id;
  final String name;
  List<Endpoint> ownEndpoints = [Endpoint('10.1.2.3', 4000)];
  late final EncryptedStore store;
  late final TlsTransport transport;
  late final DefaultPairingService pairing;
  late final Endpoint endpoint;

  Fingerprint get fingerprint => fingerprintOf(id.certDer);

  Future<void> listen() async =>
      endpoint = Endpoint('127.0.0.1', await transport.listen(address: loopback));

  String invite() =>
      pairing.createInvite(ttl: const Duration(minutes: 5), endpoints: [endpoint]);
}

TlsTransport bare([DeviceCert? id]) {
  final t = TlsTransport(
    identity: id ?? DeviceCert.generate(),
    trustedCerts: () => const [],
    preAuthTimeout: const Duration(seconds: 3),
  );
  addTearDown(t.close);
  return t;
}

/// Sends one pairing request and returns everything the inviter answered.
Future<List<Frame>> ask(TlsTransport from, Peer inviter, Uint8List secret, Uint8List cert,
    {String name = 'Mina', List<Endpoint> endpoints = const []}) async {
  final (link, _) =
      await from.dialPairing(inviter.endpoint, fingerprint: inviter.fingerprint);
  final frames = <Frame>[];
  final closed = Completer<void>();
  link.frames.listen(frames.add, onError: (Object _) {}, onDone: closed.complete);
  link.send(PairRequestFrame(
      secret: secret, certDer: cert, name: name, endpoints: endpoints));
  await closed.future.timeout(const Duration(seconds: 4));
  return frames;
}

/// True when [inviter] welcomes a friend link from [id].
Future<bool> welcomed(DeviceCert id, Peer inviter) async {
  try {
    final link = await bare(id).dial(inviter.endpoint, certDer: inviter.id.certDer);
    final first = await link.frames.first.timeout(const Duration(seconds: 3));
    return first is WelcomeFrame;
  } on Object catch (_) {
    return false;
  }
}

Uint8List secretOf(String invite) => decodeInvite(invite).secret;

/// Where the serial number starts, just after the version.
int _serialAt(Uint8List cert) {
  const before = [0xa0, 3, 2, 1, 2, 2, 16];
  for (var i = 0; i + before.length <= cert.length; i++) {
    if (sameBytes(cert.sublist(i, i + before.length), before)) return i + before.length;
  }
  throw StateError('unexpected layout');
}

void main() {
  late Peer owner;
  setUp(() async {
    owner = Peer();
    await owner.listen();
  });

  for (final eveFirst in [true, false]) {
    test('a contact imitating a certificate cannot lock out its owner, eveFirst=$eveFirst',
        () async {
      final victim = DeviceCert.generate(subject: 'subject-of-the-victim');
      final sameSubject = DeviceCert.generate(subject: 'subject-of-the-victim').certDer;
      final sameKey = Uint8List.fromList(victim.certDer);
      sameKey[_serialAt(sameKey) + 5] ^= 1;
      for (final eve in [sameSubject, sameKey]) {
        for (final cert in eveFirst ? [eve, victim.certDer] : [victim.certDer, eve]) {
          owner.store.addContact(certDer: cert, name: 'x', endpoints: const []);
        }
        expect(await welcomed(victim, owner), isTrue, reason: 'the honest friend is refused');
        for (final f in owner.store.friends()) {
          owner.store.removeFriend(f.fingerprint);
        }
      }
    });
  }

  test('a stranger without the secret cannot cancel an invite', () async {
    final text = owner.invite();
    final stranger = bare();
    for (var i = 0; i < 20; i++) {
      await ask(stranger, owner, Uint8List(16)..[0] = i, DeviceCert.generate().certDer);
    }
    final joiner = Peer(name: 'Mina');
    final reason = await joiner.pairing
        .join(text)
        .then<Object?>((_) => null, onError: (Object e) => (e as JoinException).reason);
    expect(reason, isNull, reason: 'the honest joiner holds an unused, unexpired invite');
  });

  test("a request with a friend's certificate cannot change that friend", () async {
    final bob = DeviceCert.generate();
    final bobPrint = fingerprintOf(bob.certDer);
    final home = Endpoint('10.5.5.5', 5000);
    owner.store
      ..addContact(certDer: bob.certDer, name: 'Bob', endpoints: [home])
      ..setVerified(bobPrint, true);
    // Eve knows Bob's certificate: his listener shows it to anyone.
    final frames = await ask(bare(), owner, secretOf(owner.invite()), bob.certDer,
        endpoints: [Endpoint('10.66.66.66', 666)]);
    expect(frames.last, isA<PairAcceptedFrame>());

    expect(await welcomed(bob, owner), isTrue); // Bob's ordinary reconnect
    expect([for (final e in owner.store.friend(bobPrint)!.endpoints) e.host], [home.host]);
  });
}
