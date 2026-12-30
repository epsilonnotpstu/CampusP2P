import 'dart:async';
import 'dart:io';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/tls_transport_test.dart' show Peer, loopback, until;

void main() {
  test('a pairing link cut off at the deadline ends on our side too', () async {
    final server = Peer(const Duration(milliseconds: 300));
    await server.listen();
    final (link, _) = await Peer()
        .transport
        .dialPairing(server.endpoint, fingerprint: fingerprintOf(server.id.certDer));
    link.frames.listen((_) {}, onError: (Object _) {});
    await until(() => server.pairingLinks.isNotEmpty);
    final ours = server.pairingLinks.single;
    ours.frames.listen((_) {}, onError: (Object _) {});
    await link.done.timeout(const Duration(seconds: 2));
    // Otherwise every silent stranger leaves one link behind for good.
    await ours.done.timeout(const Duration(seconds: 3));
  });

  test('close() also ends a dial that is still in its handshake', () async {
    final silent = await ServerSocket.bind(loopback, 0);
    addTearDown(silent.close);
    final accepted = Completer<void>(), ended = Completer<void>();
    silent.listen((s) {
      s.done.ignore();
      accepted.complete();
      s.listen((_) {}, onError: (Object _) {}, onDone: () {
        ended.complete();
        s.destroy();
      });
    });
    final client = Peer(const Duration(seconds: 3));
    client.transport
        .dial(Endpoint('127.0.0.1', silent.port), certDer: DeviceCert.generate().certDer)
        .ignore();
    await accepted.future;
    await client.transport.close();
    await ended.future.timeout(const Duration(seconds: 1));
  });
}
