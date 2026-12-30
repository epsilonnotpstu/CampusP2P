import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/tls_transport_test.dart' show loopback, until;

/// The subject of a certificate is not secret: the listener shows its
/// certificate to every stranger who connects. A contact can therefore present
/// a certificate of its own key that carries the subject of another friend.
void main() {
  for (final copyFirst in [true, false]) {
    test('a contact that copies a friend\'s subject cannot lock that friend out '
        '(copy ${copyFirst ? 'before' : 'after'} the friend)', () async {
      final victim = DeviceCert.generate(subject: 'c0ffee');
      final copy = DeviceCert.generate(subject: 'c0ffee');
      final trusted = <Uint8List>[victim.certDer];
      final serverId = DeviceCert.generate();
      final server = TlsTransport(identity: serverId, trustedCerts: () => trusted);
      final client = TlsTransport(identity: victim, trustedCerts: () => const []);
      addTearDown(server.close);
      addTearDown(client.close);
      final arrived = <FriendLink>[];
      server.friendLinks.listen(arrived.add);
      final endpoint = Endpoint('127.0.0.1', await server.listen(address: loopback));

      Future<void> dial() async {
        final link = await client.dial(endpoint, certDer: serverId.certDer);
        link.frames.listen((_) {}, onError: (Object _) {});
      }

      await dial();
      await until(() => arrived.length == 1);

      trusted.insert(copyFirst ? 0 : 1, copy.certDer);
      await dial();
      await until(() => arrived.length == 2);
      expect(arrived.last.peerCertDer, victim.certDer);
    });
  }
}
