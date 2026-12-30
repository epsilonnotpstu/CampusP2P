import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../app/language.dart';
import '../core/api.dart';

/// Asks the user about each joiner, whichever screen is open.
void listenForPairingRequests(AppCore core, GlobalKey<NavigatorState> navigator) {
  core.pairing.requests.listen((request) {
    final context = navigator.currentContext;
    if (context == null || !context.mounted) return request.decline();
    unawaited(showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _RequestDialog(request),
    ).then((yes) => yes == true ? request.approve() : request.decline()));
  });
}

class _RequestDialog extends StatefulWidget {
  const _RequestDialog(this.request);
  final PairingRequest request;
  @override
  State<_RequestDialog> createState() => _RequestDialogState();
}

class _RequestDialogState extends State<_RequestDialog> {
  bool _expired = false;

  @override
  void initState() {
    super.initState();
    unawaited(widget.request.expired.then((_) {
      if (mounted) setState(() => _expired = true);
    }));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(_expired
            ? tr('অনুরোধের সময় শেষ', 'The request has expired')
            : tr('নতুন বন্ধুর অনুরোধ', 'New friend request')),
        content: Text(_expired
            ? tr('আবার যোগ করতে নতুন QR বা লিংক লাগবে।', 'To add them you need a new QR code or link.')
            : tr(
                '"${widget.request.name}" নামে একজন তোমার QR বা লিংক ব্যবহার করেছে।\n\n'
                    'তুমি কি এইমাত্র তাকে এটা দিয়েছ? নাম যে কেউ লিখতে পারে, তাই যোগ করার পরে নিরাপত্তা নম্বর মেলাবে।',
                'Someone called "${widget.request.name}" used your QR code or link.\n\n'
                    'Did you just give it to them? Anyone can type any name, so compare the safety number after adding them.')),
        actions: _expired
            ? [FilledButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('ঠিক আছে', 'OK')))]
            : [
                TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('না, বাদ দাও', 'No, decline'))),
                FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr('হ্যাঁ, যোগ করো', 'Yes, add'))),
              ],
      );
}
