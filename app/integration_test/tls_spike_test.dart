import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../tool/spike/tls_spike.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  test('pinned mutual TLS on this device', () async {
    final r = await runTlsSpike();
    // ignore: avoid_print
    r.forEach((k, v) => print('SPIKE $k => $v'));
    expect(judge(r), isEmpty);
  });
}
