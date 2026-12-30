import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../app/language.dart';
import '../core/api.dart';
import '../core/protocol/frame_codec.dart' show isValidName;
import '../platform/android_host.dart';
import 'add_friend_page.dart';
import 'background_help.dart';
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
      final name = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        // Rebuilt when the language changes.
        builder: (_) => ListenableBuilder(
          listenable: core,
          builder: (_, _) => _TextDialog(
            title: tr('তোমার নাম', 'Your name'),
            hint: tr('বন্ধুরা এই নামে তোমাকে চিনবে', 'Friends will see this name'),
            dismissible: false,
            problem: nameProblem,
            header: SegmentedButton<AppLanguage>(
              segments: [
                for (final l in AppLanguage.values) ButtonSegment(value: l, label: Text(l.label)),
              ],
              selected: {core.language},
              onSelectionChanged: (s) => _setLanguage(s.single),
            ),
          ),
        ),
      );
      if (name != null) core.ownName = name;
    }
    final host = widget.host;
    if (host == null) return;
    await host.setLanguage(core.language.name);
    await host.requestNotifications();
    await host.startService();
  }

  void _setLanguage(AppLanguage language) {
    core.language = language;
    unawaited(widget.host?.setLanguage(language.name));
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
                PopupMenuButton<AppLanguage>(
                  tooltip: 'ভাষা · Language',
                  icon: const Icon(Icons.translate),
                  onSelected: _setLanguage,
                  itemBuilder: (_) => [
                    for (final l in AppLanguage.values)
                      CheckedPopupMenuItem(value: l, checked: l == core.language, child: Text(l.label)),
                  ],
                ),
                IconButton(
                  tooltip: tr('নেটওয়ার্ক পরীক্ষা', 'Network check'),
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
              label: Text(tr('বন্ধু যোগ', 'Add friend')),
            ),
            body: Column(children: [
              BackgroundHelp(host: widget.host),
              Expanded(
                child: friends.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        tr('এখনো কোনো বন্ধু নেই।\n"বন্ধু যোগ" চেপে QR কোড বা লিংক দিয়ে শুরু করো।',
                            'No friends yet.\nTap "Add friend" and start with a QR code or a link.'),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : ListView(children: [for (final f in friends) _tile(f)]),
              ),
            ]),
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
          ? Text(online ? tr('অনলাইন', 'Online') : tr('অফলাইন', 'Offline'))
          : Text(tr('নিরাপত্তা নম্বর মেলানো বাকি', 'Safety number not compared yet'),
              style: TextStyle(color: colors.error)),
      trailing: Icon(
        f.verified ? Icons.verified_user : Icons.gpp_maybe,
        color: f.verified ? colors.primary : colors.error,
      ),
      onTap: () => _open(ChatPage(core: core, fingerprint: f.fingerprint)),
    );
  }
}

/// Null when [name] can be used.
String? nameProblem(String name) => isValidName(name)
    ? null
    : tr('নামটা খালি, খুব বড়, বা এতে অদৃশ্য অক্ষর আছে।',
        'The name is empty, too long, or has hidden characters.');

/// Asks for one line of text; returns null when cancelled. While [problem]
/// returns a text, that is shown and the dialog stays open.
Future<String?> askText(
  BuildContext context, {
  required String title,
  required String hint,
  String initial = '',
  String? Function(String)? problem,
}) =>
    showDialog<String>(
      context: context,
      builder: (_) => _TextDialog(title: title, hint: hint, initial: initial, problem: problem),
    );

class _TextDialog extends StatefulWidget {
  const _TextDialog({
    required this.title,
    required this.hint,
    this.initial = '',
    this.dismissible = true,
    this.problem,
    this.header,
  });
  final String title, hint, initial;
  final bool dismissible;
  final String? Function(String)? problem;
  final Widget? header;
  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _controller = TextEditingController(text: widget.initial);
  bool _showProblem = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? get _problem => widget.problem?.call(_controller.text.trim());

  void _accept() {
    if (_problem != null) return setState(() => _showProblem = true);
    Navigator.pop(context, _controller.text.trim());
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: widget.dismissible,
        child: AlertDialog(
          title: Text(widget.title),
          scrollable: true,
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            if (widget.header != null) ...[widget.header!, const SizedBox(height: 16)],
            TextField(
              controller: _controller,
              autofocus: true,
              onChanged: (_) => setState(() => _showProblem = false),
              onSubmitted: (_) => _accept(),
              decoration: InputDecoration(
                hintText: widget.hint,
                errorText: _showProblem ? _problem : null,
                errorMaxLines: 3,
              ),
            ),
          ]),
          actions: [
            if (widget.dismissible)
              TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('বাতিল', 'Cancel'))),
            FilledButton(onPressed: _accept, child: Text(tr('ঠিক আছে', 'OK'))),
          ],
        ),
      );
}
