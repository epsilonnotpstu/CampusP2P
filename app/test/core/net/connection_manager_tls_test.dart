import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/connection_manager.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:campus_p2p/core/protocol/frame_codec.dart';
import 'package:flutter_test/flutter_test.dart';

import 'connection_manager_rules_test.dart' show FakePairing, newStore, until;

/// Two or more complete nodes on loopback.

const quick = ConnectionLimits(
  welcomeTimeout: Duration(milliseconds: 500),
  minBackoff: Duration(milliseconds: 20),
  maxBackoff: Duration(milliseconds: 100),
  perSecond: 2000,
);

/// A link that breaks after a number of received frames; the rest is lost.
class BreakingLink implements FriendLink {
  BreakingLink(this._inner, this._framesLeft);
  final FriendLink _inner;
  int _framesLeft;

  @override
  Stream<Frame> get frames => _inner.frames.where((_) {
        if (_framesLeft-- > 0) return true;
        unawaited(_inner.close());
        return false;
      });
  @override
  Uint8List get peerCertDer => _inner.peerCertDer;
  @override
  Fingerprint get peer => _inner.peer;
  @override
  bool get outbound => _inner.outbound;
  @override
  void send(Frame frame) => _inner.send(frame);
  @override
  Future<void> close() => _inner.close();
  @override
  Future<void> get done => _inner.done;
}

/// Real TLS, with a hook on every friend link.
class HookedTransport implements SecureTransport {
  HookedTransport(this._inner, this._wrap);
  final TlsTransport _inner;
  final FriendLink Function(FriendLink) _wrap;

  @override
  Stream<FriendLink> get friendLinks => _inner.friendLinks.map(_wrap);
  @override
  Future<FriendLink> dial(Endpoint endpoint, {required Uint8List certDer}) async =>
      _wrap(await _inner.dial(endpoint, certDer: certDer));
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class Node {
  Node({ConnectionLimits limits = quick, FriendLink Function(FriendLink)? wrap}) {
    tls = TlsTransport(
      identity: identity,
      trustedCerts: () => [for (final f in store.friends()) f.certDer],
      preAuthTimeout: const Duration(seconds: 2),
    );
    manager = DefaultConnectionManager(
      transport: HookedTransport(tls, (link) {
        links.add(link);
        return wrap?.call(link) ?? link;
      }),
      store: store,
      pairing: FakePairing(),
      self: fp,
      limits: limits,
    );
    manager.presence.listen((f) => presence.add((f, manager.isOnline(f))));
    addTearDown(() async {
      await manager.stop();
      await tls.close();
    });
  }

  final identity = DeviceCert.generate();
  final store = newStore();
  final links = <FriendLink>[];
  final presence = <(Fingerprint, bool)>[];
  late final Fingerprint fp = fingerprintOf(identity.certDer);
  late final TlsTransport tls;
  late final DefaultConnectionManager manager;
  late final Endpoint endpoint;

  Future<void> listen() async => endpoint = Endpoint(
      '127.0.0.1', await tls.listen(address: InternetAddress.loopbackIPv4));

  void befriend(Node other, {bool verified = true}) {
    store.addContact(
        certDer: other.identity.certDer, name: 'n', endpoints: [other.endpoint]);
    store.setVerified(other.fp, verified);
  }

  List<String> received(Node from) => [
        for (final m in store.messages(from.fp, limit: 1000))
          if (!m.outgoing) m.text,
      ];
}

Future<(Node, Node)> pair({
  bool aVerified = true,
  bool bVerified = true,
  FriendLink Function(FriendLink)? wrap,
}) async {
  final a = Node(wrap: wrap), b = Node(wrap: wrap);
  await Future.wait([a.listen(), b.listen()]);
  a.befriend(b, verified: aVerified);
  b.befriend(a, verified: bVerified);
  return (a, b);
}

/// A friend's device running software of our choice.
Future<SecureSocket> rawFriend(DeviceCert identity, Node server) async {
  final context = SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(identity.certPem.codeUnits)
    ..usePrivateKeyBytes(identity.keyPem.codeUnits);
  final socket = await SecureSocket.connect(
    InternetAddress.loopbackIPv4,
    server.endpoint.port,
    context: context,
    onBadCertificate: (c) => sameBytes(c.der, server.identity.certDer),
  );
  addTearDown(socket.destroy);
  return socket;
}

Uint8List rawFrame(Map<String, Object> json) {
  final body = utf8.encode(jsonEncode(json));
  final out = BytesBuilder()
    ..add((ByteData(4)..setUint32(0, body.length)).buffer.asUint8List())
    ..add(body);
  return out.takeBytes();
}

void main() {
  test('SEC-13 messages flow only after both sides verified, exactly once', () async {
    final (a, b) = await pair(bVerified: false);
    await a.manager.start();
    await b.manager.start();
    a.manager.sendMessage(b.fp, 'hello');
    await until(() => a.manager.isOnline(b.fp) && b.manager.isOnline(a.fp));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(b.received(a), isEmpty);
    expect(a.store.pending(b.fp), hasLength(1));
    b.manager.setVerified(a.fp, true);
    await until(() => a.store.pending(b.fp).isEmpty);
    b.manager.sendMessage(a.fp, 'hi');
    await until(() => a.received(b).isNotEmpty);
    expect(b.received(a), ['hello']);
    expect(a.received(b), ['hi']);
  });

  test('simultaneous dials settle on one link, 20 times', () async {
    Future<void> once(int round) async {
      final (a, b) = await pair();
      a.manager.sendMessage(b.fp, 'from a');
      b.manager.sendMessage(a.fp, 'from b');
      await Future.wait([a.manager.start(), b.manager.start()]);
      int open(Node n) => n.links.length - n.closedLinks;
      a.countClosed();
      b.countClosed();
      await until(() =>
          a.received(b).isNotEmpty &&
          b.received(a).isNotEmpty &&
          a.manager.isOnline(b.fp) &&
          b.manager.isOnline(a.fp));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      a.countClosed();
      b.countClosed();
      await until(() => open(a) == 1 && open(b) == 1);
      expect(a.received(b), ['from b'], reason: 'round $round');
      expect(b.received(a), ['from a'], reason: 'round $round');
      expect(a.presence.where((p) => !p.$2), isEmpty, reason: 'round $round');
      expect(b.presence.where((p) => !p.$2), isEmpty, reason: 'round $round');
      await Future.wait([a.manager.stop(), b.manager.stop()]);
    }

    for (var i = 0; i < 20; i += 4) {
      await Future.wait([for (var j = i; j < i + 4; j++) once(j)]);
    }
  });

  test('200 messages each way survive links that keep breaking', () async {
    final random = Random(42);
    final (a, b) = await pair(wrap: (l) => BreakingLink(l, 3 + random.nextInt(60)));
    await Future.wait([a.manager.start(), b.manager.start()]);
    for (var i = 0; i < 200; i++) {
      a.manager.sendMessage(b.fp, 'a$i');
      b.manager.sendMessage(a.fp, 'b$i');
      if (i % 20 == 0) await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await until(
        () => a.store.pending(b.fp).isEmpty && b.store.pending(a.fp).isEmpty, 25);
    expect(b.received(a), [for (var i = 0; i < 200; i++) 'a$i']);
    expect(a.received(b), [for (var i = 0; i < 200; i++) 'b$i']);
    expect(a.links.length, greaterThan(5));
  });

  test('SEC-15 a removed friend is cut off and cannot return', () async {
    final (a, b) = await pair();
    await Future.wait([a.manager.start(), b.manager.start()]);
    await until(() => a.manager.isOnline(b.fp) && b.manager.isOnline(a.fp));
    await a.manager.removeFriend(b.fp);
    await until(() => !b.manager.isOnline(a.fp));
    final before = a.links.length;
    b.manager.sendMessage(a.fp, 'still there?');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(b.manager.isOnline(a.fp), isFalse);
    expect(b.store.pending(a.fp), hasLength(1));
    expect(a.links, hasLength(before));
  });

  group('a hostile friend', () {
    late Node node, good;
    late DeviceCert evil;
    late Fingerprint evilFp;

    setUp(() async {
      (node, good) = await pair();
      evil = DeviceCert.generate();
      evilFp = fingerprintOf(evil.certDer);
      node.store.addContact(certDer: evil.certDer, name: 'e', endpoints: const []);
      node.store.setVerified(evilFp, true);
      await Future.wait([node.manager.start(), good.manager.start()]);
      await until(() => node.manager.isOnline(good.fp));
    });

    /// The node still works for everybody else.
    Future<void> expectUnaffected() async {
      good.manager.sendMessage(node.fp, 'ok');
      await until(() => node.received(good).contains('ok'));
    }

    test('SEC-16 cannot name another sender', () async {
      final socket = await rawFriend(evil, node);
      var ended = false;
      socket.listen((_) {}, onError: (Object _) {}, onDone: () => ended = true);
      socket.add(encodeFrame(const WelcomeFrame(ready: true)));
      socket.add(encodeFrame(MessageFrame(id: '1' * 32, text: 'as myself')));
      await until(() => node.store.messages(evilFp).isNotEmpty);
      socket.add(rawFrame({
        't': 'message', 'id': '2' * 32, 'text': 'as good', 'from': good.fp, //
      }));
      await until(() => ended);
      expect(node.store.messages(evilFp).single.text, 'as myself');
      expect(node.received(good), isEmpty);
      await expectUnaffected();
    });

    test('is closed when silent after TLS', () async {
      final socket = await rawFriend(evil, node);
      var ended = false;
      socket.listen((_) {}, onError: (Object _) {}, onDone: () => ended = true);
      await until(() => ended, 3);
      expect(node.manager.isOnline(evilFp), isFalse);
      await expectUnaffected();
    });

    test('is closed when flooding', () async {
      final socket = await rawFriend(evil, node);
      var ended = false;
      socket.listen((_) {}, onError: (Object _) {}, onDone: () => ended = true);
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      socket.add(encodeFrame(const WelcomeFrame(ready: true)));
      final flood = BytesBuilder();
      for (var i = 0; i < 5000; i++) {
        flood.add(encodeFrame(const PingFrame()));
      }
      socket.add(flood.takeBytes());
      await until(() => ended, 3);
      await expectUnaffected();
    });
  });

  test('stop in the middle of everything', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final random = Random(7);
      for (var round = 0; round < 6; round++) {
        final (a, b) = await pair(wrap: (l) => BreakingLink(l, 5 + random.nextInt(20)));
        await Future.wait([a.manager.start(), b.manager.start()]);
        for (var i = 0; i < 30; i++) {
          a.manager.sendMessage(b.fp, '$i');
          b.manager.sendMessage(a.fp, '$i');
        }
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(80)));
        await a.manager.stop();
        final (events, links) = (a.presence.length, a.links.length);
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(a.presence, hasLength(events));
        for (final link in a.links) {
          await link.done.timeout(const Duration(seconds: 3));
        }
        expect(a.manager.isOnline(b.fp), isFalse);
        expect(a.links.length, lessThanOrEqualTo(links + 2)); // late ones are closed
        await b.manager.stop();
      }
    }, (e, _) => errors.add(e));
    expect(errors, isEmpty);
  });

  test('SEC-30 nothing secret is printed or thrown', () async {
    const planted = 'PLANTED-SECRET';
    final output = <String>[];
    await runZonedGuarded(
      () async {
        final (a, b) = await pair();
        await Future.wait([a.manager.start(), b.manager.start()]);
        a.manager.sendMessage(b.fp, planted);
        await until(() => b.received(a).isNotEmpty);
        for (final bad in ['$planted\u0000', planted * 2000]) {
          try {
            a.manager.sendMessage(b.fp, bad);
            fail('accepted');
          } on ProtocolException catch (e) {
            output.add('$e');
          }
        }
        b.links.last.send(MessageFrame(id: '1' * 32, text: planted));
        await a.manager.removeFriend(b.fp);
        try {
          a.manager.sendMessage(b.fp, planted);
        } on NotVerifiedException catch (e) {
          output.add('$e');
        }
        final secrets = [planted, a.endpoint.host, a.fp, b.fp, '${b.endpoint.port}'];
        for (final line in output) {
          for (final secret in secrets) {
            expect(line, isNot(contains(secret)));
          }
        }
        expect(output, hasLength(3)); // only the exceptions above
      },
      (e, _) => output.add('$e'),
      zoneSpecification:
          ZoneSpecification(print: (_, _, _, line) => output.add(line)),
    );
    expect(output, hasLength(3));
  });
}

extension on Node {
  int get closedLinks => _closed[this]?.length ?? 0;

  /// Starts watching links that are not watched yet.
  void countClosed() {
    final closed = _closed[this] ??= {};
    for (final link in links) {
      unawaited(link.done.then((_) => closed.add(link)));
    }
  }
}

final _closed = Expando<Set<FriendLink>>();
