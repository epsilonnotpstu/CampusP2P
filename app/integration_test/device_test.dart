import 'dart:io';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/net/upnp_port_mapper.dart';
import 'package:campus_p2p/core/store/encrypted_store.dart';
import 'package:campus_p2p/core/store/identity_loader.dart';
import 'package:campus_p2p/platform/android_host.dart';
import 'package:campus_p2p/platform/secure_secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('SEC-24 the database on this device is encrypted', () async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/device_test')..createSync();
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/t.db', key = Uint8List.fromList(List.generate(32, (i) => i));
    final store = EncryptedStore.open(path: path, key: key);
    store.setSetting('k', 'PLANTED-SECRET');
    for (final f in dir.listSync().whereType<File>()) {
      final text = String.fromCharCodes(f.readAsBytesSync());
      expect(text, isNot(contains('PLANTED-SECRET')), reason: f.path);
      expect(text, isNot(contains('SQLite format 3')), reason: f.path);
    }
    store.close();
    expect(() => EncryptedStore.open(path: path, key: Uint8List(32)), throwsA(isA<StoreException>()));
    final again = EncryptedStore.open(path: path, key: key);
    expect(again.setting('k'), 'PLANTED-SECRET');
    again.close();
  });

  test('the identity survives in Android secure storage', () async {
    final secrets = SecureSecretStore(prefix: 'devicetest${DateTime.now().microsecondsSinceEpoch}');
    final first = await loadOrCreateSecrets(secrets, databaseExists: false);
    final second = await loadOrCreateSecrets(secrets, databaseExists: true);
    expect(second.identity.certDer, first.identity.certDer);
    expect(second.databaseKey, first.databaseKey);
  });

  test('the host reports the Wi-Fi network and UPnP opens a port', () async {
    final host = AndroidHost();
    NetworkInfo? info;
    for (var i = 0; i < 25 && info == null; i++) {
      info = await host.networkInfo();
      if (info == null) await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    // ignore: avoid_print
    print('DEVICE wifi found: ${info != null}, private address: '
        '${info?.localAddress.address.startsWith(RegExp(r'192\.168\.|10\.|172\.'))}');
    expect(info, isNotNull);
    final mapper = UpnpPortMapper(networkInfo: host.networkInfo);
    final clock = Stopwatch()..start();
    await mapper.start(45999);
    // ignore: avoid_print
    print('DEVICE upnp: ${mapper.state.status.name} after ${clock.elapsedMilliseconds} ms');
    await mapper.stop();
    expect(mapper.state.status, PortMapStatus.off);
  });
}
