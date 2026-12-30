// A friend that sends on command, for timing tests with a real phone. Run from app/:
//   PEER_DIR=<dir> ../fl test tool/robot_peer_test.dart
// Commands are lines appended to <dir>/cmd: invite | verify | send <text> | quit
// Events go to <dir>/log as "<epoch seconds> <event>". Keeps its identity in <dir>.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/safety_number.dart';
import 'package:campus_p2p/platform/desktop_network.dart';
import 'package:flutter_test/flutter_test.dart';

class _FileSecrets implements SecretStore {
  _FileSecrets(this.file);
  final File file;
  Map<String, dynamic> get _all =>
      file.existsSync() ? jsonDecode(file.readAsStringSync()) as Map<String, dynamic> : {};
  @override
  Future<String?> read(String key) async => _all[key] as String?;
  @override
  Future<void> write(String key, String value) async =>
      file.writeAsStringSync(jsonEncode({..._all, key: value}));
}

void main() {
  final dir = Directory(Platform.environment['PEER_DIR']!);

  test('robot', () async {
    final log = File('${dir.path}/log'), cmd = File('${dir.path}/cmd')..writeAsStringSync('');
    void say(String s) => log.writeAsStringSync(
        '${(DateTime.now().microsecondsSinceEpoch / 1e6).toStringAsFixed(3)} $s\n',
        mode: FileMode.append, flush: true);
    final core = await AppCore.boot(
      directory: Directory('${dir.path}/data'),
      secrets: _FileSecrets(File('${dir.path}/secrets.json')),
      networkInfo: linuxNetworkInfo,
    );
    core.ownName ??= 'Robot test';
    core.pairing.requests.listen((r) => r.approve());
    final waiting = <String, String>{};
    var friends = core.store.friends().length;
    String state() {
      final f = core.store.friends().firstOrNull;
      if (f == null) return 'no friend';
      return 'online=${core.connections.isOnline(f.fingerprint)} '
          'ready=${core.connections.peerReady(f.fingerprint)}';
    }

    var last = '';
    final done = Completer<void>();
    var read = 0;
    core.incoming.listen((_) => say('received'));
    Timer.periodic(const Duration(milliseconds: 20), (t) {
      if (state() != last) say(last = state());
      final f = core.store.friends().firstOrNull;
      if (core.store.friends().length != friends) {
        friends = core.store.friends().length;
        if (f != null) say('paired; number ${safetyNumber(core.self, f.fingerprint)}');
      }
      if (f != null && waiting.isNotEmpty) {
        for (final m in core.store.messages(f.fingerprint, limit: 50)) {
          if (m.outgoing && m.delivered && waiting.remove(m.id) != null) say('delivered ${m.text}');
        }
      }
      final lines = cmd.readAsStringSync().split('\n');
      while (read < lines.length - 1) {
        final line = lines[read++];
        if (line == 'invite') {
          File('${dir.path}/invite').writeAsStringSync(core.pairing
              .createInvite(ttl: Limits.linkInviteTtl, endpoints: core.ownEndpoints));
          say('invite ready');
        } else if (line == 'verify') {
          core.connections.setVerified(f!.fingerprint, true);
          say('verified');
        } else if (line.startsWith('send ')) {
          core.connections.sendMessage(f!.fingerprint, line.substring(5));
          waiting[core.store.messages(f.fingerprint, limit: 1).single.id] = '';
          say('sent ${line.substring(5)}');
        } else if (line == 'quit') {
          t.cancel();
          done.complete();
        }
      }
    });
    await until(() => core.mapper.state.status.index > PortMapStatus.searching.index);
    say('up; port ${core.mapper.state.status.name}');
    await done.future;
    await core.shutdown();
    say('down');
  }, timeout: Timeout.none);
}

Future<void> until(bool Function() test) async {
  while (!test()) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
