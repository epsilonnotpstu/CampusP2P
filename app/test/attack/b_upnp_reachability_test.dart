import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/net/upnp_port_mapper.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/connection_manager_tls_test.dart' show Node;
import '../core/net/upnp_port_mapper_test.dart'
    show FakeIgd, appPort, gateway, phone, waitFor;

/// Only one side of a pair needs a mapping. The other side can then be reached
/// by nobody, so it must always know a working address of the mapped side.
void main() {
  late FakeIgd igd;
  setUp(() async => igd = await FakeIgd.start(gateway));

  UpnpPortMapper mapper({Duration renew = const Duration(minutes: 30)}) {
    final m = UpnpPortMapper(
      networkInfo: () async => NetworkInfo(localAddress: phone, gateway: gateway),
      ssdpTarget: gateway,
      ssdpPort: igd.udp.port,
      searchTime: const Duration(milliseconds: 150),
      exchangeTime: const Duration(seconds: 1),
      renewAfter: renew,
    );
    addTearDown(() => m.stop().timeout(const Duration(seconds: 3)));
    return m;
  }

  test('the external port survives a restart of the app', () async {
    final before = mapper();
    await before.start(appPort);
    final known = before.state.external!; // what every friend has stored
    await before.stop();

    final after = mapper();
    await after.start(appPort);
    expect(after.state.status, PortMapStatus.mapped);
    expect(after.state.external!.port, known.port,
        reason: 'friends without a mapping still dial the old port');
  });

  test('one failed renewal does not make friends forget a mapping that still works', () async {
    final a = Node(), b = Node();
    await Future.wait([a.listen(), b.listen()]);
    a.befriend(b);
    b.befriend(a);
    await Future.wait([a.manager.start(), b.manager.start()]);
    await waitFor(() => a.manager.isOnline(b.fp) && b.manager.isOnline(a.fp));

    final m = mapper(renew: const Duration(milliseconds: 300));
    // As AppCore does.
    m.states.listen((s) => b.manager.setOwnEndpoints([?s.external, ?s.local]));
    await m.start(appPort);
    final external = m.state.external!;
    List<Endpoint> known() => a.store.friend(b.fp)!.endpoints;
    await waitFor(() => known().contains(external));

    igd.fault = (_, _) => 501;
    await waitFor(() => m.state.status == PortMapStatus.refused);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(igd.mappings, contains('TCP:${external.port}'), reason: 'the port is still open');
    expect(known().contains(external), isTrue, reason: 'the friend lost the only way back');
  });

  test('SEC-29 a mapping whose lease cannot be read is not accepted as finite', () async {
    igd.leaseReadBack = '';
    final m = mapper();
    await m.start(appPort);
    expect(m.state.status, PortMapStatus.refused);
  });
}
