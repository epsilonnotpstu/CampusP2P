// Opens and closes one port on the real router through the app's own code.
import 'dart:io';

import 'package:campus_p2p/core/net/upnp_port_mapper.dart';
import 'package:campus_p2p/platform/desktop_network.dart';

Future<void> main() async {
  final mapper = UpnpPortMapper(networkInfo: linuxNetworkInfo);
  final clock = Stopwatch()..start();
  mapper.states.listen((s) => stdout.writeln('${clock.elapsedMilliseconds} ms ${s.status.name}'));
  await mapper.start(45999);
  final e = mapper.state.external;
  stdout.writeln('external: ${e?.host}:${e?.port}');
  if (e != null) {
    // Nothing listens behind the port, so a refusal means the router forwards it.
    final server = await ServerSocket.bind(InternetAddress.anyIPv4, 45999);
    server.listen((s) => s.destroy());
    try {
      (await Socket.connect(e.host, e.port, timeout: const Duration(seconds: 3))).destroy();
      stdout.writeln('reachable through the outside address: yes');
    } catch (_) {
      stdout.writeln('reachable through the outside address: no');
    }
    await server.close();
  }
  await mapper.stop();
  stdout.writeln('stopped: ${mapper.state.status.name}');
  exit(0);
}
