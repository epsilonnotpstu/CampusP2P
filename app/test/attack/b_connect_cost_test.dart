import 'dart:io';

import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/connection_manager_rules_test.dart' show newStore, until;
import '../core/net/tls_transport_test.dart' show loopback;

/// A TCP connection costs the stranger nothing. The listener runs in the isolate
/// that draws the screen, so its work per connection must stay small.
void main() {
  var served = 0;
  setUp(() => served = 0);

  /// The time for connections that send [first] and then nothing more.
  Future<double> millisPerConnection(int friends, List<int> first) async {
    final store = newStore();
    for (var i = 0; i < friends; i++) {
      store.addContact(
          certDer: DeviceCert.generate().certDer, name: 'f$i', endpoints: const []);
    }
    served = 0;
    final transport = TlsTransport(
      identity: DeviceCert.generate(),
      trustedCerts: () {
        served++;
        return [for (final f in store.friends()) f.certDer];
      },
    );
    addTearDown(transport.close);
    final port = await transport.listen(address: loopback);
    const connections = 200;
    final clock = Stopwatch()..start();
    for (var i = 0; i < connections; i++) {
      final s = await Socket.connect(loopback, port);
      addTearDown(s.destroy);
      s.done.ignore();
      var ended = false;
      s.listen((_) {}, onError: (Object _) => ended = true, onDone: () => ended = true);
      s.add(first);
      await s.flush();
      if (first.isEmpty) continue;
      // Not a hello, so the listener hangs up as soon as it has looked at it.
      await until(() => ended);
    }
    return clock.elapsedMicroseconds / 1000 / connections;
  }

  test('a silent connection does not cost work for every friend', () async {
    await millisPerConnection(100, const []);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(served, 0, reason: 'nothing may be prepared for a peer that says nothing');
  });

  test('a connection that sends rubbish does not cost work for every friend', () async {
    // Looks like a handshake record at first, so that TLS has to look at it.
    final rubbish = [0x16, 3, 1, 0, 59, ...List.filled(59, 0x41)];
    await millisPerConnection(0, rubbish); // warm-up
    final none = await millisPerConnection(0, rubbish);
    final many = await millisPerConnection(100, rubbish);
    expect(served, greaterThan(0));
    expect(many, lessThan(none * 3 + 0.5), reason: '$none ms -> $many ms per connection');
  });
}
