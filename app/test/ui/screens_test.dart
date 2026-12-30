import 'dart:io';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/app/language.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/features/add_friend_page.dart';
import 'package:campus_p2p/features/chat_page.dart';
import 'package:campus_p2p/features/home_page.dart';
import 'package:campus_p2p/features/network_page.dart';
import 'package:campus_p2p/features/verify_page.dart';
import 'package:campus_p2p/platform/android_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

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

final _bangla = RegExp(r'[\u0980-\u09ff]');

/// Every text on screen, including hints and tooltips.
Iterable<String> _onScreen() sync* {
  for (final w in find.byType(RichText).evaluate()) {
    yield (w.widget as RichText).text.toPlainText();
  }
  for (final w in find.byType(Tooltip).evaluate()) {
    yield (w.widget as Tooltip).message ?? '';
  }
}

void main() {
  late AppCore a, b;
  late List<Directory> dirs;

  Future<AppCore> boot(String name) async {
    final dir = Directory.systemTemp.createTempSync('ui_$name');
    dirs.add(dir);
    final core = await AppCore.boot(directory: dir, secrets: _Secrets(), networkInfo: () async => null);
    core.manualEndpoint = Endpoint('127.0.0.1', core.listenPort);
    return core;
  }

  Future<void> start(WidgetTester tester) async {
    dirs = [];
    await tester.runAsync(() async {
      await _fonts();
      a = await boot('a');
      b = await boot('b');
    });
  }

  Future<void> stop(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await a.shutdown();
      await b.shutdown();
      for (final d in dirs) {
        d.deleteSync(recursive: true);
      }
    });
    appLanguage.value = AppLanguage.bn;
  }

  Future<void> wait(WidgetTester tester, bool Function() test) => tester.runAsync(() async {
        for (var i = 0; i < 300 && !test(); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(test(), isTrue);
      });

  Future<void> pair(WidgetTester tester) async {
    await tester.runAsync(() async {
      a.pairing.requests.first.then((r) => r.approve()).ignore();
      await b.pairing.join(a.pairing.createInvite(ttl: Limits.qrInviteTtl, endpoints: a.ownEndpoints));
    });
    await wait(tester, () => a.store.friend(b.self) != null);
  }

  Widget app(Widget page) => ValueListenableBuilder(
        valueListenable: appLanguage,
        builder: (_, language, _) => MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: Locale(language.name),
          supportedLocales: [for (final l in AppLanguage.values) Locale(l.name)],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff0a7a3c)),
            fontFamilyFallback: const ['Latin'],
          ),
          home: page,
        ),
      );

  Future<void> snap(WidgetTester tester, String name) async {
    expect(tester.takeException(), isNull);
    if (_shots != null) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$_shots/$name.png'));
    }
  }

  Future<void> show(WidgetTester tester, Widget page, String name) async {
    tester.view.physicalSize = const Size(360 * 2, 740 * 2);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox()); // no state left over from the last page
    await tester.pumpWidget(app(page));
    await tester.pump(const Duration(milliseconds: 300));
    await snap(tester, name);
    if (appLanguage.value == AppLanguage.en) {
      expect(_onScreen().where((t) => t.contains(_bangla) && !t.contains('Language')), isEmpty);
    }
  }

  for (final language in AppLanguage.values) {
    final en = language == AppLanguage.en;
    testWidgets('every screen in ${language.name}; an unverified chat has no input', (tester) async {
      await start(tester);
      a
        ..ownName = 'Rafi'
        ..language = language;
      b.ownName = en ? 'Tanvir' : 'তানভীর';
      final l = language.name;
      await show(tester, HomePage(core: a), '$l-1-home-empty');
      expect(find.text(en ? 'Add friend' : 'বন্ধু যোগ'), findsOneWidget);
      await show(tester, AddFriendPage(core: a), '$l-2-add');
      await show(tester, NetworkPage(core: a), '$l-3-network');
      await pair(tester);
      await show(tester, ChatPage(core: a, fingerprint: b.self), '$l-4-blocked');
      expect(find.byType(TextField), findsNothing);
      await show(tester, VerifyPage(core: a, fingerprint: b.self), '$l-5-verify');

      final hello = en ? 'Hi! Writing from the new app.' : 'কেমন আছিস? নতুন অ্যাপটা দিয়ে লিখছি।';
      await tester.runAsync(() async {
        a.connections.setVerified(b.self, true);
        b.connections.setVerified(a.self, true);
        a.connections.sendMessage(b.self, hello);
      });
      await wait(tester, () => b.store.messages(a.self).isNotEmpty);
      await tester.runAsync(() async => b.connections.sendMessage(a.self, 'السلام عليكم!'));
      await wait(tester, () => a.store.messages(b.self).length == 2);
      await show(tester, ChatPage(core: a, fingerprint: b.self), '$l-6-chat');
      expect(find.byType(TextField), findsOneWidget);
      final bubbles = tester.widgetList<SelectableText>(find.byType(SelectableText));
      expect({for (final t in bubbles) t.data: t.textDirection},
          {hello: TextDirection.ltr, 'السلام عليكم!': TextDirection.rtl});
      await show(tester, HomePage(core: a), '$l-7-home');
      await stop(tester);
    });
  }

  testWidgets('home names what blocks messages, opens the setting, then falls silent', (tester) async {
    await start(tester);
    a
      ..ownName = 'Rafi'
      ..language = AppLanguage.en;
    var blocked = true;
    final calls = <String>[];
    const channel = MethodChannel('campusp2p/host');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) { 'autostartBlocked' => blocked, _ => true };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await show(tester, HomePage(core: a, host: AndroidHost()), 'home-autostart');
    expect(find.textContaining('battery'), findsNothing);
    await tester.tap(find.text('No messages after the phone restarts'));
    expect(calls, contains('openAutostart'));
    blocked = false;
    for (final state in [
      AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused, //
      AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('No messages after the phone restarts'), findsNothing);
    await stop(tester);
  });

  testWidgets('one tap does not verify: the user must confirm having compared', (tester) async {
    await start(tester);
    a.ownName = 'Rafi';
    b.ownName = 'Tanvir';
    a.language = AppLanguage.en;
    await pair(tester);
    bool verified() => a.store.friend(b.self)!.verified;
    await show(tester, VerifyPage(core: a, fingerprint: b.self), 'verify-1');
    await tester.tap(find.text('All digits match'));
    await tester.pumpAndSettle();
    await snap(tester, 'verify-2-confirm');
    expect(verified(), isFalse);
    await tester.tap(find.text('No, not yet'));
    await tester.pumpAndSettle();
    expect(verified(), isFalse);
    await tester.tap(find.text('All digits match'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yes, all of them'));
    await tester.pumpAndSettle();
    expect(verified(), isTrue);
    await stop(tester);
  });

  testWidgets('the QR page keeps a sent link alive and never shows a dead code', (tester) async {
    await start(tester);
    a.ownName = 'Rafi';
    a.language = AppLanguage.en;
    final link = a.pairing.createInvite(ttl: Limits.linkInviteTtl, endpoints: a.ownEndpoints);
    await show(tester, AddFriendPage(core: a), 'qr-0');
    await tester.tap(find.text('Show my QR'));
    await tester.pumpAndSettle();
    expect(find.byType(QrImageView), findsOneWidget);
    // The network goes away; the code runs out.
    a.manualEndpoint = null;
    await tester.pump(Limits.qrInviteTtl);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() async => a.manualEndpoint = Endpoint('127.0.0.1', a.listenPort));
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(QrImageView), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    b.ownName = 'Tanvir';
    await tester.runAsync(() async {
      a.pairing.requests.first.then((r) => r.approve()).ignore();
      await b.pairing.join(link);
    });
    await wait(tester, () => a.store.friend(b.self) != null);
    await stop(tester);
  });

  testWidgets('first run asks for a language and a usable name; the choice is kept', (tester) async {
    await start(tester);
    await show(tester, HomePage(core: a), 'first-1');
    expect(find.text('তোমার নাম'), findsOneWidget);
    await tester.tap(find.text('English'));
    await tester.pumpAndSettle();
    expect(find.text('Your name'), findsOneWidget);
    expect(a.language, AppLanguage.en);

    // Too long for the other side, although it looks shorter.
    await tester.enterText(find.byType(TextField), 'ক্ষি' * 17);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.textContaining('too long'), findsOneWidget);
    await snap(tester, 'first-2-too-long');
    expect(a.ownName, isNull);

    const name = 'মোহাম্মদ আব্দুল্লাহ আল মামুন চৌধুরী';
    await tester.enterText(find.byType(TextField), '  $name ');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(a.ownName, name);
    expect(find.byType(AlertDialog), findsNothing);

    // The menu switches the page that is already open.
    await tester.tap(find.byIcon(Icons.translate));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(CheckedPopupMenuItem<AppLanguage>).first);
    await tester.pumpAndSettle();
    expect(find.text('বন্ধু যোগ'), findsOneWidget);
    expect(a.language, AppLanguage.bn);
    await stop(tester);
  });

  testWidgets('Enter sends, but not while a word is being composed', (tester) async {
    await start(tester);
    a.ownName = 'Rafi';
    b.ownName = 'Tanvir';
    await pair(tester);
    await tester.runAsync(() async => a.connections.setVerified(b.self, true));
    await show(tester, ChatPage(core: a, fingerprint: b.self), 'compose');
    List<String> sent() => [for (final m in a.store.messages(b.self)) m.text];

    await tester.showKeyboard(find.byType(TextField));
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'ami আমি',
      selection: TextSelection.collapsed(offset: 7),
      composing: TextRange(start: 4, end: 7),
    ));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent(), isEmpty);

    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: 'ami আমি',
      selection: TextSelection.collapsed(offset: 7),
    ));
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(sent(), isEmpty);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent(), ['ami আমি']);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    await stop(tester);
  });
}
