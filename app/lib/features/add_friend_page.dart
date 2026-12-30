import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app/app_core.dart';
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
    if (core.ownEndpoints.isEmpty) return _say(context, 'আগে ওয়াইফাইয়ে যুক্ত হও।');
    final link = core.pairing.createInvite(ttl: Limits.linkInviteTtl, endpoints: core.ownEndpoints);
    await Clipboard.setData(ClipboardData(text: link));
    if (context.mounted) {
      _say(context, 'লিংক কপি হয়েছে। ৩০ মিনিট চলবে, একবারই ব্যবহার করা যাবে।');
    }
  }

  Future<void> _paste(BuildContext context) async {
    final text = await askText(
      context,
      title: 'বন্ধুর লিংক',
      hint: 'campusp2p:1:…',
      maxLength: 400,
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
      builder: (_) => const PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(children: [
            CircularProgressIndicator(),
            SizedBox(width: 24),
            Expanded(child: Text('যুক্ত হচ্ছে… বন্ধুকে তার ফোনে অনুমতি দিতে বলো।')),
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
          'বন্ধুর ডিভাইসে পৌঁছানো যায়নি। তার অ্যাপ চালু আছে কি না, আর দুজনেই ক্যাম্পাস নেটওয়ার্কে আছ কি না দেখো।',
        JoinFailure.invalidInvite => 'এটা ঠিক CampusP2P-র কোড নয়, অথবা কপি করার সময় কিছু বাদ পড়েছে।',
        JoinFailure.refused =>
          'কোডটা আর চলবে না: সময় শেষ, অথবা আগেই কেউ ব্যবহার করেছে। বন্ধু নিজে কাউকে যোগ না করে থাকলে সাবধান, অন্য কেউ লিংকটা পেয়ে থাকতে পারে।',
        JoinFailure.declined => 'বন্ধু অনুরোধটা নেয়নি।',
        JoinFailure.failed => 'যুক্ত হওয়া শেষ করা যায়নি। নতুন কোড নিয়ে আবার চেষ্টা করো।',
      };
    }
    if (!context.mounted) return;
    Navigator.pop(context); // progress dialog
    if (friend == null) {
      return showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('যোগ হয়নি'),
          content: Text(problem ?? ''),
          actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('ঠিক আছে'))],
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
        appBar: AppBar(title: const Text('বন্ধু যোগ')),
        body: ListenableBuilder(
          listenable: core,
          builder: (context, _) => ListView(children: [
            if (!core.reachableFromOutside)
              const ListTile(
                leading: Icon(Icons.info_outline),
                title: Text('তোমার রাউটারে পোর্ট খোলা নেই'),
                subtitle: Text('অন্য হলের বন্ধু তোমার কোড দিয়ে যুক্ত হতে পারবে না। '
                    'বন্ধুকে তার কোড দেখাতে বলো, তুমি স্ক্যান করো বা তার লিংক বসাও।'),
              ),
            ListTile(
              leading: const Icon(Icons.qr_code_2),
              title: const Text('আমার QR দেখাও'),
              subtitle: const Text('সামনাসামনি থাকলে সবচেয়ে নিরাপদ'),
              onTap: core.ownEndpoints.isEmpty
                  ? () => _say(context, 'আগে ওয়াইফাইয়ে যুক্ত হও।')
                  : () => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
                        builder: (_) => _QrPage(core: core, host: host),
                      ))),
            ),
            if (Platform.isAndroid)
              ListTile(
                leading: const Icon(Icons.qr_code_scanner),
                title: const Text('বন্ধুর QR স্ক্যান করো'),
                onTap: () => unawaited(_scan(context)),
              ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('আমার লিংক কপি করো'),
              subtitle: const Text('দূরের বন্ধুকে SMS বা অন্য অ্যাপে পাঠাও'),
              onTap: () => unawaited(_copyLink(context)),
            ),
            ListTile(
              leading: const Icon(Icons.content_paste),
              title: const Text('বন্ধুর লিংক বসাও'),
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
  late String _code;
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
      if (_left <= Duration.zero) setState(_create);
    });
  }

  void _create() {
    _clock.reset();
    _left = Limits.qrInviteTtl;
    _code = widget.core.pairing
        .createInvite(ttl: Limits.qrInviteTtl, endpoints: widget.core.ownEndpoints);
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
    widget.core.pairing.cancelInvite();
    unawaited(widget.host?.setSecureScreen(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = _left.inSeconds.clamp(0, 3600);
    return Scaffold(
      appBar: AppBar(title: const Text('আমার QR')),
      body: Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            color: Colors.white, // scanners need a light background in dark mode
            padding: const EdgeInsets.all(12),
            child: QrImageView(data: _code, size: 280),
          ),
          const SizedBox(height: 16),
          const Text('বন্ধুকে CampusP2P দিয়ে স্ক্যান করতে বলো।'),
          Text('নতুন কোড আসবে ${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')} পরে'),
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
        appBar: AppBar(title: const Text('QR স্ক্যান')),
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
          errorBuilder: (_, _) => const Center(
            child: Text('ক্যামেরা চালু করা যায়নি। ফোনের সেটিংসে ক্যামেরার অনুমতি দাও।'),
          ),
        ),
      );
}
