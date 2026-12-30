import 'dart:async';
import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:campus_p2p/core/protocol/invite_codec.dart';
import 'package:flutter_test/flutter_test.dart';

class MemorySecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

void main() {
  test('removing a friend also withdraws a fresh approval', () async {
    final dir = Directory.systemTemp.createTempSync('a_app');
    final core = await AppCore.boot(
      directory: dir,
      secrets: MemorySecrets(),
      networkInfo: () async => null,
    );
    addTearDown(() async {
      await core.shutdown();
      dir.deleteSync(recursive: true);
    });
    core.ownName = 'Rafi';
    final here = Endpoint('127.0.0.1', core.listenPort);
    final bob = DeviceCert.generate();
    final bobPrint = fingerprintOf(bob.certDer);
    core.store.addContact(certDer: bob.certDer, name: 'Bob', endpoints: const []);

    core.pairing.requests.first.then((r) => r.approve()).ignore();
    final invite = decodeInvite(
        core.pairing.createInvite(ttl: Limits.qrInviteTtl, endpoints: [here]));
    final transport = TlsTransport(identity: bob, trustedCerts: () => const []);
    addTearDown(transport.close);
    final (link, cert) =
        await transport.dialPairing(here, fingerprint: invite.fingerprint);
    final closed = link.frames.drain<void>();
    link.send(PairRequestFrame(
        secret: invite.secret, certDer: bob.certDer, name: 'Bob', endpoints: const []));
    await closed;

    await core.connections.removeFriend(bobPrint);
    expect(core.store.friend(bobPrint), isNull);
    try {
      final again = await transport.dial(here, certDer: cert);
      await again.frames.first.timeout(const Duration(seconds: 2));
    } on Object catch (_) {
      // Refused, as it should be.
    }
    expect(core.store.friend(bobPrint)?.name, isNull, reason: 'the removed friend is back');
  });
}
