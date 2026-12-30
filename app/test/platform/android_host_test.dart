import 'package:campus_p2p/platform/android_host.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('campusp2p/host');
  late List<MethodCall> calls;
  Object? reply;

  setUp(() {
    calls = [];
    reply = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> fromAndroid(String method) => messenger.handlePlatformMessage(
    channel.name,
    channel.codec.encodeMethodCall(MethodCall(method)),
    (_) {},
  );

  test('valid network info is parsed', () async {
    reply = {'address': '192.168.0.7', 'gateway': '192.168.0.1'};
    final info = await AndroidHost().networkInfo();
    expect(info!.localAddress.address, '192.168.0.7');
    expect(info.gateway.address, '192.168.0.1');
  });

  test('invalid network info becomes null', () async {
    const good = '192.168.0.1';
    final invalid = <Object?>[
      null,
      'text',
      [good, good],
      <String, Object?>{},
      {'address': good},
      {'address': good, 'gateway': null},
      {'address': good, 'gateway': 7},
      for (final bad in [
        '',
        'router.example',
        '192.168.0',
        '192.168.0.256',
        'fe80::1',
        '0.0.0.0',
        '127.0.0.1',
        '224.0.0.1',
        '255.255.255.255',
      ]) ...[
        {'address': bad, 'gateway': good},
        {'address': good, 'gateway': bad},
      ],
    ];
    final host = AndroidHost();
    for (final value in invalid) {
      reply = value;
      expect(await host.networkInfo(), isNull, reason: '$value');
    }
  });

  test('calls use the agreed names and arguments', () async {
    final host = AndroidHost();
    reply = true;
    expect(await host.startService(), isTrue);
    expect(await host.isIgnoringBattery(), isTrue);
    expect(await host.requestIgnoreBattery(), isTrue);
    expect(await host.isAutostartBlocked(), isTrue);
    expect(await host.openAutostart(), isTrue);
    expect(await host.requestNotifications(), isTrue);
    reply = null;
    await host.stopService();
    await host.setLanguage('en');
    expect(calls.last.arguments, 'en');
    await host.copySensitive('link');
    expect(calls.last.arguments, 'link');
    await host.setSecureScreen(true);
    expect(calls.map((c) => c.method), [
      'startService',
      'isIgnoringBattery',
      'requestIgnoreBattery',
      'autostartBlocked',
      'openAutostart',
      'requestNotifications',
      'stopService',
      'setLanguage',
      'copySensitive',
      'setSecureScreen',
    ]);
    expect(calls.last.arguments, true);
  });

  test('a missing answer counts as no', () async {
    final host = AndroidHost();
    expect(await host.startService(), isFalse);
    expect(await host.isIgnoringBattery(), isFalse);
    expect(await host.requestIgnoreBattery(), isFalse);
    expect(await host.requestNotifications(), isFalse);
  });

  test('events reach their own callback only', () async {
    final events = <String>[];
    AndroidHost()
      ..onNetworkChanged = (() => events.add('network'))
      ..onWake = (() => events.add('wake'))
      ..onStopRequested = (() => events.add('stop'));
    await fromAndroid('networkChanged');
    await fromAndroid('somethingElse');
    await fromAndroid('wake');
    await fromAndroid('stopRequested');
    expect(events, ['network', 'wake', 'stop']);
  });

  test('events without a callback are ignored', () async {
    AndroidHost();
    await fromAndroid('networkChanged');
    await fromAndroid('stopRequested');
  });
}
