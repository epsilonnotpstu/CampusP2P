import 'package:campus_p2p/platform/desktop_network.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads default gateways in metric order and skips other routes', () {
    const table = 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n'
        'wlan0\t00000000\t0100A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n'
        'eth0\t00000000\t01DD1B0A\t0003\t0\t0\t100\t00000000\t0\t0\t0\n'
        'tun0\t00000000\t00000000\t0001\t0\t0\t50\t00000000\t0\t0\t0\n'
        'wlan0\t0000A8C0\t00000000\t0001\t0\t0\t600\t00FFFFFF\t0\t0\t0\n';
    expect(
      [for (final (name, gw) in parseDefaultRoutes(table)) '$name ${gw.address}'],
      ['eth0 10.27.221.1', 'wlan0 192.168.0.1'],
    );
    expect(parseDefaultRoutes('garbage\nx y z'), isEmpty);
  });
}
