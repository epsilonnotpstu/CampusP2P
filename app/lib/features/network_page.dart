import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../app/language.dart';
import '../core/api.dart';
import '../platform/android_host.dart';
import 'home_page.dart';

class NetworkPage extends StatefulWidget {
  const NetworkPage({super.key, required this.core, this.host});
  final AppCore core;
  final AndroidHost? host;
  @override
  State<NetworkPage> createState() => _NetworkPageState();
}

class _NetworkPageState extends State<NetworkPage> {
  bool? _batteryFree;
  AppCore get core => widget.core;

  @override
  void initState() {
    super.initState();
    unawaited(_readBattery());
  }

  Future<void> _readBattery() async {
    final v = await widget.host?.isIgnoringBattery();
    if (mounted) setState(() => _batteryFree = v);
  }

  static (IconData, String, String) _explain(PortMapStatus s) => switch (s) {
        PortMapStatus.mapped => (
            Icons.check_circle,
            tr('পোর্ট খোলা আছে', 'Port is open'),
            tr('রাউটার পোর্ট খুলে দিয়েছে। অন্য হলের বন্ধু যুক্ত হতে পারার কথা।',
                'The router opened a port. Friends in other halls should be able to connect.')
          ),
        PortMapStatus.searching || PortMapStatus.off => (
            Icons.hourglass_top,
            tr('রাউটার খোঁজা হচ্ছে', 'Looking for the router'),
            ''
          ),
        PortMapStatus.noNetwork => (
            Icons.wifi_off,
            tr('ওয়াইফাই নেই', 'No Wi-Fi'),
            tr('ক্যাম্পাসের ওয়াইফাই বা তারের নেটওয়ার্কে যুক্ত হও।', 'Connect to the campus Wi-Fi or a cable.')
          ),
        PortMapStatus.noUpnp => (
            Icons.warning_amber,
            tr('রাউটারে UPnP পাওয়া যায়নি', 'The router does not offer UPnP'),
            tr('রাউটারের সেটিংসে UPnP চালু করো। না পারলে যার রাউটারে UPnP আছে, সেই বন্ধুর QR বা লিংক ব্যবহার করো।',
                'Turn on UPnP in the router settings. If you cannot, use the QR code or link of a friend whose router has it.')
          ),
        PortMapStatus.refused => (
            Icons.warning_amber,
            tr('রাউটার পোর্ট খুলতে দেয়নি', 'The router refused to open a port'),
            tr('রাউটার চালু-বন্ধ করে আবার চেষ্টা করো, অথবা নিজে পোর্ট ফরওয়ার্ড করে নিচে ঠিকানা দাও।',
                'Restart the router and try again, or forward a port yourself and enter the address below.')
          ),
      };

  Future<void> _manual() async {
    final old = core.manualEndpoint;
    final text = await askText(
      context,
      title: tr('হাতে খোলা পোর্টের ঠিকানা', 'Address of a port you forwarded'),
      hint: tr('রাউটারের WAN IP:পোর্ট', 'Router WAN IP:port'),
      initial: old == null ? '' : '${old.host}:${old.port}',
    );
    if (text == null) return;
    try {
      final parts = text.split(':');
      core.manualEndpoint = text.isEmpty ? null : Endpoint(parts[0], int.parse(parts[1]));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(tr('এভাবে লেখো: 10.0.0.5:40000', 'Write it like this: 10.0.0.5:40000'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr('নেটওয়ার্ক পরীক্ষা', 'Network check'))),
        body: ListenableBuilder(
          listenable: core,
          builder: (context, _) {
            final s = core.mapper.state;
            final (icon, title, help) = _explain(s.status);
            String show(Endpoint? e) => e == null ? tr('নেই', 'None') : '${e.host}:${e.port}';
            return ListView(children: [
              ListTile(leading: Icon(icon), title: Text(title), subtitle: help.isEmpty ? null : Text(help)),
              ListTile(title: Text(tr('অন্য হল থেকে ঠিকানা', 'Address from other halls')), subtitle: SelectableText(show(s.external))),
              ListTile(title: Text(tr('একই রাউটারে ঠিকানা', 'Address on this router')), subtitle: SelectableText(show(s.local))),
              ListTile(
                title: Text(tr('হাতে খোলা পোর্ট', 'Port you forwarded')),
                subtitle: Text(core.manualEndpoint == null
                    ? tr('UPnP না চললে রাউটারে TCP পোর্ট ${core.listenPort} এই ডিভাইসে ফরওয়ার্ড করে এখানে ঠিকানা দাও।',
                        'If UPnP does not work, forward TCP port ${core.listenPort} to this device on the router and enter the address here.')
                    : show(core.manualEndpoint)),
                trailing: const Icon(Icons.edit),
                onTap: () => unawaited(_manual()),
              ),
              if (_batteryFree == false)
                ListTile(
                  leading: const Icon(Icons.battery_alert),
                  title: Text(tr('স্ক্রিন বন্ধ থাকলে মেসেজ দেরিতে আসতে পারে',
                      'Messages may arrive late while the screen is off')),
                  subtitle: Text(tr('ব্যাটারি সাশ্রয়ের বাইরে রাখতে চাপো', 'Tap to exempt the app from battery saving')),
                  onTap: () async {
                    await widget.host?.requestIgnoreBattery();
                    await _readBattery();
                  },
                ),
              Padding(
                padding: const EdgeInsets.all(16),
                child: OutlinedButton.icon(
                  onPressed: core.networkChanged,
                  icon: const Icon(Icons.refresh),
                  label: Text(tr('আবার পরীক্ষা', 'Check again')),
                ),
              ),
            ]);
          },
        ),
      );
}
