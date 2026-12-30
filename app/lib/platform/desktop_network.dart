import 'dart:io';

import '../core/api.dart';

/// Finds the default gateway from the Linux routing table and the local address
/// on the same interface. VPN interfaces without a gateway are skipped.
Future<NetworkInfo?> linuxNetworkInfo() async {
  try {
    final routes = parseDefaultRoutes(await File('/proc/net/route').readAsString());
    final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
    for (final (name, gateway) in routes) {
      for (final i in interfaces.where((i) => i.name == name)) {
        return NetworkInfo(localAddress: i.addresses.first, gateway: gateway);
      }
    }
  } catch (_) {}
  return null;
}

/// Default routes with a gateway, lowest metric first.
List<(String, InternetAddress)> parseDefaultRoutes(String table) {
  final found = <(int, String, InternetAddress)>[];
  for (final line in table.split('\n').skip(1)) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 8 || f[1] != '00000000' || f[7] != '00000000') continue;
    final hex = int.tryParse(f[2], radix: 16), metric = int.tryParse(f[6]);
    if (hex == null || hex == 0 || metric == null) continue;
    // The kernel prints the address in little-endian order.
    final ip = [for (var s = 0; s < 32; s += 8) (hex >> s) & 0xff].join('.');
    found.add((metric, f[0], InternetAddress(ip)));
  }
  found.sort((a, b) => a.$1.compareTo(b.$1));
  return [for (final r in found) (r.$2, r.$3)];
}
