import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/tls_transport_test.dart' show loopback;

/// SEC-18 when the network has a round-trip time. All other halls share one
/// visible source address, as every client on 127.0.0.1 does here.

const oneWay = Duration(milliseconds: 30);

/// Forwards TCP with a delay. It connects only when the first bytes are due, so
/// the server sees the same timing as with a real, distant client.
Future<Endpoint> distant(int port) async {
  final server = await ServerSocket.bind(loopback, 0);
  addTearDown(server.close);
  server.listen((near) {
    near.done.ignore();
    Future<Socket>? far;
    Future<Socket> connect() async {
      final socket = await Socket.connect(loopback, port);
      socket.done.ignore();
      socket.listen(
        (d) => Timer(oneWay, () => near.add(d)),
        onError: (Object _) => near.destroy(),
        onDone: () => Timer(oneWay, near.destroy),
      );
      return socket;
    }

    near.listen(
      (d) => Timer(oneWay, () async => (await (far ??= connect())).add(d)),
      onError: (Object _) {},
      onDone: () => Timer(oneWay, () async => (await far)?.destroy()),
    );
  });
  return Endpoint('127.0.0.1', server.port);
}

void main() {
  late DeviceCert serverId;
  late TlsTransport server;
  late Endpoint endpoint;
  late int port;
  final trusted = <Uint8List>[];
  final arrived = <Fingerprint>{};

  setUp(() async {
    trusted.clear();
    arrived.clear();
    serverId = DeviceCert.generate();
    server = TlsTransport(identity: serverId, trustedCerts: () => trusted);
    addTearDown(server.close);
    server.friendLinks.listen((l) => arrived.add(l.peer));
    port = await server.listen(address: loopback);
    endpoint = await distant(port);
  });

  TlsTransport friend() {
    final id = DeviceCert.generate();
    trusted.add(id.certDer);
    final t = TlsTransport(identity: id, trustedCerts: () => const []);
    addTearDown(t.close);
    return t;
  }

  Future<void> dial(TlsTransport t) async {
    try {
      final link = await t.dial(endpoint, certDer: serverId.certDer);
      link.frames.listen((_) {}, onError: (Object _) {});
    } catch (_) {}
    await Future<void>.delayed(oneWay * 4);
  }

  test('control: a distant friend connects at the first attempt', () async {
    await dial(friend());
    expect(arrived, hasLength(1));
  });

  test('SEC-18 a stranger opening 100 sockets per second cannot keep a friend out', () async {
    final t = friend();
    final sockets = <Socket>[];
    final flood = Timer.periodic(const Duration(milliseconds: 30), (_) {
      for (var i = 0; i < 3; i++) {
        Socket.connect(loopback, port).then((s) {
          sockets.add(s);
          s.done.ignore();
          s.listen((_) {}, onError: (Object _) {});
        }).ignore();
      }
    });
    addTearDown(() {
      flood.cancel();
      for (final s in sockets) {
        s.destroy();
      }
    });
    await Future<void>.delayed(const Duration(milliseconds: 100));
    var attempts = 0;
    while (arrived.isEmpty && attempts < 10) {
      attempts++;
      await dial(t);
    }
    expect(arrived, hasLength(1), reason: 'friend refused in $attempts attempts in a row');
  });

  test('SEC-18 eight friends behind the campus NAT can connect at the same time', () async {
    final friends = [for (var i = 0; i < 8; i++) friend()];
    await Future.wait(friends.map(dial));
    expect(arrived, hasLength(8), reason: 'honest friends pushed each other out');
  });
}
