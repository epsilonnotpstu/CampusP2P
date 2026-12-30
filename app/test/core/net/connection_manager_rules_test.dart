import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/connection_manager.dart';
import 'package:campus_p2p/core/store/encrypted_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Session and dialling rules against a scripted peer.

EncryptedStore newStore() {
  final dir = Directory.systemTemp.createTempSync('conn');
  final random = Random.secure();
  final store = EncryptedStore.open(
    path: '${dir.path}/db',
    key: Uint8List.fromList([for (var i = 0; i < 32; i++) random.nextInt(256)]),
  );
  addTearDown(() {
    store.close();
    dir.deleteSync(recursive: true);
  });
  return store;
}

Future<void> until(bool Function() test, [int seconds = 5]) async {
  final clock = Stopwatch()..start();
  while (!test()) {
    if (clock.elapsed.inSeconds >= seconds) fail('condition not met in time');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class FakePairing implements PairingService {
  final promoted = <Uint8List>[];
  bool Function(Uint8List der) onPromote = (_) => false;

  @override
  bool promote(Uint8List certDer) {
    promoted.add(certDer);
    return onPromote(certDer);
  }

  @override
  List<Uint8List> get provisionalCerts => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeLink implements FriendLink {
  FakeLink(this.peerCertDer, {this.outbound = false, Fingerprint? peer})
      : peer = peer ?? fingerprintOf(peerCertDer);
  @override
  final Uint8List peerCertDer;
  @override
  final Fingerprint peer;
  @override
  final bool outbound;
  final sent = <Frame>[];
  final _frames = StreamController<Frame>();
  final _done = Completer<void>();

  bool get closed => _done.isCompleted;
  List<T> all<T extends Frame>() => sent.whereType<T>().toList();
  List<String> get texts => [for (final m in all<MessageFrame>()) m.text];

  void receive(Frame frame) {
    if (!closed) _frames.add(frame);
  }

  @override
  Stream<Frame> get frames => _frames.stream;
  @override
  void send(Frame frame) {
    if (!closed) sent.add(frame);
  }

  @override
  Future<void> close() async {
    if (closed) return;
    _done.complete();
    unawaited(_frames.close());
  }

  @override
  Future<void> get done => _done.future;
}

class FakeTransport implements SecureTransport {
  final inbound = StreamController<FriendLink>();
  final dialled = <Endpoint>[];
  Future<FriendLink> Function(Endpoint endpoint, Uint8List certDer) onDial =
      (_, _) async => throw const SocketException('refused');

  @override
  Stream<FriendLink> get friendLinks => inbound.stream;
  @override
  Future<FriendLink> dial(Endpoint endpoint, {required Uint8List certDer}) {
    dialled.add(endpoint);
    return onDial(endpoint, certDer);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List certOf(int n) => Uint8List.fromList([48, n, 1, 2, 3]);
final cert = certOf(1);
final fp = fingerprintOf(cert);
String id(int n) => n.toRadixString(16).padLeft(32, '0');
Endpoint at(int n) => Endpoint('10.0.0.$n', 5000);

const pairFrames = <Frame>[
  PairPendingFrame(),
  PairRefusedFrame(PairRefusal.invalid),
  PairAcceptedFrame(name: 'x', endpoints: []),
];

/// Lets everything run that does not wait for a timer.
Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 5));

void main() {
  late EncryptedStore store;
  late FakeTransport transport;
  late FakePairing pairing;
  late DefaultConnectionManager manager;
  late List<Fingerprint> presence;

  /// [self] below or above every hash decides who wins rule 11.
  Future<void> begin({
    ConnectionLimits limits = const ConnectionLimits(),
    String self = '',
    bool Function()? mayDial,
  }) async {
    manager = DefaultConnectionManager(
      mayDial: mayDial ?? () => true,
      transport: transport,
      store: store,
      pairing: pairing,
      self: self,
      limits: limits,
      random: Random(1),
    );
    manager.presence.listen(presence.add);
    addTearDown(manager.stop);
    await manager.start();
    await settle();
  }

  void addFriend(int n, {bool verified = true, List<Endpoint> endpoints = const []}) {
    store.addContact(certDer: certOf(n), name: 'f$n', endpoints: endpoints);
    store.setVerified(fingerprintOf(certOf(n)), verified);
  }

  /// A link on which the peer has said welcome, unless [ready] is null.
  Future<FakeLink> connect({bool? ready = true, int friend = 1}) async {
    final link = FakeLink(certOf(friend));
    transport.inbound.add(link);
    if (ready != null) {
      link.receive(WelcomeFrame(ready: ready));
      link.receive(const EndpointsFrame([]));
    }
    await settle();
    return link;
  }

  setUp(() {
    store = newStore();
    transport = FakeTransport();
    pairing = FakePairing();
    presence = [];
  });

  group('welcome', () {
    test('SEC-08 without a welcome nothing is sent and the message stays queued', () async {
      addFriend(1);
      await begin(limits: const ConnectionLimits(welcomeTimeout: Duration(milliseconds: 80)));
      final link = await connect(ready: null);
      manager.sendMessage(fp, 'hello');
      manager.setOwnEndpoints([at(9)]);
      await settle();
      expect(link.sent.single, isA<WelcomeFrame>());
      expect(manager.isOnline(fp), isFalse);
      await until(() => link.closed);
      expect(store.pending(fp).single.text, 'hello');
      expect(presence, isEmpty);
    });

    test('any other first frame closes the link without effect', () async {
      addFriend(1);
      await begin();
      final frames = <Frame>[
        MessageFrame(id: id(1), text: 'early'),
        const ReadyFrame(ready: true),
        EndpointsFrame([at(1)]),
        const PingFrame(),
        ...pairFrames,
      ];
      for (final frame in frames) {
        final link = await connect(ready: null);
        link.receive(frame);
        await settle();
        expect(link.closed, isTrue, reason: '${frame.runtimeType}');
      }
      expect(store.messages(fp), isEmpty);
      expect(store.friend(fp)!.endpoints, isEmpty);
    });

    test('a second welcome or a Pair frame closes only that link', () async {
      addFriend(1);
      addFriend(2);
      await begin();
      final other = await connect(friend: 2);
      final frames = <Frame>[
        const WelcomeFrame(ready: true),
        ...pairFrames,
        PairRequestFrame(
            secret: Uint8List(16), certDer: cert, name: 'x', endpoints: const []),
      ];
      for (final frame in frames) {
        final link = await connect();
        expect(manager.isOnline(fp), isTrue);
        link.receive(frame);
        await settle();
        expect(link.closed, isTrue, reason: '${frame.runtimeType}');
        expect(manager.isOnline(fp), isFalse);
      }
      expect(other.closed, isFalse);
    });

    test('endpoints are announced first, then the queue in order', () async {
      addFriend(1);
      await begin();
      manager.setOwnEndpoints([at(9)]);
      for (final text in ['a', 'b', 'c']) {
        manager.sendMessage(fp, text);
      }
      final link = await connect();
      manager.sendMessage(fp, 'd');
      expect(link.sent[0], isA<WelcomeFrame>());
      expect((link.sent[1] as EndpointsFrame).endpoints, [at(9)]);
      expect(link.texts, ['a', 'b', 'c', 'd']);
    });

    test('a provisional friend is promoted before the lookup', () async {
      await begin();
      pairing.onPromote = (der) {
        store.addContact(certDer: der, name: 'new', endpoints: const []);
        return true;
      };
      final link = await connect();
      expect(manager.isOnline(fp), isTrue);
      expect((link.sent.first as WelcomeFrame).ready, isFalse);
    });

    test('an unknown friend or a different certificate is closed', () async {
      addFriend(1);
      await begin();
      final stranger = await connect(friend: 7);
      final forged = FakeLink(certOf(8), peer: fp);
      transport.inbound.add(forged);
      await settle();
      for (final link in [stranger, forged]) {
        expect(link.closed, isTrue);
        expect(link.sent, isEmpty);
      }
    });
  });

  group('verification', () {
    test('SEC-13 a message from someone we have not verified is dropped', () async {
      addFriend(1, verified: false);
      await begin();
      final link = await connect();
      expect((link.sent.first as WelcomeFrame).ready, isFalse);
      link.receive(MessageFrame(id: id(1), text: 'psst'));
      await settle();
      expect(store.messages(fp), isEmpty);
      expect(link.all<AckFrame>(), isEmpty);
      expect(link.closed, isFalse);
      expect(() => manager.sendMessage(fp, 'x'), throwsA(isA<NotVerifiedException>()));
      expect(store.pending(fp), isEmpty);
    });

    test('SEC-13 nothing is sent until the peer has verified us', () async {
      addFriend(1);
      await begin();
      final link = await connect(ready: false);
      manager.sendMessage(fp, 'one');
      manager.sendMessage(fp, 'two');
      await settle();
      expect(link.texts, isEmpty);
      expect((manager.isOnline(fp), manager.peerReady(fp)), (true, false));
      link.receive(const ReadyFrame(ready: true));
      link.receive(const ReadyFrame(ready: true));
      await settle();
      expect(manager.peerReady(fp), isTrue);
      expect(link.texts, ['one', 'two']);
    });

    test('SEC-13 withdrawing our verification stops the queue at once', () async {
      addFriend(1);
      await begin();
      final link = await connect(ready: false);
      manager.sendMessage(fp, 'secret');
      manager.setVerified(fp, false);
      link.receive(const ReadyFrame(ready: true));
      await settle();
      expect(link.texts, isEmpty);
      manager.setVerified(fp, true);
      manager.setVerified(fp, true);
      expect([for (final r in link.all<ReadyFrame>()) r.ready], [false, true]);
      expect(link.texts, ['secret']);
    });

    test('a decision made between the two welcomes reaches the peer', () async {
      addFriend(1, verified: false);
      await begin();
      final link = await connect(ready: null);
      manager.setVerified(fp, true);
      expect(link.sent, hasLength(1));
      link.receive(const WelcomeFrame(ready: true));
      await settle();
      expect(link.all<ReadyFrame>().single.ready, isTrue);
    });

    test('after dropped messages verification starts a new link, in order', () async {
      addFriend(1, verified: false);
      await begin();
      final link = await connect();
      link.receive(MessageFrame(id: id(1), text: 'first'));
      await settle();
      manager.setVerified(fp, true);
      link.receive(MessageFrame(id: id(2), text: 'second'));
      await settle();
      expect(link.all<ReadyFrame>().single.ready, isTrue);
      expect(link.closed, isTrue);
      expect(store.messages(fp), isEmpty);
    });
  });

  group('messages', () {
    test('SEC-17 a replayed id is stored once and acknowledged twice', () async {
      addFriend(1);
      await begin();
      final link = await connect();
      link.receive(MessageFrame(id: id(1), text: 'pay 10'));
      link.receive(MessageFrame(id: id(1), text: 'pay 99'));
      await settle();
      expect(store.messages(fp).single.text, 'pay 10');
      expect([for (final a in link.all<AckFrame>()) a.id], [id(1), id(1)]);
    });

    test('a message that could not be stored is not acknowledged', () async {
      addFriend(1);
      await begin();
      final link = await connect();
      link.receive(MessageFrame(id: id(1), text: 'x' * (Limits.maxTextBytes + 1)));
      link.receive(MessageFrame(id: id(2), text: 'later'));
      await settle();
      expect(link.closed, isTrue);
      expect(link.all<AckFrame>(), isEmpty);
      expect(store.messages(fp), isEmpty);
    });

    test('unacknowledged messages are repeated on a new link only', () async {
      addFriend(1);
      await begin();
      final first = await connect();
      manager.sendMessage(fp, 'a');
      manager.sendMessage(fp, 'b');
      first.receive(AckFrame(first.all<MessageFrame>().first.id));
      first.receive(AckFrame(id(5)));
      await settle();
      expect([for (final m in store.pending(fp)) m.text], ['b']);
      expect(first.texts, ['a', 'b']);
      await first.close();
      final second = await connect();
      expect(second.texts, ['b']);
    });

    test('text that cannot be sent is refused and never queued', () async {
      addFriend(1);
      await begin();
      final link = await connect();
      for (final text in ['', '  ', 'a\u0000b', 'x' * (Limits.maxTextBytes + 1)]) {
        expect(() => manager.sendMessage(fp, text), throwsA(isA<ProtocolException>()));
      }
      expect(store.pending(fp), isEmpty);
      manager.sendMessage(fp, 'fine');
      expect(link.texts, ['fine']);
    });

    test('an endpoints list replaces the old one, an empty list does not', () async {
      addFriend(1, endpoints: [at(1)]);
      await begin();
      final link = await connect();
      expect(store.friend(fp)!.endpoints, [at(1)], reason: 'connect() announced none');
      link.receive(EndpointsFrame([at(2), at(3)]));
      link.receive(const EndpointsFrame([]));
      await settle();
      expect(store.friend(fp)!.endpoints, [at(2), at(3)]);
    });

    test('own endpoints are announced only when they changed', () async {
      addFriend(1);
      await begin();
      final link = await connect();
      manager.setOwnEndpoints([at(8), at(9)]);
      manager.setOwnEndpoints([at(9), at(8)]);
      expect(link.all<EndpointsFrame>().map((f) => f.endpoints.length), [0, 2]);
    });
  });

  group('limits', () {
    test('a flood closes the link and leaves other friends alone', () async {
      addFriend(1);
      addFriend(2);
      // A rate this low makes the result independent of the test's speed.
      await begin(limits: const ConnectionLimits(perSecond: 0.001));
      final other = await connect(friend: 2);
      final link = await connect(); // one token went to its endpoints
      for (var i = 0; i < 59; i++) {
        link.receive(MessageFrame(id: id(i), text: 'spam'));
      }
      await until(() => store.messages(fp).length == 59);
      expect(link.closed, isFalse);
      link.receive(MessageFrame(id: id(99), text: 'one too many'));
      await settle();
      expect(link.closed, isTrue);
      expect(store.messages(fp), hasLength(59));
      expect(other.closed, isFalse);
    });

    test('a flood of unknown acknowledgements counts too', () async {
      addFriend(1);
      await begin();
      final link = await connect();
      for (var i = 0; i < 100; i++) {
        link.receive(AckFrame(id(i)));
      }
      await until(() => link.closed);
    });

    test('our own queue stays within what a peer accepts', () async {
      addFriend(1);
      await begin(limits: const ConnectionLimits(perSecond: 0.001));
      for (var i = 0; i < 80; i++) {
        manager.sendMessage(fp, '$i');
      }
      final link = await connect();
      expect(link.texts.length, inInclusiveRange(15, 25));
      final before = link.sent.length;
      for (final m in link.all<MessageFrame>()) {
        link.receive(AckFrame(m.id));
      }
      await settle();
      // Acknowledged, but the rate still holds the rest back.
      expect(link.sent.length, before);
      expect(link.closed, isFalse);
    });

    test('a quiet link is pinged, then closed; traffic keeps it open', () async {
      addFriend(1);
      await begin(
        limits: const ConnectionLimits(
          pingInterval: Duration(milliseconds: 30),
          idleTimeout: Duration(milliseconds: 100),
        ),
      );
      final link = await connect();
      final clock = Stopwatch()..start();
      while (clock.elapsedMilliseconds < 250) {
        link.receive(const PongFrame());
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(link.closed, isFalse);
      expect(link.all<PingFrame>(), isEmpty);
      await until(() => link.closed);
      expect(link.all<PingFrame>(), isNotEmpty);
      expect(manager.isOnline(fp), isFalse);
    });

    test('a third link from the same friend is refused', () async {
      addFriend(1);
      await begin();
      final first = await connect(ready: null);
      final second = await connect(ready: null);
      final third = await connect(ready: null);
      expect([first.closed, second.closed, third.closed], [false, false, true]);
    });
  });

  group('dialling', () {
    test('all endpoints but our own are tried, the first link wins', () async {
      final dials = <Endpoint, Completer<FriendLink>>{};
      transport.onDial = (e, _) => (dials[e] = Completer()).future;
      addFriend(1, endpoints: [at(1), at(2), at(3), at(4)]);
      store.addContact(certDer: certOf(2), name: 'x', endpoints: const []);
      manager = DefaultConnectionManager(
          transport: transport, store: store, pairing: pairing, self: '');
      addTearDown(manager.stop);
      manager.setOwnEndpoints([at(3)]);
      await manager.start();
      expect(dials.keys, [at(1), at(2), at(4)]);
      final links = [for (var i = 0; i < 3; i++) FakeLink(cert, outbound: true)];
      dials[at(1)]!.completeError(const SocketException('refused'));
      dials[at(4)]!.complete(links[0]);
      await settle();
      dials[at(2)]!.complete(links[1]);
      await settle();
      expect(links[0].closed, isFalse);
      expect(links[1].closed, isTrue);
      expect(links[1].sent, isEmpty);
    });

    test('at most six friends are dialled at once', () async {
      final waiting = <Completer<FriendLink>>[];
      transport.onDial = (_, _) {
        waiting.add(Completer());
        return waiting.last.future;
      };
      for (var n = 1; n <= 8; n++) {
        addFriend(n, endpoints: [at(n)]);
      }
      await begin();
      expect(transport.dialled, hasLength(6));
      waiting.first.completeError(const SocketException('refused'));
      await settle();
      expect(transport.dialled.last, at(7));
      expect(transport.dialled, hasLength(7));
    });

    test('failures back off; a send dials at once', () async {
      addFriend(1, endpoints: [at(1)]);
      await begin(limits: const ConnectionLimits(minBackoff: Duration(milliseconds: 100)));
      final clock = Stopwatch()..start();
      await until(() => transport.dialled.length == 4);
      // At least half of 200 + 400 + 800 ms.
      expect(clock.elapsedMilliseconds, greaterThan(650));
      manager.sendMessage(fp, 'now');
      expect(transport.dialled, hasLength(5));
      await settle();
      manager.setOwnEndpoints([at(9)]);
      expect(transport.dialled, hasLength(6));
    });

    test('a friend who answers but is cut off is tried again sooner', () async {
      Future<int> tries(Object error) async {
        store = newStore();
        transport = FakeTransport();
        addFriend(1, endpoints: [at(1)]);
        transport.onDial = (_, _) async => throw error;
        await begin(
          limits: const ConnectionLimits(
            minBackoff: Duration(milliseconds: 10),
            answeredBackoff: Duration(milliseconds: 20),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 900));
        await manager.stop();
        return transport.dialled.length;
      }

      final unreachable = await tries(const SocketException('no answer'));
      final cutOff = await tries(const HandshakeException('cut off'));
      expect(unreachable, lessThan(9));
      // The first dial and 20 quick ones, then no more: the friend may be gone.
      expect(cutOff, inInclusiveRange(18, 21));
    });

    test('nothing is dialled over the wrong network', () async {
      addFriend(1, endpoints: [at(1)]);
      var wifi = false;
      await begin(mayDial: () => wifi);
      manager.sendMessage(fp, 'waits');
      manager.setOwnEndpoints([]);
      await settle();
      expect(transport.dialled, isEmpty);
      wifi = true;
      manager.setOwnEndpoints([at(9)]);
      await settle();
      expect(transport.dialled, [at(1)]);
    });

    test('after a sleep a dead link is found quickly, a live one stays', () async {
      addFriend(1);
      addFriend(2);
      await begin(limits: const ConnectionLimits(probeTimeout: Duration(milliseconds: 100)));
      final dead = await connect(), alive = await connect(friend: 2);
      manager.probeLinks();
      await settle();
      expect(alive.all<PingFrame>(), hasLength(1));
      alive.receive(const PongFrame());
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(dead.closed, isTrue);
      expect(alive.closed, isFalse);
    });

    test('a stream of endpoint changes is stored rarely, and the last one wins', () async {
      addFriend(1, verified: false);
      await begin(limits: const ConnectionLimits(endpointInterval: Duration(milliseconds: 100)));
      final link = await connect();
      var writes = 0;
      store.changes.listen((_) => writes++);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      for (var i = 1; i <= 40; i++) {
        link.receive(EndpointsFrame([at(i)]));
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(store.friend(fp)!.endpoints, [at(40)]);
      expect(writes, 2);
      link.receive(EndpointsFrame([at(41)]));
      link.receive(EndpointsFrame([at(42)]));
      await settle();
      await link.close();
      await settle();
      expect(store.friend(fp)!.endpoints, [at(42)], reason: 'kept when the link ends');
    });

    test('a queue longer than the window is sent completely and in order', () async {
      addFriend(1);
      await begin(limits: const ConnectionLimits(burst: 12)); // our window: 5
      final all = [for (var i = 0; i < 40; i++) store.queueOutgoing(fp, 'm$i')];
      expect(store.pending(fp, limit: 5).map((m) => m.text), [for (var i = 0; i < 5; i++) 'm$i']);
      final link = await connect();
      expect(link.texts.length, lessThanOrEqualTo(5));
      expect(link.texts, ['m0', 'm1', 'm2']); // two of five went to our own frames
      for (var acked = 0; acked < all.length; acked++) {
        await until(() => link.texts.length > acked);
        link.receive(AckFrame(all[acked].id));
      }
      await until(() => store.pending(fp).isEmpty);
      expect(link.texts, [for (var i = 0; i < 40; i++) 'm$i']);
    });

    test('a friend that hangs up at once does not cause a tight loop', () async {
      transport.onDial = (_, _) async {
        final link = FakeLink(cert, outbound: true)..receive(const WelcomeFrame(ready: true));
        Timer.run(link.close);
        return link;
      };
      addFriend(1, endpoints: [at(1)]);
      await begin(limits: const ConnectionLimits(minBackoff: Duration(milliseconds: 100)));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(transport.dialled.length, lessThanOrEqualTo(3));
    });

    test('a new contact and changed endpoints are dialled', () async {
      await begin();
      store.addContact(certDer: cert, name: 'n', endpoints: [at(1)]);
      await settle();
      expect(transport.dialled, [at(1)]);
      store.addContact(certDer: cert, name: 'n', endpoints: [at(2)]);
      await settle();
      expect(transport.dialled, [at(1), at(2)]);
    });

    test('an old link is replaced after its maximum age', () async {
      final links = <FakeLink>[];
      transport.onDial = (_, _) async {
        links.add(FakeLink(cert, outbound: true)..receive(const WelcomeFrame(ready: true)));
        return links.last;
      };
      addFriend(1, endpoints: [at(1)]);
      await begin(
        limits: const ConnectionLimits(
          maxLinkAge: Duration(milliseconds: 100),
          minBackoff: Duration(milliseconds: 50),
        ),
      );
      manager.sendMessage(fp, 'unanswered');
      await until(() => links.length == 2 && links[1].texts.isNotEmpty);
      expect(links[0].closed, isTrue);
      expect(links[1].texts, ['unanswered']);
    });
  });

  group('two links', () {
    /// An outbound and an inbound link, both welcomed by the peer.
    Future<(FakeLink, FakeLink)> both(String self) async {
      final out = FakeLink(cert, outbound: true);
      transport.onDial = (_, _) async => out;
      addFriend(1, endpoints: [at(1)]);
      await begin(
        self: self,
        limits: const ConnectionLimits(probeTimeout: Duration(milliseconds: 100)),
      );
      out.receive(const WelcomeFrame(ready: true));
      await settle();
      final inn = FakeLink(cert);
      transport.inbound.add(inn);
      inn.receive(const WelcomeFrame(ready: true));
      await settle();
      return (out, inn);
    }

    for (final (self, keepsOut) in [('', true), ('g', false)]) {
      test('the smaller fingerprint decides (${keepsOut ? 'ours' : 'theirs'})', () async {
        final (out, inn) = await both(self);
        final (keep, drop) = keepsOut ? (out, inn) : (inn, out);
        expect((keep.closed, drop.closed), (false, false));
        manager.sendMessage(fp, 'x');
        keep.receive(const PongFrame());
        await settle();
        expect((keep.closed, drop.closed), (false, true));
        expect(keep.texts, ['x']);
        expect(manager.isOnline(fp), isTrue);
        expect(presence, [fp]); // online once, never offline
      });
    }

    test('a preferred link that no longer answers gives way', () async {
      final (out, inn) = await both('');
      manager.sendMessage(fp, 'x');
      inn.receive(const PongFrame());
      await until(() => out.closed);
      expect(inn.closed, isFalse);
      expect(inn.texts, ['x']);
      expect(presence, [fp]);
    });

    test('a newer link in the same direction replaces the older', () async {
      addFriend(1);
      await begin();
      final older = await connect();
      final newer = await connect();
      expect((older.closed, newer.closed), (true, false));
      expect(presence, [fp]);
    });
  });

  group('ending', () {
    test('SEC-15 removal closes the live link and refuses new ones', () async {
      addFriend(1);
      await begin();
      final link = await connect();
      final removed = manager.removeFriend(fp);
      expect(link.closed, isTrue);
      expect(store.friend(fp), isNull);
      await removed;
      link.receive(MessageFrame(id: id(1), text: 'late'));
      final again = await connect();
      expect(again.closed, isTrue);
      expect(again.sent, isEmpty);
      expect(manager.isOnline(fp), isFalse);
      expect(presence, [fp, fp]);
    });

    test('SEC-15 a dial that completes after removal is closed', () async {
      final dial = Completer<FriendLink>();
      transport.onDial = (_, _) => dial.future;
      addFriend(1, endpoints: [at(1)]);
      await begin();
      await manager.removeFriend(fp);
      // Even if the same person has been added again in the meantime.
      store.addContact(certDer: cert, name: 'again', endpoints: const []);
      await settle();
      final link = FakeLink(cert, outbound: true);
      dial.complete(link);
      await settle();
      expect(link.closed, isTrue);
      expect(link.sent, isEmpty);
    });

    test('stop closes everything and nothing happens afterwards', () async {
      final dial = Completer<FriendLink>();
      transport.onDial = (_, _) => dial.future;
      addFriend(1);
      addFriend(2, endpoints: [at(2)]);
      await begin(
        limits: const ConnectionLimits(
          minBackoff: Duration(milliseconds: 10),
          pingInterval: Duration(milliseconds: 10),
        ),
      );
      final link = await connect();
      final silent = await connect(ready: null);
      presence.clear();
      await manager.stop();
      expect((link.closed, silent.closed), (true, true));
      expect(manager.isOnline(fp), isFalse);
      final sent = link.sent.length;
      final late = FakeLink(certOf(2), outbound: true);
      dial.complete(late);
      final inbound = await connect(friend: 2);
      manager.setOwnEndpoints([at(9)]);
      manager.sendMessage(fp, 'for next time');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect((late.closed, inbound.closed), (true, true));
      expect(late.sent, isEmpty);
      expect(link.sent, hasLength(sent));
      expect(transport.dialled, hasLength(1));
      expect(presence, isEmpty);
    });
  });
}
