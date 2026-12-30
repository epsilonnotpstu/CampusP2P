// The laptop's half of a test with a real phone. Not part of the normal suite:
//   PEER_DIR=<dir> ../fl test tool/laptop_peer_test.dart
// It writes an invite to <dir>/invite; pass that to integration_test/peer_test.dart.
import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/platform/desktop_network.dart';
import 'package:flutter_test/flutter_test.dart';

import '../integration_test/peer_script.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

void main() {
  final out = Directory(Platform.environment['PEER_DIR']!);

  test('laptop side', () async {
    final data = Directory.systemTemp.createTempSync('laptop_peer');
    final secrets = _Secrets();
    Future<AppCore> boot() =>
        AppCore.boot(directory: data, secrets: secrets, networkInfo: linuxNetworkInfo);
    var core = await boot();
    core.ownName = 'ল্যাপটপ';
    await until(() => core.mapper.state.local != null, 'the network was found');
    await until(() => core.mapper.state.status != PortMapStatus.searching, 'the router answered');
    // ignore: avoid_print
    print('laptop: port ${core.mapper.state.status.name}');
    core.pairing.requests.listen((r) => r.approve());
    File('${out.path}/invite').writeAsStringSync(
        core.pairing.createInvite(ttl: Limits.linkInviteTtl, endpoints: core.ownEndpoints));

    await until(() => core.store.friends().isNotEmpty, 'the phone joined', 900);
    core = await exchange(core, boot, me: 'laptop', other: 'phone');
    await Future<void>.delayed(const Duration(seconds: 3)); // let the last ack out
    await core.shutdown();
    data.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 20)));
}
