import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../app/notifier.dart';
import '../core/api.dart';
import 'home_page.dart';
import 'verify_page.dart';

class ChatPage extends StatefulWidget {
  const ChatPage({super.key, required this.core, required this.fingerprint});
  final AppCore core;
  final Fingerprint fingerprint;
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final _input = TextEditingController();
  AppCore get core => widget.core;
  Fingerprint get fp => widget.fingerprint;

  @override
  void initState() {
    super.initState();
    Notifier.openChat = fp;
  }

  @override
  void dispose() {
    if (Notifier.openChat == fp) Notifier.openChat = null;
    _input.dispose();
    super.dispose();
  }

  void _verify() => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => VerifyPage(core: core, fingerprint: fp),
      )));

  void _send() {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    if (utf8.encode(text).length > Limits.maxTextBytes) return _say('মেসেজটা খুব বড়, ভাগ করে পাঠাও।');
    try {
      core.connections.sendMessage(fp, text);
      _input.clear();
    } catch (_) {
      _say('মেসেজ পাঠানো যায়নি।');
    }
  }

  void _say(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _menu(String choice, Friend friend) async {
    switch (choice) {
      case 'verify':
        _verify();
      case 'rename':
        final name = await askText(context, title: 'নাম বদলাও', hint: 'নাম', initial: friend.name);
        if (name != null && name.isNotEmpty) core.store.rename(fp, name);
      case 'remove':
        final yes = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('${friend.name}-কে মুছবে?'),
            content: const Text('সব মেসেজও মুছে যাবে, আর সে আর যুক্ত হতে পারবে না।'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('না')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('মুছে দাও')),
            ],
          ),
        );
        if (yes != true) return;
        await core.connections.removeFriend(fp);
        if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: core,
        builder: (context, _) {
          final friend = core.store.friend(fp);
          if (friend == null) return const Scaffold();
          final online = core.connections.isOnline(fp);
          return Scaffold(
            appBar: AppBar(
              title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(friend.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                Text(online ? 'অনলাইন' : 'অফলাইন', style: Theme.of(context).textTheme.bodySmall),
              ]),
              actions: [
                PopupMenuButton<String>(
                  onSelected: (c) => unawaited(_menu(c, friend)),
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: 'verify', child: Text('নিরাপত্তা নম্বর')),
                    PopupMenuItem(value: 'rename', child: Text('নাম বদলাও')),
                    PopupMenuItem(value: 'remove', child: Text('বন্ধু মুছে দাও')),
                  ],
                ),
              ],
            ),
            body: SafeArea(child: friend.verified ? _chat(friend, online) : _blocked(friend)),
          );
        },
      );

  Widget _blocked(Friend friend) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.gpp_maybe, size: 56, color: Theme.of(context).colorScheme.error),
            const SizedBox(height: 16),
            Text(
              'নিরাপত্তা নম্বর না মেলানো পর্যন্ত ${friend.name}-এর সঙ্গে মেসেজ বন্ধ।',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _verify, child: const Text('নম্বর মেলাও')),
          ]),
        ),
      );

  Widget _chat(Friend friend, bool online) {
    final messages = core.store.messages(fp).reversed.toList();
    final waiting = online && !core.connections.peerReady(fp);
    return Column(children: [
      if (waiting)
        MaterialBanner(
          content: Text('${friend.name} এখনো নম্বর মেলায়নি। মেলানোর পরে তোমার মেসেজ যাবে।'),
          actions: const [SizedBox.shrink()],
        ),
      Expanded(
        child: ListView.builder(
          reverse: true,
          padding: const EdgeInsets.all(12),
          itemCount: messages.length,
          itemBuilder: (_, i) => _bubble(messages[i]),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
        child: Row(children: [
          Expanded(
            child: CallbackShortcuts(
              bindings: {const SingleActivator(LogicalKeyboardKey.enter): _send},
              child: TextField(
                controller: _input,
                minLines: 1,
                maxLines: 5,
                decoration: const InputDecoration(
                  hintText: 'মেসেজ লেখো',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
          ),
          IconButton(tooltip: 'পাঠাও', icon: const Icon(Icons.send), onPressed: _send),
        ]),
      ),
    ]);
  }

  Widget _bubble(ChatMessage m) {
    final colors = Theme.of(context).colorScheme;
    final t = m.shownAt.toLocal();
    final time = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return Align(
      alignment: m.outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 420),
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: m.outgoing ? colors.primaryContainer : colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          SelectableText(m.text),
          const SizedBox(height: 2),
          Row(mainAxisSize: MainAxisSize.min, children: [
            Text(time, style: Theme.of(context).textTheme.labelSmall),
            if (m.outgoing) ...[
              const SizedBox(width: 4),
              Icon(
                m.delivered ? Icons.done_all : Icons.schedule,
                size: 14,
                semanticLabel: m.delivered ? 'পৌঁছেছে' : 'অপেক্ষায়',
              ),
            ],
          ]),
        ]),
      ),
    );
  }
}
