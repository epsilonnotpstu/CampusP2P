import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/language.dart';
import '../platform/android_host.dart';

/// Tells what still keeps messages from arriving while the app is not open, and
/// opens the right setting. Shows nothing when all is well.
class BackgroundHelp extends StatefulWidget {
  const BackgroundHelp({super.key, required this.host});
  final AndroidHost? host;
  @override
  State<BackgroundHelp> createState() => _BackgroundHelpState();
}

class _BackgroundHelpState extends State<BackgroundHelp> {
  bool _batteryFree = true, _autostartBlocked = false;
  late final AppLifecycleListener _resume;

  @override
  void initState() {
    super.initState();
    // The user comes back from the settings.
    _resume = AppLifecycleListener(onResume: () => unawaited(_read()));
    unawaited(_read());
  }

  @override
  void dispose() {
    _resume.dispose();
    super.dispose();
  }

  Future<void> _read() async {
    final host = widget.host;
    if (host == null) return;
    final free = await host.isIgnoringBattery(), blocked = await host.isAutostartBlocked();
    if (!mounted) return;
    setState(() {
      _batteryFree = free;
      _autostartBlocked = blocked;
    });
  }

  @override
  Widget build(BuildContext context) => Column(mainAxisSize: MainAxisSize.min, children: [
        if (!_batteryFree)
          ListTile(
            leading: const Icon(Icons.battery_alert),
            title: Text(tr('স্ক্রিন বন্ধ থাকলে মেসেজ দেরিতে আসতে পারে',
                'Messages may arrive late while the screen is off')),
            subtitle: Text(tr('ব্যাটারি সাশ্রয়ের বাইরে রাখতে চাপো', 'Tap to exempt the app from battery saving')),
            onTap: () async {
              await widget.host?.requestIgnoreBattery();
              await _read();
            },
          ),
        if (_autostartBlocked)
          ListTile(
            leading: const Icon(Icons.restart_alt),
            title: Text(tr('ফোন রিস্টার্টের পর মেসেজ আসবে না', 'No messages after the phone restarts')),
            subtitle: Text(tr('চাপো, তারপর CampusP2P-এর পাশে Autostart চালু করো',
                'Tap, then turn on Autostart next to CampusP2P')),
            onTap: () => unawaited(widget.host?.openAutostart()),
          ),
      ]);
}
