import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:campus_p2p/app/app_core.dart';
import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/safety_number.dart';
import 'package:flutter_test/flutter_test.dart';

import '../core/net/tls_transport_test.dart' show listeningSocket;

class MemorySecrets implements SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

/// Forwards TCP and keeps a copy of every byte, like someone on the network.
class Eavesdropper {
  final seen = BytesBuilder();
  final _sockets = <Socket>[];
  late ServerSocket _server;
  int target = 0;

  Future<Endpoint> start() async {
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((a) async {
      _sockets.add(a);
      try {
        final b = await Socket.connect(InternetAddress.loopbackIPv4, target);
        _sockets.add(b);
        void pipe(Socket from, Socket to) => from.listen((d) {
              seen.add(d);
              to.add(d);
            }, onDone: to.destroy, onError: (Object _) => to.destroy());
        pipe(a, b);
        pipe(b, a);
        unawaited(a.done.catchError((Object _) {}));
        unawaited(b.done.catchError((Object _) {}));
      } catch (_) {
        a.destroy();
      }
    });
    return Endpoint('127.0.0.1', _server.port);
  }

  void cutAll() {
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    cutAll();
    await _server.close();
  }
}

class Device {
  Device(this.name);
  final String name;
  final secrets = MemorySecrets();
  final wire = Eavesdropper();
  late final Directory dir = Directory.systemTemp.createTempSync('campus_$name');
  late AppCore core;

  Future<void> boot() async {
    core = await AppCore.boot(
      directory: dir,
      secrets: secrets,
      networkInfo: () async => null,
    );
    wire.target = core.listenPort;
  }

  List<String> texts(Device from) => [
        for (final m in core.store.messages(from.core.self, limit: 1000))
          if (!m.outgoing) m.text,
      ];
}

Future<void> until(bool Function() test, String what, [int seconds = 20]) async {
  final clock = Stopwatch()..start();
  while (!test()) {
    if (clock.elapsed.inSeconds >= seconds) fail('timed out waiting until $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late Device a, b;

  setUp(() async {
    a = Device('a');
    b = Device('b');
    for (final d in [a, b]) {
      await d.boot();
      d.core.ownName = 'নাম-${d.name}';
      d.core.manualEndpoint = await d.wire.start();
    }
  });
  tearDown(() async {
    for (final d in [a, b]) {
      await d.core.shutdown();
      await d.wire.close();
      d.dir.deleteSync(recursive: true);
    }
  });

  Future<void> pair() async {
    a.core.pairing.requests.first.then((r) => r.approve()).ignore();
    final invite = a.core.pairing
        .createInvite(ttl: Limits.linkInviteTtl, endpoints: a.core.ownEndpoints);
    final friend = await b.core.pairing.join(invite);
    expect(friend.fingerprint, a.core.self);
    expect(friend.verified, isFalse);
    await until(() => a.core.store.friend(b.core.self) != null, 'the inviter saved the joiner');
    b.core.connections.setOwnEndpoints(b.core.ownEndpoints);
    await until(
      () => a.core.connections.isOnline(b.core.self) && b.core.connections.isOnline(a.core.self),
      'both are online',
    );
  }

  test('after a change of Wi-Fi the port is opened anew and friends get in', () async {
    await pair();
    final port = a.core.listenPort, old = listeningSocket(port);
    expect(old, isNotNull);
    a.core.networkChanged();
    await until(() => ![null, old].contains(listeningSocket(port)), 'a new socket listens');
    // Only b can dial: a does not know where b is.
    a.core.store.setEndpoints(b.core.self, [Endpoint('127.0.0.1', 1)]);
    a.wire.cutAll();
    b.wire.cutAll();
    await until(() => !b.core.connections.isOnline(a.core.self), 'the link is gone');
    b.core.resumed();
    await until(() => b.core.connections.isOnline(a.core.self), 'b came in through the new socket');
  });

  test('pair, verify, chat; an eavesdropper reads nothing; restarts lose nothing', () async {
    await pair();

    // SEC-13: nothing can be sent before the numbers are confirmed.
    expect(() => a.core.connections.sendMessage(b.core.self, 'x'), throwsA(isA<NotVerifiedException>()));
    expect(safetyNumber(a.core.self, b.core.self), safetyNumber(b.core.self, a.core.self));

    // Only one side has confirmed: the message waits and is not delivered.
    a.core.connections.setVerified(b.core.self, true);
    a.core.connections.sendMessage(b.core.self, 'গোপন-মেসেজ-0');
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(b.core.store.messages(a.core.self), isEmpty);
    expect(a.core.store.pending(b.core.self), hasLength(1));

    b.core.connections.setVerified(a.core.self, true);
    await until(() => b.texts(a).length == 1, 'the waiting message arrived');

    // 100 messages each way, with the network cut in the middle.
    for (var i = 1; i <= 50; i++) {
      a.core.connections.sendMessage(b.core.self, 'গোপন-মেসেজ-$i');
      b.core.connections.sendMessage(a.core.self, 'secret-reply-$i');
      if (i == 25) {
        a.wire.cutAll();
        b.wire.cutAll();
      }
      if (i % 5 == 0) await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // Restart one side completely while messages may still be waiting.
    await b.core.shutdown();
    for (var i = 51; i <= 100; i++) {
      a.core.connections.sendMessage(b.core.self, 'গোপন-মেসেজ-$i');
    }
    await b.boot();
    for (var i = 51; i <= 100; i++) {
      b.core.connections.sendMessage(a.core.self, 'secret-reply-$i');
    }
    await until(() => b.texts(a).length >= 101 && a.texts(b).length >= 100, 'all messages arrived', 40);
    await until(
      () => a.core.store.pending(b.core.self).isEmpty && b.core.store.pending(a.core.self).isEmpty,
      'everything is acknowledged',
    );
    expect(b.texts(a), [for (var i = 0; i <= 100; i++) 'গোপন-মেসেজ-$i']);
    expect(a.texts(b), [for (var i = 1; i <= 100; i++) 'secret-reply-$i']);

    final wire = latin1.decode(a.wire.seen.toBytes() + b.wire.seen.toBytes());
    expect(wire.length, greaterThan(10000));
    for (final secret in ['গোপন', 'secret-reply', 'নাম-a', 'নাম-b', 'welcome', '"message"', 'pairRequest']) {
      expect(wire.contains(latin1.decode(utf8.encode(secret))), isFalse, reason: secret);
    }
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('messages in any language arrive unchanged and survive a restart', () async {
    const texts = [
      'আজ রাতে খেলা আছে? ক্ষণিক, স্বাস্থ্য, র‌্যাব, অপরাহ্ণ, ৳১২৩', // conjuncts, a ZWNJ
      'য় \u09df | ড় \u09dc | কো ক\u09cb', // the same letters in two encodings
      'Meet at 8 pm, okay? Café naïve',
      'kemon achis? ভালো তো? all good 👍🏽', // mixed
      'السلام عليكم، كيف حالك؟',
      'کیا حال ہے؟ میں ٹھیک ہوں۔',
      'שלום לך',
      'क्या हाल है? मैं ठीक हूँ।',
      'வணக்கம், எப்படி இருக்கிறாய்?',
      'မင်္ဂလာပါ',
      '𑄌𑄋𑄴𑄟𑄳𑄦 𑄇𑄮𑄌𑄴', // Chakma, outside the first 65536 characters
      'ꯃꯩꯇꯩꯂꯣꯟ',
      'ᱥᱟᱱᱛᱟᱲᱤ',
      '你好，今天有空吗？𠮷',
      'こんにちは、元気？',
      '안녕하세요 잘 지내?',
      'สวัสดีครับ',
      'Привет, как дела?',
      'Γειά σου, τι κάνεις;',
      'ሰላም፣ እንዴት ነህ?',
      '👨‍👩‍👧‍👦 🇧🇩 ❤️ 🧑🏿‍💻',
      'e\u0301 é 1\ufe0f\u20e3',
      'line one\nদ্বিতীয় লাইন\n\tthird "quoted" \\ {"t":"x"}',
    ];
    a.core.ownName = 'মোহাম্মদ আব্দুল্লাহ আল মামুন চৌধুরী';
    b.core.ownName = 'محمد 李雷 Zoë 😀';
    await pair();
    expect(a.core.store.friend(b.core.self)!.name, b.core.ownName);
    expect(b.core.store.friend(a.core.self)!.name, a.core.ownName);
    a.core.connections.setVerified(b.core.self, true);
    b.core.connections.setVerified(a.core.self, true);
    for (final text in texts) {
      a.core.connections.sendMessage(b.core.self, text);
      b.core.connections.sendMessage(a.core.self, text);
    }
    await until(
      () => b.texts(a).length >= texts.length && a.texts(b).length >= texts.length,
      'all messages arrived',
    );
    await b.core.shutdown();
    await b.boot();
    expect(a.texts(b), texts);
    expect(b.texts(a), texts);

    // The longest Bangla text, three bytes a letter.
    final longest = 'ক' * (Limits.maxTextBytes ~/ 3);
    a.core.connections.sendMessage(b.core.self, longest);
    await until(() => b.texts(a).length > texts.length, 'the longest message arrived');
    expect(b.texts(a).last, longest);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test('a declined joiner is saved on neither side', () async {
    a.core.pairing.requests.first.then((r) => r.decline()).ignore();
    final invite = a.core.pairing
        .createInvite(ttl: Limits.linkInviteTtl, endpoints: a.core.ownEndpoints);
    await expectLater(b.core.pairing.join(invite), throwsA(isA<JoinException>()));
    expect(a.core.store.friends(), isEmpty);
    expect(b.core.store.friends(), isEmpty);
  });

  test('a removed friend is cut off and stays out', () async {
    await pair();
    await a.core.connections.removeFriend(b.core.self);
    await until(() => !b.core.connections.isOnline(a.core.self), 'the removed friend is offline');
    b.core.connections.setOwnEndpoints(b.core.ownEndpoints); // make it dial again
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(b.core.connections.isOnline(a.core.self), isFalse);
    expect(a.core.store.friends(), isEmpty);
  });
}
