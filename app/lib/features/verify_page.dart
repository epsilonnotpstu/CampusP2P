import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
import '../app/language.dart';
import '../core/api.dart';
import '../core/identity/safety_number.dart';

/// Shows the 60 digits both phones must agree on.
class VerifyPage extends StatelessWidget {
  const VerifyPage({super.key, required this.core, required this.fingerprint});
  final AppCore core;
  final Fingerprint fingerprint;

  @override
  Widget build(BuildContext context) {
    final friend = core.store.friend(fingerprint);
    if (friend == null) return const Scaffold();
    final groups = safetyNumber(core.self, fingerprint).split(' ');
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('নিরাপত্তা নম্বর', 'Safety number'))),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            tr('${friend.name}-এর ফোনেও এই একই নম্বর থাকার কথা।',
                "${friend.name}'s device should show this same number."),
            style: text.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(tr(
              'সামনাসামনি দুই ফোন পাশাপাশি ধরো, অথবা সাধারণ ফোন কলে চেনা গলায় পুরো নম্বরটা পড়ে মেলাও। '
                  'যে চ্যাটে লিংক পাঠিয়েছ, সেখানে নম্বর পাঠিয়ে মেলাবে না।',
              'Hold both screens side by side, or read the whole number aloud in a normal phone call where you know the voice. '
                  'Do not compare it in the chat where you sent the link.')),
          const SizedBox(height: 24),
          for (var row = 0; row < 4; row++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              // Shrinks rather than cutting off digits when the user has large text.
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  groups.skip(row * 3).take(3).join('  '),
                  style: text.headlineSmall?.copyWith(fontFamily: 'monospace'),
                ),
              ),
            ),
          const SizedBox(height: 32),
          if (friend.verified)
            OutlinedButton(
              onPressed: () {
                core.connections.setVerified(fingerprint, false);
                Navigator.pop(context);
              },
              child: Text(tr('যাচাই বাতিল করো', 'Undo verification')),
            )
          else ...[
            FilledButton.icon(
              icon: const Icon(Icons.verified_user),
              onPressed: () => _confirm(context, friend),
              label: Text(tr('সব সংখ্যা হুবহু মিলেছে', 'All digits match')),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.gpp_bad),
              onPressed: () => _mismatch(context, friend),
              label: Text(tr('মেলেনি', 'They do not match')),
            ),
          ],
        ],
      ),
    );
  }

  /// A second question, because the button is also the quickest way to get rid of
  /// this page, and everything depends on it being true.
  Future<void> _confirm(BuildContext context, Friend friend) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('সত্যিই মিলিয়েছ?', 'Did you really compare?')),
        content: Text(tr(
            'তুমি কি ${friend.name}-এর সঙ্গে সামনাসামনি বা চেনা গলায় ফোন কলে ৬০টা সংখ্যাই মিলিয়েছ?\n\n'
                'না মিলিয়ে "হ্যাঁ" চাপলে মাঝখানে কেউ থাকলে সে তোমাদের সব মেসেজ পড়তে পারবে।',
            'Did you compare all 60 digits with ${friend.name}, in person or in a call where you know the voice?\n\n'
                'If you press "Yes" without comparing, someone in the middle could read all your messages.')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(tr('না, এখনো না', 'No, not yet'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(tr('হ্যাঁ, সব মিলিয়েছি', 'Yes, all of them'))),
        ],
      ),
    );
    if (sure != true || !context.mounted) return;
    core.connections.setVerified(fingerprint, true);
    Navigator.pop(context);
  }

  Future<void> _mismatch(BuildContext context, Friend friend) async {
    final delete = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr('সাবধান', 'Careful')),
        content: Text(tr(
            'নম্বর না মিললে মাঝখানে অন্য কেউ বন্ধু সেজে থাকতে পারে। '
                'এই কন্ট্যাক্ট মুছে দিয়ে সামনাসামনি QR স্ক্যান করে আবার যোগ করো।',
            'If the numbers differ, someone else may be posing as your friend. '
                'Delete this contact, then add them again in person by scanning the QR code.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('আবার মিলিয়ে দেখি', 'Compare again'))),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr('মুছে দাও', 'Delete'))),
        ],
      ),
    );
    if (delete != true) return;
    await core.connections.removeFriend(friend.fingerprint);
    if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
  }
}
