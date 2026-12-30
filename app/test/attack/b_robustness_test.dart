import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/protocol/frame_codec.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/connection_manager_rules_test.dart' show until;
import '../core/net/connection_manager_tls_test.dart' show BreakingLink, pair, rawFriend;
import '../core/net/tls_transport_test.dart' show Peer, loopback;

/// Unhandled asynchronous errors also fail these tests.
void main() {
  test('messages stay complete and in order while verification flips and links break', () async {
    final random = Random(11);
    final (a, b) = await pair(wrap: (l) => BreakingLink(l, 10 + random.nextInt(60)));
    await Future.wait([a.manager.start(), b.manager.start()]);
    for (var i = 0; i < 150; i++) {
      a.manager.sendMessage(b.fp, '$i');
      if (i % 7 == 0) b.manager.setVerified(a.fp, random.nextBool());
      if (i % 3 == 0) await Future<void>.delayed(Duration(milliseconds: random.nextInt(8)));
    }
    b.manager.setVerified(a.fp, true);
    await until(() => a.store.pending(b.fp).isEmpty, 25);
    expect(b.received(a), [for (var i = 0; i < 150; i++) '$i']);
  });

  test('a handshake cut or corrupted at any point leaves the listener working', () async {
    final server = Peer(const Duration(milliseconds: 500));
    final friend = Peer(const Duration(milliseconds: 500));
    server.trusted.add(friend.id.certDer);
    await server.listen();

    /// Passes [good] bytes in one direction, then flips a byte or hangs up.
    Future<void> attempt(int good, {required bool fromClient, required bool cut}) async {
      final proxy = await ServerSocket.bind(loopback, 0);
      proxy.listen((near) async {
        near.done.ignore();
        final far = await Socket.connect(loopback, server.endpoint.port);
        far.done.ignore();
        void end() {
          near.destroy();
          far.destroy();
        }

        void pipe(Socket from, Socket to, bool harmed) {
          var seen = 0;
          from.listen((d) {
            final at = good - seen;
            seen += d.length;
            if (!harmed || at < 0 || at >= d.length) return to.add(d);
            if (!cut) return to.add(Uint8List.fromList(d)..[at] ^= 0xff);
            to.add(d.sublist(0, at));
            to.flush().whenComplete(end).ignore();
          }, onError: (Object _) => end(), onDone: end);
        }

        pipe(near, far, fromClient);
        pipe(far, near, !fromClient);
      });
      try {
        final link = await friend.transport
            .dial(Endpoint('127.0.0.1', proxy.port), certDer: server.id.certDer);
        link.frames.listen((_) {}, onError: (Object _) {});
        link.send(const WelcomeFrame(ready: true));
        await link.close();
      } catch (_) {}
      await proxy.close();
    }

    for (var good = 0; good < 1200; good += 60) {
      await Future.wait([
        for (final fromClient in [true, false])
          for (final cut in [true, false]) attempt(good, fromClient: fromClient, cut: cut),
      ]);
    }
    final before = server.friendLinks.length;
    final link = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    await until(() => server.friendLinks.length > before);
    await link.close();
  });

  test('garbage that keeps coming after a protocol error causes no late error', () async {
    final (node, friend) = await pair();
    await node.manager.start();
    final random = Random(5);
    for (var round = 0; round < 5; round++) {
      final socket = await rawFriend(friend.identity, node);
      socket.done.ignore();
      var ended = false;
      socket.listen((_) {}, onError: (Object _) {}, onDone: () => ended = true);
      socket.add(encodeFrame(const WelcomeFrame(ready: true)));
      for (var i = 0; i < 40; i++) {
        socket.add(Uint8List.fromList(List.generate(16384, (_) => random.nextInt(256))));
      }
      await until(() => ended);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(node.manager.isOnline(friend.fp), isFalse);
  });
}
