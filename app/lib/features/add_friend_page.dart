import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app/app_core.dart';
import '../app/language.dart';
import '../core/api.dart';
import '../platform/android_host.dart';
import 'home_page.dart';
import 'verify_page.dart';

class AddFriendPage extends StatelessWidget {
  const AddFriendPage({super.key, required this.core, this.host});
  final AppCore core;
  final AndroidHost? host;

  void _say(BuildContext context, String s) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<void> _copyLink(BuildContext context) async {
    if (core.ownEndpoints.isEmpty) return _say(context, tr('আগে ওয়াইফাইয়ে যুক্ত হও।', 'Connect to Wi-Fi first.'));
    final link = core.pairing.createInvite(ttl: Limits.linkInviteTtl, endpoints: core.ownEndpoints);
    await (host?.copySensitive(link) ?? Clipboard.setData(ClipboardData(text: link)));
    if (context.mounted) {
      _say(
        context,
        tr('লিংক কপি হয়েছে। ৩০ মিনিট চলবে, একবারই ব্যবহার করা যাবে।',
            'Link copied. It works for 30 minutes and only once.'),
      );
    }
  }

  Future<void> _paste(BuildContext context) async {
    final text = await askText(
      context,
      title: tr('বন্ধুর লিংক', "Friend's link"),
      hint: 'campusp2p:1:…',
    );
    if (text == null || text.isEmpty || !context.mounted) return;
    await _join(context, text);
  }

  Future<void> _scan(BuildContext context) async {
    final text = await Navigator.of(context)
        .push(MaterialPageRoute<String>(builder: (_) => const _ScanPage()));
    if (text == null || !context.mounted) return;
    await _join(context, text);
  }

  Future<void> _join(BuildContext context, String text) async {
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 24),
            Expanded(
              child: Text(tr('যুক্ত হচ্ছে… বন্ধুকে তার ফোনে অনুমতি দিতে বলো।',
                  'Connecting… Ask your friend to accept on their phone.')),
            ),
          ]),
        ),
      ),
    ));
    String? problem;
    Friend? friend;
    try {
      friend = await core.pairing.join(text);
    } on JoinException catch (e) {
      problem = switch (e.reason) {
        JoinFailure.unreachable =>
          tr('বন্ধুর ডিভাইসে পৌঁছানো যায়নি। তার অ্যাপ চালু আছে কি না, আর দুজনেই ক্যাম্পাস নেটওয়ার্কে আছ কি না দেখো।',
              "Your friend's device could not be reached. Check that their app is running and that you are both on the campus network."),
        JoinFailure.invalidInvite =>
          tr('এটা ঠিক CampusP2P-র কোড নয়, অথবা কপি করার সময় কিছু বাদ পড়েছে।',
              'This is not a valid CampusP2P code, or part of it was lost when copying.'),
        JoinFailure.refused =>
          tr('কোডটা আর চলবে না: সময় শেষ, অথবা আগেই কেউ ব্যবহার করেছে। বন্ধু নিজে কাউকে যোগ না করে থাকলে সাবধান, অন্য কেউ লিংকটা পেয়ে থাকতে পারে।',
              'This code no longer works: it expired or was already used. If your friend did not add anyone, be careful, because someone else may have the link.'),
        JoinFailure.declined => tr('বন্ধু অনুরোধটা নেয়নি।', 'Your friend declined the request.'),
        JoinFailure.failed => tr('যুক্ত হওয়া শেষ করা যায়নি। নতুন কোড নিয়ে আবার চেষ্টা করো।',
            'Pairing could not be completed. Get a new code and try again.'),
      };
    }
    if (!context.mounted) return;
    Navigator.pop(context); // progress dialog
    if (friend == null) {
      return showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(tr('যোগ হয়নি', 'Not added')),
          content: Text(problem ?? ''),
          actions: [
            FilledButton(onPressed: () => Navigator.pop(context), child: Text(tr('ঠিক আছে', 'OK'))),
          ],
        ),
      );
    }
    core.connections.setOwnEndpoints(core.ownEndpoints); // dial the new friend now
    await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
      builder: (_) => VerifyPage(core: core, fingerprint: friend!.fingerprint),
    ));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr('বন্ধু যোগ', 'Add friend'))),
        body: ListenableBuilder(
          listenable: core,
          builder: (context, _) => ListView(children: [
            if (!core.reachableFromOutside)
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: Text(tr('তোমার রাউটারে পোর্ট খোলা নেই', 'No open port on your router')),
                subtitle: Text(tr(
                    'অন্য হলের বন্ধু তোমার কোড দিয়ে যুক্ত হতে পারবে না। '
                        'বন্ধুকে তার কোড দেখাতে বলো, তুমি স্ক্যান করো বা তার লিংক বসাও।',
                    'A friend in another hall cannot use your code. '
                        'Ask them to show theirs, then scan it or paste their link.')),
              ),
            ListTile(
              leading: const Icon(Icons.qr_code_2),
              title: Text(tr('আমার QR দেখাও', 'Show my QR')),
              subtitle: Text(tr('সামনাসামনি থাকলে সবচেয়ে নিরাপদ', 'Safest when you are together')),
              onTap: core.ownEndpoints.isEmpty
                  ? () => _say(context, tr('আগে ওয়াইফাইয়ে যুক্ত হও।', 'Connect to Wi-Fi first.'))
                  : () => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => _QrPage(core: core, host: host),
                      ))),
            ),
            if (Platform.isAndroid)
              ListTile(
                leading: const Icon(Icons.qr_code_scanner),
                title: Text(tr('বন্ধুর QR স্ক্যান করো', "Scan a friend's QR")),
                onTap: () => unawaited(_scan(context)),
              ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.link),
              title: Text(tr('আমার লিংক কপি করো', 'Copy my link')),
              subtitle: Text(tr('দূরের বন্ধুকে SMS বা অন্য অ্যাপে পাঠাও', 'Send it by SMS or another app to a friend who is away')),
              onTap: () => unawaited(_copyLink(context)),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste),
              title: Text(tr('বন্ধুর লিংক বসাও', "Paste a friend's link")),
              onTap: () => unawaited(_paste(context)),
            ),
          ]),
        ),
      );
}

class _QrPage extends StatefulWidget {
  const _QrPage({required this.core, this.host});
  final AppCore core;
  final AndroidHost? host;
  @override
  State<_QrPage> createState() => _QrPageState();
}

class _QrPageState extends State<_QrPage> {
  String? _code; // null without a network
  late Timer _timer;
  var _left = Limits.qrInviteTtl;
  final _clock = Stopwatch()..start();
  late final _friendsBefore = widget.core.store.friends().length;

  @override
  void initState() {
    super.initState();
    _create();
    unawaited(widget.host?.setSecureScreen(true));
    widget.core.addListener(_maybeDone);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      setState(() => _left = Limits.qrInviteTtl - _clock.elapsed);
      if (_left <= Duration.zero || _code == null) setState(_create);
    });
  }

  /// Touches only the invite of this page: a link sent earlier keeps working.
  void _create() {
    _cancel();
    _clock.reset();
    _left = Limits.qrInviteTtl;
    final endpoints = widget.core.ownEndpoints;
    if (endpoints.isEmpty) return;
    _code = widget.core.pairing.createInvite(ttl: Limits.qrInviteTtl, endpoints: endpoints);
  }

  void _cancel() {
    final code = _code;
    if (code != null) widget.core.pairing.cancelInvite(code);
    _code = null;
  }

  /// Closes the code as soon as it has been used.
  void _maybeDone() {
    if (widget.core.store.friends().length > _friendsBefore && mounted) {
      widget.core.removeListener(_maybeDone);
      Navigator.of(context).popUntil((r) => r.isFirst);
    }
  }

  @override
  void dispose() {
    _timer.cancel();
    widget.core.removeListener(_maybeDone);
    _cancel();
    unawaited(widget.host?.setSecureScreen(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final code = _code;
    final s = _left.inSeconds.clamp(0, 3600);
    final time = '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
    return Scaffold(
      appBar: AppBar(title: Text(tr('আমার QR', 'My QR'))),
      body: Center(
        child: code == null
            ? Text(tr('ওয়াইফাই নেই। যুক্ত হলে এখানে নতুন কোড আসবে।',
                'No Wi-Fi. A new code will appear here once you are connected.'))
            : Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            color: Colors.white, // scanners need a light background in dark mode
            padding: const EdgeInsets.all(12),
            child: QrImageView(data: code, size: 280),
          ),
          const SizedBox(height: 16),
          Text(tr('বন্ধুকে CampusP2P দিয়ে স্ক্যান করতে বলো।', 'Ask your friend to scan this with CampusP2P.')),
          Text(tr('নতুন কোড আসবে $time পরে', 'New code in $time')),
        ]),
      ),
    );
  }
}

class _ScanPage extends StatefulWidget {
  const _ScanPage();
  @override
  State<_ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<_ScanPage> {
  bool _done = false;

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr('QR স্ক্যান', 'Scan QR'))),
        body: MobileScanner(
          onDetect: (capture) {
            final text = capture.barcodes
                .map((b) => b.rawValue)
                .where((v) => v != null && v.startsWith('campusp2p:'))
                .firstOrNull;
            if (text == null || _done) return;
            _done = true;
            Navigator.pop(context, text);
          },
          errorBuilder: (_, _) => Center(
            child: Text(tr('ক্যামেরা চালু করা যায়নি। ফোনের সেটিংসে ক্যামেরার অনুমতি দাও।',
                'The camera could not start. Allow camera access in the phone settings.')),
          ),
        ),
      );
}
