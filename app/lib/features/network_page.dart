import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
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
            'পোর্ট খোলা আছে',
            'রাউটার পোর্ট খুলে দিয়েছে। অন্য হলের বন্ধু যুক্ত হতে পারার কথা।'
          ),
        PortMapStatus.searching || PortMapStatus.off => (Icons.hourglass_top, 'রাউটার খোঁজা হচ্ছে', ''),
        PortMapStatus.noNetwork => (Icons.wifi_off, 'ওয়াইফাই নেই', 'ক্যাম্পাসের ওয়াইফাই বা তারের নেটওয়ার্কে যুক্ত হও।'),
        PortMapStatus.noUpnp => (
            Icons.warning_amber,
            'রাউটারে UPnP পাওয়া যায়নি',
            'রাউটারের সেটিংসে UPnP চালু করো। না পারলে যার রাউটারে UPnP আছে, সেই বন্ধুর QR বা লিংক ব্যবহার করো।'
          ),
        PortMapStatus.refused => (
            Icons.warning_amber,
            'রাউটার পোর্ট খুলতে দেয়নি',
            'রাউটার চালু-বন্ধ করে আবার চেষ্টা করো, অথবা নিজে পোর্ট ফরওয়ার্ড করে নিচে ঠিকানা দাও।'
          ),
      };

  Future<void> _manual() async {
    final old = core.manualEndpoint;
    final text = await askText(
      context,
      title: 'হাতে খোলা পোর্টের ঠিকানা',
      hint: 'রাউটারের WAN IP:পোর্ট',
      initial: old == null ? '' : '${old.host}:${old.port}',
    );
    if (text == null) return;
    try {
      final parts = text.split(':');
      core.manualEndpoint = text.isEmpty ? null : Endpoint(parts[0], int.parse(parts[1]));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('এভাবে লেখো: 10.0.0.5:40000')));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('নেটওয়ার্ক পরীক্ষা')),
        body: ListenableBuilder(
          listenable: core,
          builder: (context, _) {
            final s = core.mapper.state;
            final (icon, title, help) = _explain(s.status);
            String show(Endpoint? e) => e == null ? 'নেই' : '${e.host}:${e.port}';
            return ListView(children: [
              ListTile(leading: Icon(icon), title: Text(title), subtitle: help.isEmpty ? null : Text(help)),
              ListTile(title: const Text('অন্য হল থেকে ঠিকানা'), subtitle: SelectableText(show(s.external))),
              ListTile(title: const Text('একই রাউটারে ঠিকানা'), subtitle: SelectableText(show(s.local))),
              ListTile(
                title: const Text('হাতে খোলা পোর্ট'),
                subtitle: Text(core.manualEndpoint == null
                    ? 'UPnP না চললে রাউটারে TCP পোর্ট ${core.listenPort} এই ডিভাইসে ফরওয়ার্ড করে এখানে ঠিকানা দাও।'
                    : show(core.manualEndpoint)),
                trailing: const Icon(Icons.edit),
                onTap: () => unawaited(_manual()),
              ),
              if (_batteryFree == false)
                ListTile(
                  leading: const Icon(Icons.battery_alert),
                  title: const Text('স্ক্রিন বন্ধ থাকলে মেসেজ দেরিতে আসতে পারে'),
                  subtitle: const Text('ব্যাটারি সাশ্রয়ের বাইরে রাখতে চাপো'),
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
                  label: const Text('আবার পরীক্ষা'),
                ),
              ),
            ]);
          },
        ),
      );
}
