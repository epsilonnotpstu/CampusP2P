import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../app/language.dart';
import '../app/notifier.dart';
import '../core/api.dart';
import 'home_page.dart';
import 'verify_page.dart';

/// Right to left when the first letter is Arabic, Urdu, Hebrew and the like.
TextDirection directionOf(String text) =>
    _startsRightToLeft.hasMatch(text) ? TextDirection.rtl : TextDirection.ltr;
final _startsRightToLeft = RegExp(
  r'^\P{L}*[\u0590-\u08ff\ufb1d-\ufdff\ufe70-\ufeff\u{10800}-\u{10fff}\u{1e800}-\u{1efff}]',
  unicode: true,
);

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
    if (utf8.encode(text).length > Limits.maxTextBytes) {
      return _say(tr('মেসেজটা খুব বড়, ভাগ করে পাঠাও।', 'This message is too long. Send it in parts.'));
    }
    try {
      core.connections.sendMessage(fp, text);
      _input.clear();
    } catch (_) {
      _say(tr('মেসেজ পাঠানো যায়নি।', 'The message could not be sent.'));
    }
  }

  /// Enter sends, Shift+Enter starts a new line. While an input method is still
  /// composing a word, as many Bangla keyboards do, Enter belongs to it.
  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.enter ||
        HardwareKeyboard.instance.isShiftPressed ||
        (!_input.value.composing.isCollapsed && _input.value.isComposingRangeValid)) {
      return KeyEventResult.ignored;
    }
    _send();
    return KeyEventResult.handled;
  }

  void _say(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _menu(String choice, Friend friend) async {
    switch (choice) {
      case 'verify':
        _verify();
      case 'rename':
        final name = await askText(
          context,
          title: tr('নাম বদলাও', 'Rename'),
          hint: tr('নাম', 'Name'),
          initial: friend.name,
          problem: nameProblem,
        );
        if (name != null) core.store.rename(fp, name);
      case 'remove':
        final yes = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(tr('${friend.name}-কে মুছবে?', 'Delete ${friend.name}?')),
            content: Text(tr('সব মেসেজও মুছে যাবে, আর সে আর যুক্ত হতে পারবে না।',
                'All messages are deleted too, and they can no longer connect.')),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('না', 'No'))),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr('মুছে দাও', 'Delete'))),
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
                Text(online ? tr('অনলাইন', 'Online') : tr('অফলাইন', 'Offline'),
                    style: Theme.of(context).textTheme.bodySmall),
              ]),
              actions: [
                PopupMenuButton<String>(
                  onSelected: (c) => unawaited(_menu(c, friend)),
                  itemBuilder: (_) => [
                    PopupMenuItem(value: 'verify', child: Text(tr('নিরাপত্তা নম্বর', 'Safety number'))),
                    PopupMenuItem(value: 'rename', child: Text(tr('নাম বদলাও', 'Rename'))),
                    PopupMenuItem(value: 'remove', child: Text(tr('বন্ধু মুছে দাও', 'Delete friend'))),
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
              tr('নিরাপত্তা নম্বর না মেলানো পর্যন্ত ${friend.name}-এর সঙ্গে মেসেজ বন্ধ।',
                  'Messages with ${friend.name} are blocked until you compare the safety number.'),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _verify, child: Text(tr('নম্বর মেলাও', 'Compare number'))),
          ]),
        ),
      );

  Widget _chat(Friend friend, bool online) {
    final messages = core.store.messages(fp).reversed.toList();
    final waiting = online && !core.connections.peerReady(fp);
    return Column(children: [
      if (waiting)
        MaterialBanner(
          content: Text(tr('${friend.name} এখনো নম্বর মেলায়নি। মেলানোর পরে তোমার মেসেজ যাবে।',
              '${friend.name} has not compared the number yet. Your messages go out after that.')),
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
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _onKey,
              child: TextField(
                controller: _input,
                textDirection: directionOf(_input.text),
                onChanged: (_) => setState(() {}),
                enableIMEPersonalizedLearning: false, // keyboards should not remember
                minLines: 1,
                maxLines: 5,
                decoration: InputDecoration(
                  hintText: tr('মেসেজ লেখো', 'Write a message'),
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
            ),
          ),
          IconButton(tooltip: tr('পাঠাও', 'Send'), icon: const Icon(Icons.send), onPressed: _send),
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
          SelectableText(m.text, textDirection: directionOf(m.text)),
          const SizedBox(height: 2),
          Row(mainAxisSize: MainAxisSize.min, children: [
            Text(time, style: Theme.of(context).textTheme.labelSmall),
            if (m.outgoing) ...[
              const SizedBox(width: 4),
              Icon(
                m.delivered ? Icons.done_all : Icons.schedule,
                size: 14,
                semanticLabel: m.delivered ? tr('পৌঁছেছে', 'Delivered') : tr('অপেক্ষায়', 'Waiting'),
              ),
            ],
          ]),
        ]),
      ),
    );
  }
}
