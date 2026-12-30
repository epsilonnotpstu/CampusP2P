import 'package:material_ui/material_ui.dart';

import '../app/app_core.dart';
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
      appBar: AppBar(title: const Text('নিরাপত্তা নম্বর')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('${friend.name}-এর ফোনেও এই একই নম্বর থাকার কথা।', style: text.titleMedium),
          const SizedBox(height: 8),
          const Text('সামনাসামনি দুই ফোন পাশাপাশি ধরো, অথবা সাধারণ ফোন কলে চেনা গলায় পুরো নম্বরটা পড়ে মেলাও। '
              'যে চ্যাটে লিংক পাঠিয়েছ, সেখানে নম্বর পাঠিয়ে মেলাবে না।'),
          const SizedBox(height: 24),
          for (var row = 0; row < 4; row++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  for (final g in groups.skip(row * 3).take(3))
                    Text(g, style: text.headlineSmall?.copyWith(fontFamily: 'monospace')),
                ],
              ),
            ),
          const SizedBox(height: 32),
          if (friend.verified)
            OutlinedButton(
              onPressed: () {
                core.connections.setVerified(fingerprint, false);
                Navigator.pop(context);
              },
              child: const Text('যাচাই বাতিল করো'),
            )
          else ...[
            FilledButton.icon(
              icon: const Icon(Icons.verified_user),
              onPressed: () {
                core.connections.setVerified(fingerprint, true);
                Navigator.pop(context);
              },
              label: const Text('সব সংখ্যা হুবহু মিলেছে'),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.gpp_bad),
              onPressed: () => _mismatch(context, friend),
              label: const Text('মেলেনি'),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _mismatch(BuildContext context, Friend friend) async {
    final delete = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('সাবধান'),
        content: const Text('নম্বর না মিললে মাঝখানে অন্য কেউ বন্ধু সেজে থাকতে পারে। '
            'এই কন্ট্যাক্ট মুছে দিয়ে সামনাসামনি QR স্ক্যান করে আবার যোগ করো।'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('আবার মিলিয়ে দেখি')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('মুছে দাও')),
        ],
      ),
    );
    if (delete != true) return;
    await core.connections.removeFriend(friend.fingerprint);
    if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
  }
}
