import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/elapsed.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:campus_p2p/core/pairing/pairing_service.dart';
import 'package:campus_p2p/core/protocol/frame_codec.dart';
import 'package:campus_p2p/core/protocol/invite_codec.dart';
import 'package:campus_p2p/core/store/encrypted_store.dart';
import 'package:flutter_test/flutter_test.dart';

final loopback = InternetAddress.loopbackIPv4;
const ttl = Duration(minutes: 5);
const short = Duration(milliseconds: 150);

/// A complete device. Its [friendLinks] handler plays the connection manager.
class Peer {
  Peer({
    this.name = 'Rafi',
    Duration Function()? clock,
    Duration approvalTimeout = const Duration(seconds: 5),
    Duration answerGrace = const Duration(seconds: 1),
  }) {
    final dir = Directory.systemTemp.createTempSync('pairing');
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
      approvalTimeout: approvalTimeout,
      answerGrace: answerGrace,
      welcomeTimeout: const Duration(milliseconds: 500),
      monotonic: clock,
    );
    pairing.requests.listen((r) {
      requests.add(r);
      unawaited(r.expired.then((_) => expired.add(r)));
      onRequest?.call(r);
    });
    transport.friendLinks.listen((link) {
      friendLinks.add(link);
      link.frames.listen((_) {}, onError: (Object _) {});
      promotions.add(pairing.promote(link.peerCertDer));
      final answer = greeting;
      if (answer != null) link.send(answer);
    });
    addTearDown(() async {
      await transport.close();
      store.close();
      dir.deleteSync(recursive: true);
    });
  }

  final id = DeviceCert.generate();
  String name;
  List<Endpoint> ownEndpoints = [Endpoint('10.1.2.3', 4000)];
  Frame? greeting = const WelcomeFrame(ready: false);
  void Function(PairingRequest)? onRequest;
  final requests = <PairingRequest>[];
  final expired = <PairingRequest>[];
  final friendLinks = <FriendLink>[];
  final promotions = <bool>[];
  late final EncryptedStore store;
  late final TlsTransport transport;
  late final DefaultPairingService pairing;
  late final Endpoint endpoint;

  Fingerprint get fingerprint => fingerprintOf(id.certDer);

  Future<void> listen() async =>
      endpoint = Endpoint('127.0.0.1', await transport.listen(address: loopback));

  String invite([Duration life = ttl]) =>
      pairing.createInvite(ttl: life, endpoints: [endpoint]);
}

/// The other end of a pairing link, driven by hand.
class Raw {
  Raw(this.link) {
    link.frames.listen(frames.add, onError: (Object _) {}, onDone: () => closed = true);
  }
  final Link link;
  final frames = <Frame>[];
  bool closed = false;

  void ask(Uint8List secret, Uint8List cert, {String name = 'Eve'}) => link.send(
        PairRequestFrame(secret: secret, certDer: cert, name: name, endpoints: const []),
      );

  bool get refusedInvalid => closed && _isRefusal(frames, PairRefusal.invalid);
}

bool _isRefusal(List<Frame> frames, PairRefusal reason) {
  final last = frames.lastOrNull;
  return last is PairRefusedFrame && last.reason == reason;
}

TlsTransport bareTransport([DeviceCert? id, List<Uint8List> trusted = const []]) {
  final t = TlsTransport(
    identity: id ?? DeviceCert.generate(),
    trustedCerts: () => trusted,
    preAuthTimeout: const Duration(seconds: 3),
  );
  addTearDown(t.close);
  return t;
}

Future<Raw> knock(Peer inviter, [TlsTransport? from]) async {
  final (link, _) = await (from ?? bareTransport())
      .dialPairing(inviter.endpoint, fingerprint: inviter.fingerprint);
  return Raw(link);
}

/// An inviter that answers a pairing request with whatever [script] sends, and
/// welcomes anyone in [trusted].
class FakeInviter {
  FakeInviter(this.script, [DeviceCert? identity]) : id = identity ?? DeviceCert.generate() {
    transport = bareTransport(id, trusted);
    transport.friendLinks.listen((link) {
      link.frames.listen((_) {}, onError: (Object _) {});
      link.send(const WelcomeFrame(ready: false));
    });
    transport.pairingLinks.listen((link) {
      final raw = Raw(link);
      links.add(raw);
      unawaited(until(() => raw.frames.isNotEmpty || raw.closed).then((_) {
        if (raw.frames.isNotEmpty) script(link);
      }));
    });
  }
  final void Function(Link) script;
  final DeviceCert id;
  final trusted = <Uint8List>[];
  final links = <Raw>[];
  late final TlsTransport transport;
  late final Endpoint endpoint;

  Future<void> listen() async =>
      endpoint = Endpoint('127.0.0.1', await transport.listen(address: loopback));

  String invite([List<Endpoint>? endpoints]) => encodeInvite(Invite(
        fingerprint: fingerprintOf(id.certDer),
        secret: Uint8List(16),
        endpoints: endpoints ?? [endpoint],
      ));
}

Future<void> until(bool Function() test, [int seconds = 4]) async {
  final clock = Stopwatch()..start();
  while (!test()) {
    if (clock.elapsed.inSeconds >= seconds) fail('condition not met in time');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Long enough for loopback traffic that should not have been sent to arrive.
Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

Future<Endpoint> deadEndpoint() async {
  final s = await ServerSocket.bind(loopback, 0);
  final e = Endpoint('127.0.0.1', s.port);
  await s.close();
  return e;
}

Matcher joinFails(JoinFailure reason) =>
    throwsA(isA<JoinException>().having((e) => e.reason, 'reason', reason));

Uint8List secretOf(String invite) => decodeInvite(invite).secret;
Uint8List wrongSecret(int i) => Uint8List(16)..[0] = i;

void main() {
  late Peer inviter, joiner;
  setUp(() async {
    inviter = Peer(name: 'Rafi');
    joiner = Peer(name: 'Mina')..ownEndpoints = [Endpoint('10.9.9.9', 5000)];
    await inviter.listen();
  });

  void expectNothingSaved() {
    expect(inviter.store.friends(), isEmpty);
    expect(joiner.store.friends(), isEmpty);
  }

  group('pairing', () {
    test('SEC-10 the invite clock counts sleep and ignores a clock set back', () {
    var monotonic = Duration.zero;
    var wall = DateTime(2026);
    final now = elapsedWithSleep(monotonic: () => monotonic, wall: () => wall);
    void pass(Duration awake, Duration onTheWall) {
      monotonic += awake;
      wall = wall.add(onTheWall);
    }

    pass(const Duration(minutes: 1), const Duration(minutes: 1));
    expect(now(), const Duration(minutes: 1));
    pass(const Duration(seconds: 1), const Duration(minutes: 40)); // asleep
    expect(now(), const Duration(minutes: 41));
    pass(const Duration(minutes: 2), const Duration(days: -400)); // set back
    expect(now(), const Duration(minutes: 43));
    pass(const Duration(minutes: 3), const Duration(minutes: 3));
    expect(now(), const Duration(minutes: 46));
  });

  test('both sides save each other', () async {
      inviter.onRequest = (r) => r.approve();
      final friend = await joiner.pairing.join(inviter.invite());

      expect(friend.certDer, inviter.id.certDer);
      expect(friend.name, 'Rafi');
      expect(friend.endpoints, [Endpoint('10.1.2.3', 4000), inviter.endpoint]);
      final saved = inviter.store.friends().single;
      expect(saved.certDer, joiner.id.certDer);
      expect(saved.name, 'Mina');
      expect(saved.endpoints, [Endpoint('10.9.9.9', 5000)]);
      expect(inviter.requests.single.name, 'Mina');
      expect(inviter.pairing.provisionalCerts, isEmpty);
      expect(inviter.expired, isEmpty);
    });

    test('works many times in a row', () async {
      inviter.onRequest = (r) => r.approve();
      for (var i = 0; i < 25; i++) {
        await joiner.pairing.join(inviter.invite());
        inviter.store.removeFriend(joiner.fingerprint);
      }
      expect(inviter.promotions, List.filled(25, true));
    });

    test('the endpoint that worked is kept within the limit', () async {
      inviter.onRequest = (r) => r.approve();
      inviter.ownEndpoints = [for (var i = 1; i <= 4; i++) Endpoint('10.0.0.$i', 80)];
      final full = await joiner.pairing.join(inviter.invite());
      expect(full.endpoints, [...inviter.ownEndpoints.take(3), inviter.endpoint]);

      inviter.ownEndpoints = [inviter.endpoint, Endpoint('10.0.0.1', 80)];
      final known = await joiner.pairing.join(inviter.invite());
      expect(known.endpoints, inviter.ownEndpoints);
    });
  });

  group('invite', () {
    test('SEC-09 two parallel redemptions give exactly one request', () async {
      final secret = secretOf(inviter.invite());
      final a = await knock(inviter), b = await knock(inviter);
      a.ask(secret, DeviceCert.generate().certDer);
      b.ask(secret, DeviceCert.generate().certDer);
      await until(() => a.refusedInvalid || b.refusedInvalid);
      await until(() => a.frames.isNotEmpty && b.frames.isNotEmpty);
      await settle();
      expect(inviter.requests, hasLength(1));
      expect([a.closed, b.closed]..sort((x, y) => x ? 1 : -1), [false, true]);
      final winner = a.closed ? b : a;
      expect(winner.frames.single, isA<PairPendingFrame>());
    });

    test('SEC-09 a used invite stays used after the first joiner fails', () async {
      final text = inviter.invite();
      inviter.onRequest = (r) => r.decline();
      await expectLater(joiner.pairing.join(text), joinFails(JoinFailure.declined));
      await expectLater(joiner.pairing.join(text), joinFails(JoinFailure.refused));
      expect(inviter.requests, hasLength(1));
      expectNothingSaved();
    });

    test('SEC-10 expiry follows the monotonic clock only', () async {
      var now = const Duration(hours: 7);
      final timed = Peer(clock: () => now);
      await timed.listen();
      final cert = DeviceCert.generate().certDer;

      var secret = secretOf(timed.invite());
      now += ttl;
      final late = await knock(timed)
        ..ask(secret, cert);
      await until(() => late.refusedInvalid);
      expect(timed.requests, isEmpty);

      secret = secretOf(timed.invite());
      now += ttl - const Duration(milliseconds: 1);
      final inTime = await knock(timed)
        ..ask(secret, cert);
      await until(() => inTime.frames.isNotEmpty);
      expect(inTime.frames.single, isA<PairPendingFrame>());
    });

    test('SEC-10 pairing never reads the wall clock itself', () {
      final source = File('lib/core/pairing/pairing_service.dart').readAsStringSync();
      expect(source, isNot(contains('DateTime')));
    });

    test('a lifetime above 30 minutes or not above zero is refused', () {
      expect(inviter.invite(Limits.linkInviteTtl), isNotEmpty);
      for (final bad in [
        Limits.linkInviteTtl + const Duration(microseconds: 1),
        Duration.zero,
        const Duration(seconds: -1),
      ]) {
        expect(() => inviter.invite(bad), throwsArgumentError);
      }
    });

    test('a link and a QR code work side by side; a third replaces the oldest', () async {
      final cert = DeviceCert.generate().certDer;
      Future<bool> works(String invite) async {
        final raw = await knock(inviter)
          ..ask(secretOf(invite), cert);
        await until(() => raw.frames.isNotEmpty || raw.refusedInvalid);
        final pending = raw.frames.firstOrNull is PairPendingFrame;
        if (pending) {
          inviter.requests.last.decline();
          await until(() => raw.closed);
        }
        return pending;
      }

      final link = inviter.invite(), qr = inviter.invite();
      inviter.pairing.cancelInvite(qr); // as when the QR page closes
      expect(await works(qr), isFalse);
      expect(await works(link), isTrue);
      expect(await works(link), isFalse);

      final all = [for (var i = 0; i < 3; i++) inviter.invite()];
      expect([for (final i in all) await works(i)], [false, true, true]);
    });

    test('wrong, used and expired secrets get the same bytes', () async {
      var now = Duration.zero;
      final timed = Peer(clock: () => now);
      await timed.listen();
      final cert = DeviceCert.generate().certDer;
      final answers = <String>{};
      Future<void> refused(Uint8List secret) async {
        final raw = await knock(timed)
          ..ask(secret, cert);
        await until(() => raw.closed);
        answers.add([for (final f in raw.frames) base64.encode(encodeFrame(f))].join('|'));
      }

      await refused(wrongSecret(1)); // no invite at all
      final used = secretOf(timed.invite());
      await refused(wrongSecret(1));
      timed.onRequest = (r) => r.decline();
      final first = await knock(timed)
        ..ask(used, cert);
      await until(() => first.closed);
      await refused(used);
      final expired = secretOf(timed.invite());
      now += ttl;
      await refused(expired);
      expect(answers, {base64.encode(encodeFrame(const PairRefusedFrame(PairRefusal.invalid)))});
    });

    test('wrong secrets do not cancel the live invite', () async {
      final cert = DeviceCert.generate().certDer;
      final secret = secretOf(inviter.invite());
      for (var i = 0; i < 25; i++) {
        final raw = await knock(inviter)
          ..ask(wrongSecret(i), cert);
        await until(() => raw.refusedInvalid);
      }
      final ok = await knock(inviter)
        ..ask(secret, cert);
      await until(() => ok.frames.isNotEmpty);
      expect(ok.frames.single, isA<PairPendingFrame>());
      inviter.requests.single.decline();
    });

    test('one connection gets one guess', () async {
      final secret = secretOf(inviter.invite());
      final cert = DeviceCert.generate().certDer;
      final raw = await knock(inviter)
        ..ask(wrongSecret(1), cert)
        ..ask(secret, cert);
      await until(() => raw.closed);
      await settle();
      expect(inviter.requests, isEmpty);
      final next = await knock(inviter)
        ..ask(secret, cert);
      await until(() => next.frames.isNotEmpty);
      expect(next.frames.single, isA<PairPendingFrame>());
    });
  });

  group('joiner requests', () {
    test('any other first frame closes the link and keeps the invite', () async {
      final secret = secretOf(inviter.invite());
      for (final frame in [
        const PingFrame(),
        MessageFrame(id: 'a' * 32, text: 'hello'), // SEC-05
        const WelcomeFrame(ready: true),
        const PairAcceptedFrame(name: 'Eve', endpoints: []),
      ]) {
        final raw = await knock(inviter);
        raw.link.send(frame);
        await until(() => raw.closed);
        expect(raw.frames, isEmpty);
      }
      expect(inviter.requests, isEmpty);
      final good = await knock(inviter)
        ..ask(secret, DeviceCert.generate().certDer);
      await until(() => good.frames.isNotEmpty);
      expect(good.frames.single, isA<PairPendingFrame>());
    });

    test('a further frame while waiting expires the request', () async {
      for (final frame in [
        const PingFrame(),
        MessageFrame(id: 'a' * 32, text: 'hello'),
      ]) {
        final secret = secretOf(inviter.invite());
        final raw = await knock(inviter)
          ..ask(secret, DeviceCert.generate().certDer);
        await until(() => raw.frames.isNotEmpty);
        raw.link.send(frame);
        await until(() => raw.closed && inviter.expired.length == inviter.requests.length);
        inviter.requests.last.approve();
        expect(inviter.pairing.provisionalCerts, isEmpty);
        expect(raw.frames, hasLength(1));
      }
    });

    test('unusable certificates and our own are refused', () async {
      for (final cert in [
        Uint8List.fromList(List.filled(300, 0x30)),
        joiner.id.certDer.sublist(0, 200),
        inviter.id.certDer,
      ]) {
        final raw = await knock(inviter)
          ..ask(secretOf(inviter.invite()), cert);
        await until(() => raw.refusedInvalid);
      }
      expect(inviter.requests, isEmpty);
      expect(inviter.pairing.provisionalCerts, isEmpty);
    });

    test('only one request is pending at a time', () async {
      final cert = DeviceCert.generate().certDer;
      final a = await knock(inviter)
        ..ask(secretOf(inviter.invite()), cert);
      await until(() => a.frames.isNotEmpty);
      final other = inviter.invite();
      final b = await knock(inviter)
        ..ask(secretOf(other), cert);
      await until(() => b.refusedInvalid);
      expect(inviter.requests, hasLength(1));
      inviter.requests.single.decline();
      await until(() => a.closed);
      // The refusal did not use up the other invite.
      final c = await knock(inviter)
        ..ask(secretOf(other), cert);
      await until(() => c.frames.isNotEmpty);
      expect(inviter.requests, hasLength(2));
    });

    test('SEC-12 declined: nothing is saved', () async {
      inviter.onRequest = (r) => r
        ..decline()
        ..approve()
        ..decline();
      await expectLater(
        joiner.pairing.join(inviter.invite()),
        joinFails(JoinFailure.declined),
      );
      expect(inviter.pairing.provisionalCerts, isEmpty);
      expect(inviter.pairing.promote(joiner.id.certDer), isFalse);
      expectNothingSaved();
    });

    test('SEC-12 unanswered: the request expires and approving is too late', () async {
      final quick = Peer(approvalTimeout: short);
      await quick.listen();
      final raw = await knock(quick)
        ..ask(secretOf(quick.invite()), joiner.id.certDer);
      await until(() => quick.expired.isNotEmpty && raw.closed);
      quick.requests.single.approve();
      expect(quick.pairing.provisionalCerts, isEmpty);
      expect(quick.pairing.promote(joiner.id.certDer), isFalse);
      expect(quick.store.friends(), isEmpty);
      expect(raw.frames.single, isA<PairPendingFrame>());
    });

    test('SEC-12 approving after the deadline fails even if the timer is late', () async {
      var now = Duration.zero;
      final timed = Peer(clock: () => now, approvalTimeout: const Duration(seconds: 30));
      await timed.listen();
      final raw = await knock(timed)
        ..ask(secretOf(timed.invite()), joiner.id.certDer);
      await until(() => timed.requests.isNotEmpty);
      now += const Duration(seconds: 30);
      timed.requests.single.approve();
      expect(timed.pairing.provisionalCerts, isEmpty);
      await until(() => raw.closed && timed.expired.isNotEmpty);
    });

    test('SEC-12 joiner disconnects: the request expires', () async {
      final raw = await knock(inviter)
        ..ask(secretOf(inviter.invite()), joiner.id.certDer);
      await until(() => inviter.requests.isNotEmpty);
      await raw.link.close();
      await until(() => inviter.expired.isNotEmpty);
      inviter.requests.single.approve();
      expect(inviter.pairing.provisionalCerts, isEmpty);
      expectNothingSaved();
    });

    test('SEC-11 somebody else\'s certificate is approved but never promoted', () async {
      var now = Duration.zero;
      final timed = Peer(clock: () => now)..onRequest = (r) => r.approve();
      await timed.listen();
      final victim = DeviceCert.generate().certDer;
      final eve = DeviceCert.generate();
      final eveTransport = bareTransport(eve);
      final raw = await knock(timed, eveTransport)
        ..ask(secretOf(timed.invite()), victim);
      await until(() => raw.closed);
      expect(raw.frames.last, isA<PairAcceptedFrame>());
      expect(timed.pairing.provisionalCerts, [victim]);

      try {
        final link = await eveTransport.dial(timed.endpoint, certDer: timed.id.certDer);
        final reply = Raw(link);
        await until(() => reply.closed);
        expect(reply.frames, isEmpty);
      } on Exception catch (_) {
        // Being refused during the handshake is just as good.
      }
      expect(timed.friendLinks, isEmpty);
      expect(timed.pairing.promote(eve.certDer), isFalse);
      expect(timed.store.friends(), isEmpty);

      now += const Duration(seconds: 60);
      expect(timed.pairing.provisionalCerts, isEmpty);
      expect(timed.pairing.promote(victim), isFalse);
      expect(timed.store.friends(), isEmpty);
    });

    test('promote accepts only the exact certificate, once', () async {
      inviter.onRequest = (r) => r.approve();
      final raw = await knock(inviter)
        ..ask(secretOf(inviter.invite()), joiner.id.certDer, name: 'Mina');
      await until(() => raw.closed);
      final altered = Uint8List.fromList(joiner.id.certDer)..last ^= 1;
      expect(inviter.pairing.promote(altered), isFalse);
      expect(inviter.pairing.promote(Uint8List(0)), isFalse);
      expect(inviter.store.friends(), isEmpty);
      expect(inviter.pairing.promote(joiner.id.certDer), isTrue);
      expect(inviter.pairing.promote(joiner.id.certDer), isFalse);
      expect(inviter.store.friends().single.name, 'Mina');
    });

    test('an invalid own name fails cleanly on approval', () async {
      inviter
        ..name = '\u202e'
        ..onRequest = (r) => r.approve();
      await expectLater(joiner.pairing.join(inviter.invite()), joinFails(JoinFailure.failed));
      expect(inviter.pairing.provisionalCerts, isEmpty);
      expectNothingSaved();
      inviter.name = 'Rafi';
      await joiner.pairing.join(inviter.invite());
    });
  });

  group('contacts', () {
    test('SEC-13 both new contacts are unverified and cannot exchange messages', () async {
      inviter.onRequest = (r) => r.approve();
      final friend = await joiner.pairing.join(inviter.invite());
      expect(friend.verified, isFalse);
      for (final (store, peer) in [
        (joiner.store, inviter.fingerprint),
        (inviter.store, joiner.fingerprint),
      ]) {
        expect(store.friend(peer)!.verified, isFalse);
        expect(() => store.queueOutgoing(peer, 'x'), throwsA(isA<NotVerifiedException>()));
        expect(() => store.storeIncoming(peer, 'a' * 32, 'x'),
            throwsA(isA<NotVerifiedException>()));
      }
    });

    test('an existing friend needs approval again and keeps its state', () async {
      inviter.store.addContact(certDer: joiner.id.certDer, name: 'Old', endpoints: []);
      inviter.store.setVerified(joiner.fingerprint, true);
      inviter.onRequest = (r) => r.decline();
      await expectLater(
          joiner.pairing.join(inviter.invite()), joinFails(JoinFailure.declined));
      expect(inviter.store.friends().single.endpoints, isEmpty);

      inviter.onRequest = (r) => r.approve();
      await joiner.pairing.join(inviter.invite());
      final friend = inviter.store.friends().single;
      expect((friend.name, friend.verified), ('Old', true));
      expect(friend.endpoints, isEmpty); // new ones only arrive on their own link
    });

    test('SEC-14 same name, new key: a separate unverified contact', () async {
      final oldKey = DeviceCert.generate().certDer;
      for (final (peer, name) in [(inviter, 'Mina'), (joiner, 'Rafi')]) {
        peer.store.addContact(certDer: oldKey, name: name, endpoints: []);
        peer.store.setVerified(fingerprintOf(oldKey), true);
      }
      inviter.onRequest = (r) => r.approve();
      await joiner.pairing.join(inviter.invite());
      for (final (peer, name) in [(inviter, 'Mina'), (joiner, 'Rafi')]) {
        final friends = peer.store.friends();
        expect([for (final f in friends) (f.name, f.verified)], [(name, true), (name, false)]);
        expect(friends.first.certDer, oldKey);
        expect(friends.first.endpoints, isEmpty);
      }
    });
  });

  group('join', () {
    test('SEC-08 withheld or wrong welcome: the joiner saves nothing', () async {
      inviter.onRequest = (r) => r.approve();
      for (final answer in [null, const PingFrame(), const ReadyFrame(ready: true)]) {
        inviter.greeting = answer;
        await expectLater(
            joiner.pairing.join(inviter.invite()), joinFails(JoinFailure.failed));
        expect(joiner.store.friends(), isEmpty);
        // The timeout closed the socket; it did not just give up waiting.
        await inviter.friendLinks.last.done.timeout(const Duration(seconds: 2));
      }
      expect(inviter.friendLinks, hasLength(3));
    });

    test('SEC-08 accepted without being trusted: the joiner saves nothing', () async {
      final fake = FakeInviter((link) => link
        ..send(const PairPendingFrame())
        ..send(const PairAcceptedFrame(name: 'Rafi', endpoints: [])));
      await fake.listen();
      await expectLater(joiner.pairing.join(fake.invite()), joinFails(JoinFailure.failed));
      expect(joiner.store.friends(), isEmpty);
    });

    test('SEC-02 a substituted server never receives the secret', () async {
      final eve = FakeInviter((link) => link.send(const PairPendingFrame()));
      await eve.listen();
      await expectLater(
        joiner.pairing.join(encodeInvite(Invite(
          fingerprint: inviter.fingerprint,
          secret: Uint8List(16),
          endpoints: [eve.endpoint],
        ))),
        joinFails(JoinFailure.unreachable),
      );
      await settle();
      expect([for (final l in eve.links) ...l.frames], isEmpty);

      // The next endpoint in the same invite still works.
      inviter.onRequest = (r) => r.approve();
      final text = inviter.pairing
          .createInvite(ttl: ttl, endpoints: [eve.endpoint, inviter.endpoint]);
      final friend = await joiner.pairing.join(text);
      expect(friend.endpoints, contains(inviter.endpoint));
      expect(friend.endpoints, isNot(contains(eve.endpoint)));
      expect([for (final l in eve.links) ...l.frames], isEmpty);
    });

    test('only the first endpoint that answers gets the secret', () async {
      void refuse(Link link) => link.send(const PairRefusedFrame(PairRefusal.invalid));
      final first = FakeInviter(refuse);
      final second = FakeInviter(refuse, first.id);
      await first.listen();
      await second.listen();
      final text = first.invite([await deadEndpoint(), first.endpoint, second.endpoint]);
      await expectLater(joiner.pairing.join(text), joinFails(JoinFailure.refused));
      await settle();
      expect(first.links.single.frames.single, isA<PairRequestFrame>());
      expect(second.links, isEmpty);
    });

    test('answers out of order fail', () async {
      const accepted = PairAcceptedFrame(name: 'Rafi', endpoints: []);
      for (final answers in <List<Frame>>[
        [accepted],
        [const PingFrame()],
        [MessageFrame(id: 'a' * 32, text: 'hello')],
        [const PairPendingFrame(), const PairPendingFrame()],
        [const PairPendingFrame(), const WelcomeFrame(ready: true)],
      ]) {
        // It would welcome the joiner, so only the order makes this fail.
        final fake = FakeInviter((link) => answers.forEach(link.send))
          ..trusted.add(joiner.id.certDer);
        await fake.listen();
        await expectLater(joiner.pairing.join(fake.invite()), joinFails(JoinFailure.failed));
        await until(() => fake.links.single.closed);
      }
      expect(joiner.store.friends(), isEmpty);
    });

    test('a silent inviter is given up on and disconnected', () async {
      final hasty = Peer(approvalTimeout: short, answerGrace: short);
      for (final answers in <List<Frame>>[
        [],
        [const PairPendingFrame()],
      ]) {
        final fake = FakeInviter((link) => answers.forEach(link.send));
        await fake.listen();
        await expectLater(hasty.pairing.join(fake.invite()), joinFails(JoinFailure.failed));
        await until(() => fake.links.single.closed);
      }
      expect(hasty.store.friends(), isEmpty);
    });

    test('bad invites and our own are invalid', () async {
      await joiner.listen();
      for (final text in ['', 'hello', '${inviter.invite()}AAAA', joiner.invite()]) {
        await expectLater(joiner.pairing.join(text), joinFails(JoinFailure.invalidInvite));
      }
    });

    test('nobody listening is unreachable', () async {
      final text = inviter.pairing.createInvite(ttl: ttl, endpoints: [await deadEndpoint()]);
      await expectLater(joiner.pairing.join(text), joinFails(JoinFailure.unreachable));
    });

    test('an invalid own name fails before the secret is sent', () async {
      joiner.name = '';
      final text = inviter.invite();
      await expectLater(joiner.pairing.join(text), joinFails(JoinFailure.failed));
      joiner.name = 'Mina';
      inviter.onRequest = (r) => r.approve();
      await joiner.pairing.join(text);
    });
  });

  test('SEC-30 nothing secret is printed, thrown or left unhandled', () async {
    final output = StringBuffer();
    final finished = Completer<void>();
    late String text;
    runZonedGuarded(
      () async {
        // Built inside the zone so that every callback of theirs runs in it.
        final a = Peer(name: 'NameOfA'), b = Peer(name: 'NameOfB');
        await a.listen();
        Future<void> attempt() async {
          text = a.invite();
          try {
            await b.pairing.join(text);
          } catch (e, s) {
            output.write('$e $s');
          }
        }

        a.onRequest = (r) => r.decline();
        await attempt();
        a
          ..onRequest = ((r) => r.approve())
          ..name = 'NameOfA\u202e';
        await attempt();
        a
          ..name = 'NameOfA'
          ..greeting = null;
        await attempt();
        try {
          await b.pairing.join('${text}x');
        } catch (e, s) {
          output.write('$e $s');
        }
        a.greeting = const WelcomeFrame(ready: false);
        await attempt();
        output.write('${a.requests.last} ${a.pairing} ${b.store.friends().length} saved');
        for (final secret in [
          text.substring(12),
          encodeBase64Url(secretOf(text)),
          '${secretOf(text)}',
          encodeBase64Url(a.id.certDer).substring(0, 40),
          base64.encode(b.id.keyDer).substring(0, 40),
          a.fingerprint,
          b.fingerprint,
          'NameOf',
          '127.0.0.1',
          '10.1.2.3',
        ]) {
          expect(output.toString(), isNot(contains(secret)));
        }
        expect(output.toString(), contains('1 saved'));
        finished.complete();
      },
      (e, s) {
        output.write('unhandled $e');
        if (!finished.isCompleted) finished.completeError(e, s);
      },
      zoneSpecification: ZoneSpecification(print: (_, _, _, line) => output.write(line)),
    );
    await finished.future;
    expect(output.toString(), isNot(contains('unhandled')));
    final source = File('lib/core/pairing/pairing_service.dart').readAsStringSync();
    expect(source, isNot(matches(RegExp(r'\b(print|debugPrint|log|stdout|stderr)\b'))));
  });
}
