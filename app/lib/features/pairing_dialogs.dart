import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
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
        title: Text(_expired ? 'অনুরোধের সময় শেষ' : 'নতুন বন্ধুর অনুরোধ'),
        content: Text(_expired
            ? 'আবার যোগ করতে নতুন QR বা লিংক লাগবে।'
            : '"${widget.request.name}" নামে একজন তোমার QR বা লিংক ব্যবহার করেছে।\n\n'
                'তুমি কি এইমাত্র তাকে এটা দিয়েছ? নাম যে কেউ লিখতে পারে, তাই যোগ করার পরে নিরাপত্তা নম্বর মেলাবে।'),
        actions: _expired
            ? [FilledButton(onPressed: () => Navigator.pop(context, false), child: const Text('ঠিক আছে'))]
            : [
                TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('না, বাদ দাও')),
                FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('হ্যাঁ, যোগ করো')),
              ],
      );
}
