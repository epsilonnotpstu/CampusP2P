import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/features/add_friend_page.dart';
import 'package:campus_p2p/features/chat_page.dart';
import 'package:campus_p2p/features/home_page.dart';
import 'package:campus_p2p/features/network_page.dart';
import 'package:campus_p2p/features/verify_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Secrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

/// Set SCREENSHOTS to a directory to also save each screen as an image.
final _shots = Platform.environment['SCREENSHOTS'];

Future<void> _fonts() async {
  final sdk = Platform.environment['FLUTTER_ROOT'];
  for (final (family, path) in [
    ('Roboto', Platform.environment['BANGLA_FONT'] ?? ''),
    ('Latin', Platform.environment['LATIN_FONT'] ?? ''),
    ('monospace', Platform.environment['LATIN_FONT'] ?? ''),
    ('MaterialIcons', '$sdk/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf'),
  ]) {
    final file = File(path);
    if (!file.existsSync()) continue;
    await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(file.readAsBytesSync())))).load();
  }
}

void main() {
  late AppCore a, b;
  late List<Directory> dirs;

  Future<AppCore> boot(String name) async {
    final dir = Directory.systemTemp.createTempSync('ui_$name');
    dirs.add(dir);
    final core = await AppCore.boot(directory: dir, secrets: _Secrets(), networkInfo: () async => null);
    core.ownName = name;
    core.manualEndpoint = Endpoint('127.0.0.1', core.listenPort);
    return core;
  }

  Future<void> show(WidgetTester tester, Widget page, String name) async {
    tester.view.physicalSize = const Size(412 * 2, 780 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff0a7a3c)),
        fontFamilyFallback: const ['Latin'],
      ),
      home: page,
    ));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    if (_shots != null) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
    }
  }

  testWidgets('every screen renders, and an unverified chat has no input', (tester) async {
    dirs = [];
    await tester.runAsync(() async {
      await _fonts();
      a = await boot('রাফি');
      b = await boot('তানভীর');
    });
    await show(tester, HomePage(core: a), '1-home-empty');
    await show(tester, AddFriendPage(core: a), '2-add');
    await show(tester, NetworkPage(core: a), '3-network');

    await tester.runAsync(() async {
      a.pairing.requests.first.then((r) => r.approve()).ignore();
      await b.pairing.join(a.pairing.createInvite(ttl: Limits.qrInviteTtl, endpoints: a.ownEndpoints));
      for (var i = 0; i < 200 && a.store.friend(b.self) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await show(tester, ChatPage(core: a, fingerprint: b.self), '4-blocked');
    expect(find.byType(TextField), findsNothing);
    await show(tester, VerifyPage(core: a, fingerprint: b.self), '5-verify');

    await tester.runAsync(() async {
      a.connections.setVerified(b.self, true);
      b.connections.setVerified(a.self, true);
      a.connections.sendMessage(b.self, 'কেমন আছিস? নতুন অ্যাপটা দিয়ে লিখছি।');
      for (var i = 0; i < 300 && b.store.messages(a.self).isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      b.connections.sendMessage(a.self, 'ভালো! ইন্টারনেট ছাড়াই আসছে 😀');
      for (var i = 0; i < 300 && a.store.messages(b.self).length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await show(tester, ChatPage(core: a, fingerprint: b.self), '6-chat');
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('ভালো! ইন্টারনেট ছাড়াই আসছে 😀'), findsOneWidget);
    await show(tester, HomePage(core: a), '7-home');

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await a.shutdown();
      await b.shutdown();
      for (final d in dirs) {
        d.deleteSync(recursive: true);
      }
    });
  });
}
