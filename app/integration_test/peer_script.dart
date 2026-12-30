import 'package:campus_p2p/app/app_core.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> until(bool Function() test, String what, [int seconds = 60]) async {
  final clock = Stopwatch()..start();
  while (!test()) {
    if (clock.elapsed.inSeconds >= seconds) fail('timed out waiting until $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// Both devices run this: 100 messages each way, with a restart of this side in
/// the middle. Checks that nothing is lost, repeated or out of order.
Future<AppCore> exchange(
  AppCore core,
  Future<AppCore> Function() boot, {
  required String me,
  required String other,
}) async {
  final friend = core.store.friends().single.fingerprint;
  expect(() => core.connections.sendMessage(friend, 'x'), throwsA(anything));
  core.connections.setVerified(friend, true);
  List<String> incoming() => [
        for (final m in core.store.messages(friend, limit: 1000))
          if (!m.outgoing) m.text,
      ];
  final clock = Stopwatch()..start();
  for (var i = 1; i <= 100; i++) {
    core.connections.sendMessage(friend, '$me-বাংলা-$i');
    await Future<void>.delayed(const Duration(milliseconds: 40));
    if (i == (me == 'phone' ? 40 : 70)) {
      await core.shutdown();
      core = await boot();
    }
  }
  await until(() => incoming().length >= 100, 'all 100 arrived', 120);
  await until(() => core.store.pending(friend).isEmpty, 'all 100 were acknowledged', 120);
  expect(incoming(), [for (var i = 1; i <= 100; i++) '$other-বাংলা-$i']);
  // ignore: avoid_print
  print('$me: 100 sent, 100 received in order, ${clock.elapsed.inSeconds} s');
  return core;
}
