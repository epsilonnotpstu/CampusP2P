import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../core/api.dart';
import '../platform/android_host.dart';
import 'add_friend_page.dart';
import 'chat_page.dart';
import 'network_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.core, this.host});
  final AppCore core;
  final AndroidHost? host;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  AppCore get core => widget.core;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_firstRun()));
  }

  Future<void> _firstRun() async {
    if (core.ownName == null) {
      final name = await askText(
        context,
        title: 'তোমার নাম',
        hint: 'বন্ধুরা এই নামে তোমাকে চিনবে',
        dismissible: false,
      );
      if (name != null) core.ownName = name;
    }
    final host = widget.host;
    if (host == null) return;
    await host.requestNotifications();
    await host.startService();
  }

  void _open(Widget page) =>
      unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page)));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: core,
        builder: (context, _) {
          final friends = core.store.friends();
          return Scaffold(
            appBar: AppBar(
              title: const Text('CampusP2P'),
              actions: [
                IconButton(
                  tooltip: 'নেটওয়ার্ক পরীক্ষা',
                  icon: Icon(
                    core.reachableFromOutside ? Icons.wifi_tethering : Icons.wifi_tethering_error,
                    color: core.reachableFromOutside ? null : Theme.of(context).colorScheme.error,
                  ),
                  onPressed: () => _open(NetworkPage(core: core, host: widget.host)),
                ),
              ],
            ),
            floatingActionButton: FloatingActionButton.extended(
              onPressed: () => _open(AddFriendPage(core: core, host: widget.host)),
              icon: const Icon(Icons.person_add_alt_1),
              label: const Text('বন্ধু যোগ'),
            ),
            body: friends.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(32),
                      child: Text(
                        'এখনো কোনো বন্ধু নেই।\n"বন্ধু যোগ" চেপে QR কোড বা লিংক দিয়ে শুরু করো।',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : ListView(children: [for (final f in friends) _tile(f)]),
          );
        },
      );

  Widget _tile(Friend f) {
    final online = core.connections.isOnline(f.fingerprint);
    final colors = Theme.of(context).colorScheme;
    return ListTile(
      leading: CircleAvatar(child: Text(f.name.characters.first)),
      title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: f.verified
          ? Text(online ? 'অনলাইন' : 'অফলাইন')
          : Text('নিরাপত্তা নম্বর মেলানো বাকি', style: TextStyle(color: colors.error)),
      trailing: Icon(
        f.verified ? Icons.verified_user : Icons.gpp_maybe,
        color: f.verified ? colors.primary : colors.error,
      ),
      onTap: () => _open(ChatPage(core: core, fingerprint: f.fingerprint)),
    );
  }
}

/// Asks for one line of text; returns null when cancelled.
Future<String?> askText(
  BuildContext context, {
  required String title,
  required String hint,
  String initial = '',
  bool dismissible = true,
  int maxLength = Limits.maxNameChars,
}) {
  final controller = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    barrierDismissible: dismissible,
    builder: (context) => PopScope(
      canPop: dismissible,
      child: AlertDialog(
        title: Text(title),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: maxLength,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          if (dismissible)
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('বাতিল')),
          FilledButton(
            onPressed: () {
              final v = controller.text.trim();
              if (v.isNotEmpty || dismissible) Navigator.pop(context, v);
            },
            child: const Text('ঠিক আছে'),
          ),
        ],
      ),
    ),
  );
}
