import 'package:campus_p2p/core/api.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('an endpoint accepts only a canonical unicast IPv4 address and port', () {
    expect(Endpoint('10.27.0.5', 40000).host, '10.27.0.5');
    for (final (host, port) in [
      ('10.0.0.1\u0000x', 1),
      ('010.0.0.1', 1),
      ('10.1', 1),
      ('example.org', 1),
      ('::1', 1),
      ('0.0.0.0', 1),
      ('224.0.0.1', 1),
      ('255.255.255.255', 1),
      ('', 1),
      ('10.0.0.1', 0),
      ('10.0.0.1', 65536),
    ]) {
      expect(() => Endpoint(host, port), throwsA(isA<ProtocolException>()));
    }
  });

  test('SEC-30 an endpoint never prints its address', () {
    expect('${Endpoint('10.27.0.5', 40000)}', isNot(contains('10.27')));
  });
}
