import 'dart:async';
import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:flutter_test/flutter_test.dart';

class MemorySecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

void main() {
  for (final inviterStops in [true, false]) {
    test('stopping while a request waits ends both sides, inviterStops=$inviterStops', () async {
      final unhandled = <Object>[];
      final finished = Completer<void>();
      runZonedGuarded(() async {
        final dirs = <Directory>[];
        final cores = <AppCore>[];
        for (final name in ['Rafi', 'Mina']) {
          final dir = Directory.systemTemp.createTempSync('a_shutdown');
          final core = await AppCore.boot(
              directory: dir, secrets: MemorySecrets(), networkInfo: () async => null);
          core
            ..ownName = name
            ..manualEndpoint = Endpoint('127.0.0.1', core.listenPort);
          dirs.add(dir);
          cores.add(core);
        }
        final [inviter, joiner] = cores;
        final asked = inviter.pairing.requests.first;
        final result = joiner.pairing
            .join(inviter.pairing
                .createInvite(ttl: Limits.qrInviteTtl, endpoints: inviter.ownEndpoints))
            .then<Object>((f) => f, onError: (Object e) => e);
        final request = await asked;
        await (inviterStops ? inviter : joiner).shutdown();
        await request.expired.timeout(const Duration(seconds: 3));
        request.approve(); // The dialog may still be open.
        expect(await result.timeout(const Duration(seconds: 3)), isA<JoinException>());
        await Future.wait([for (final c in cores) c.shutdown()]);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        for (final d in dirs) {
          d.deleteSync(recursive: true);
        }
        finished.complete();
      }, (e, s) {
        unhandled.add(e);
        if (!finished.isCompleted) finished.completeError(e, s);
      });
      await finished.future;
      expect(unhandled, isEmpty);
    });
  }
}
