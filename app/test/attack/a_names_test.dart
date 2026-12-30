import 'dart:async';
import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/protocol/frame_codec.dart';
import 'package:flutter_test/flutter_test.dart';

class MemorySecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

Future<AppCore> boot(String name) async {
  final dir = Directory.systemTemp.createTempSync('a_names');
  final core = await AppCore.boot(
    directory: dir,
    secrets: MemorySecrets(),
    networkInfo: () async => null,
  );
  addTearDown(() async {
    await core.shutdown();
    dir.deleteSync(recursive: true);
  });
  core
    ..ownName = name
    ..manualEndpoint = Endpoint('127.0.0.1', core.listenPort);
  return core;
}

Future<Object?> pair(AppCore inviter, AppCore joiner) {
  inviter.pairing.requests.first.then((r) => r.approve()).ignore();
  return joiner.pairing
      .join(inviter.pairing
          .createInvite(ttl: Limits.qrInviteTtl, endpoints: inviter.ownEndpoints))
      .then<Object?>((_) => null, onError: (Object e) => (e as JoinException).reason);
}

void main() {
  // 24 drawn letters, 48 code points. The name field counts drawn letters and
  // allows 40; the protocol counts code points and allows 40.
  final bangla = 'কি' * 24;

  test('an own name the core accepted works for joining', () async {
    final inviter = await boot('Rafi'), joiner = await boot('Mina');
    try {
      joiner.ownName = bangla;
    } catch (_) {
      return; // Refusing the name at once is a correct answer too.
    }
    expect(await pair(inviter, joiner), isNull, reason: 'join failed');
  });

  test('an own name the core accepted works for inviting', () async {
    final inviter = await boot('Rafi'), joiner = await boot('Mina');
    try {
      inviter.ownName = bangla;
    } catch (_) {
      return;
    }
    expect(await pair(inviter, joiner), isNull, reason: 'join failed');
  });

  test('a name drawn as nothing is refused', () {
    // U+2800 is a symbol without the Default_Ignorable property, yet blank.
    expect(
      () => encodeFrame(const PairAcceptedFrame(name: '\u2800\u2800', endpoints: [])),
      throwsA(isA<ProtocolException>()),
    );
  });
}
