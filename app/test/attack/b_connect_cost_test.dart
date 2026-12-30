import 'dart:io';

import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/connection_manager_rules_test.dart' show newStore, until;
import '../core/net/tls_transport_test.dart' show loopback;

/// A bare TCP connection costs the stranger nothing. The listener runs in the
/// isolate that draws the screen, so its work per connection must stay small.
void main() {
  Future<double> millisPerConnection(int friends) async {
    final store = newStore();
    for (var i = 0; i < friends; i++) {
      store.addContact(
          certDer: DeviceCert.generate().certDer, name: 'f$i', endpoints: const []);
    }
    var served = 0;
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
      s.listen((_) {}, onError: (Object _) {});
    }
    await until(() => served >= connections);
    return clock.elapsedMicroseconds / 1000 / connections;
  }

  test('a silent connection does not cost work for every friend', () async {
    await millisPerConnection(0); // warm-up
    final none = await millisPerConnection(0);
    final many = await millisPerConnection(100);
    expect(many, lessThan(none * 3 + 0.5), reason: '$none ms -> $many ms per connection');
  });
}
