// The phone's half; see tool/laptop_peer_test.dart.
//   ../fl test integration_test/peer_test.dart -d <phone> --dart-define=INVITE=...
import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/platform/android_host.dart';
import 'package:campus_p2p/platform/secure_secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'peer_script.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const invite = String.fromEnvironment('INVITE');

  test('phone side', () async {
    final base = await getApplicationSupportDirectory();
    final data = Directory('${base.path}/peer-test-${DateTime.now().millisecondsSinceEpoch}');
    final host = AndroidHost();
    Future<AppCore> boot() async {
      final core = await AppCore.boot(
        directory: data,
        secrets: SecureSecretStore(prefix: data.path.split('/').last),
        networkInfo: host.networkInfo,
      );
      host.onNetworkChanged = core.networkChanged;
      return core;
    }

    var core = await boot();
    core.ownName = 'ফোন';
    await until(() => core.mapper.state.local != null, 'Wi-Fi was found');
    final friend = await core.pairing.join(invite);
    // ignore: avoid_print
    print('phone: paired with ${friend.name}');
    core.connections.setOwnEndpoints(core.ownEndpoints);
    core = await exchange(core, boot, me: 'phone', other: 'laptop');
    await Future<void>.delayed(const Duration(seconds: 3));
    await core.shutdown();
    data.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 10)));
}
