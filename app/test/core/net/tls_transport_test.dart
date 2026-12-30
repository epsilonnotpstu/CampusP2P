import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/identity/cert_builder.dart';
import 'package:campus_p2p/core/identity/fingerprint.dart';
import 'package:campus_p2p/core/net/tls_transport.dart';
import 'package:campus_p2p/core/protocol/frame_codec.dart';
import 'package:flutter_test/flutter_test.dart';

final loopback = InternetAddress.loopbackIPv4;

class Peer {
  Peer([Duration preAuth = const Duration(seconds: 3)]) {
    transport = TlsTransport(
      identity: id,
      trustedCerts: () => trusted,
      preAuthTimeout: preAuth,
    );
    transport.friendLinks.listen(friendLinks.add);
    transport.pairingLinks.listen(pairingLinks.add);
    addTearDown(transport.close);
  }
  final id = DeviceCert.generate();
  final trusted = <Uint8List>[];
  final friendLinks = <FriendLink>[];
  final pairingLinks = <Link>[];
  late final TlsTransport transport;
  late final Endpoint endpoint;

  Future<void> listen() async =>
      endpoint = Endpoint('127.0.0.1', await transport.listen(address: loopback));
}

/// The kernel's number of the socket that listens on [port] of this machine.
String? listeningSocket(int port) {
  final local = ':${port.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  for (final line in File('/proc/net/tcp').readAsLinesSync().skip(1)) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f[1].endsWith(local) && f[3] == '0A') return f[9];
  }
  return null;
}

Future<void> until(bool Function() test, [int seconds = 3]) async {
  final clock = Stopwatch()..start();
  while (!test()) {
    if (clock.elapsed.inSeconds >= seconds) fail('condition not met in time');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// True if a dial ends without the server ever offering a link.
Future<bool> refused(Peer server, TlsTransport client) async {
  final before = server.friendLinks.length + server.pairingLinks.length;
  try {
    final link = await client.dial(server.endpoint, certDer: server.id.certDer);
    final frames = <Frame>[];
    link.frames.listen(frames.add, onError: (Object _) {});
    await link.done.timeout(const Duration(seconds: 3));
    if (frames.isNotEmpty) return false;
  } on TimeoutException {
    return false;
  } catch (_) {}
  return server.friendLinks.length + server.pairingLinks.length == before;
}

void main() {
  late Peer server, friend;
  setUp(() async {
    server = Peer();
    friend = Peer();
    server.trusted.add(friend.id.certDer);
    await server.listen();
  });

  test('friends exchange frames and both see the exact certificate', () async {
    final out = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    await until(() => server.friendLinks.isNotEmpty);
    final inn = server.friendLinks.single;
    expect(inn.peerCertDer, friend.id.certDer);
    expect(inn.peer, fingerprintOf(friend.id.certDer));
    expect(out.peerCertDer, server.id.certDer);
    expect((inn.outbound, out.outbound), (false, true));
    final got = inn.frames.first;
    out.frames.listen((_) {});
    final text = 'হ্যালো ' * 500;
    out.send(MessageFrame(id: 'a' * 32, text: text));
    expect((await got as MessageFrame).text, text);
  });

  test('many large frames arrive complete and in order', () async {
    final out = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    out.frames.listen((_) {});
    await until(() => server.friendLinks.isNotEmpty);
    final ids = <String>[];
    server.friendLinks.single.frames.listen((f) => ids.add((f as MessageFrame).id));
    final want = [for (var i = 0; i < 40; i++) i.toRadixString(16).padLeft(32, '0')];
    for (final id in want) {
      out.send(MessageFrame(id: id, text: 'x' * 16000));
    }
    await until(() => ids.length == want.length);
    expect(ids, want);
  });

  test('SEC-01 TLS 1.2 is refused, TLS 1.3 is not', () async {
    final dir = Directory.systemTemp.createTempSync('tls');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/c').writeAsStringSync(friend.id.certPem);
    File('${dir.path}/k').writeAsStringSync(friend.id.keyPem);
    Future<void> run(String version) async {
      final p = await Process.start('openssl', [
        's_client', '-connect', '127.0.0.1:${server.endpoint.port}', version, //
        '-cert', '${dir.path}/c', '-key', '${dir.path}/k',
      ]);
      unawaited(p.stdout.drain<void>());
      unawaited(p.stderr.drain<void>());
      await Future<void>.delayed(const Duration(milliseconds: 600));
      p.kill();
      await p.exitCode;
    }

    await run('-tls1_2');
    expect(server.friendLinks, isEmpty);
    await run('-tls1_3');
    expect(server.friendLinks, hasLength(1));
  });

  test('SEC-02 a client never accepts a different server certificate', () async {
    await expectLater(
      friend.transport.dial(server.endpoint, certDer: DeviceCert.generate().certDer),
      throwsA(anything),
    );
    await expectLater(
      friend.transport.dialPairing(server.endpoint, fingerprint: '0' * 64),
      throwsA(anything),
    );
    expect(server.friendLinks, isEmpty);
    expect(server.pairingLinks, isEmpty);
  });

  test('SEC-03 an unknown certificate is refused', () async {
    expect(await refused(server, Peer().transport), isTrue);
  });

  test('SEC-04 a certificate signed by a friend is refused', () async {
    // Same subject as the friend's issuer name so that the TLS layer accepts it.
    final ca = DeviceCert.generate(subject: 'ca');
    server.trusted.add(ca.certDer);
    final forged = TlsTransport(
      identity: DeviceCert.generate(issuer: (subject: 'ca', cert: ca)),
      trustedCerts: () => const [],
    );
    addTearDown(forged.close);
    expect(await refused(server, forged), isTrue);
  });

  test('SEC-05 without a certificate only the pairing stream sees the peer', () async {
    final (link, der) = await friend.transport
        .dialPairing(server.endpoint, fingerprint: fingerprintOf(server.id.certDer));
    expect(der, server.id.certDer);
    await until(() => server.pairingLinks.isNotEmpty);
    expect(server.friendLinks, isEmpty);
    await link.close();
  });

  test('SEC-06 no code can use the public roots or skip our own TLS setup', () {
    final forbidden = RegExp(r'SecurityContext\((?!withTrustedRoots: false\))|defaultContext|'
        r'withTrustedRoots: true|HttpClient|SecureSocket\.(connect|secure)\(|HttpOverrides');
    var contexts = 0;
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
      final code = f.readAsStringSync();
      contexts += 'SecurityContext(withTrustedRoots: false)'.allMatches(code).length;
      for (final m in forbidden.allMatches(code)) {
        // Our transport passes its own context to the raw socket.
        final own = f.path.endsWith('net/tls_transport.dart') && m[0]!.startsWith('SecureSocket');
        expect(own, isTrue, reason: '${f.path}: ${m[0]}');
      }
    }
    expect(contexts, greaterThanOrEqualTo(2));
  });

  test('SEC-07 validity covers any plausible clock', () {
    final text = String.fromCharCodes(server.id.certDer);
    expect(text, contains('700101000000Z'));
    expect(text, contains('491231000000Z'));
  });

  test('SEC-15 a removed friend cannot connect again', () async {
    server.trusted.clear();
    expect(await refused(server, friend.transport), isTrue);
  });

  test('SEC-18 a friend connects while 100 silent sockets are held open', () async {
    final silent = <Socket>[];
    addTearDown(() {
      for (final s in silent) {
        s.destroy();
      }
    });
    var closed = 0;
    for (var i = 0; i < 100; i++) {
      final s = await Socket.connect(loopback, server.endpoint.port);
      s.listen((_) {}, onError: (Object _) {}, onDone: () => closed++);
      silent.add(s);
    }
    final link = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    await until(() => server.friendLinks.isNotEmpty);
    await link.close();
    // The rest are cut off by the deadline, not left hanging.
    await until(() => closed == 100, 5);
  });

  test('SEC-18 sockets silent for long are pushed out first', () async {
    // Five peers have sent the start of a hello and are slow with the rest.
    // The other places are full of sockets that had time to speak but did not.
    final server = Peer(), friend = Peer();
    await server.listen();
    server.trusted.add(friend.id.certDer);
    final sockets = <Socket>[];
    var lost = 0;
    Future<Socket> open(void Function() onClosed) async {
      final s = await Socket.connect(loopback, server.endpoint.port);
      sockets.add(s);
      s.done.ignore();
      s.listen((_) {}, onError: (Object _) => onClosed(), onDone: onClosed);
      return s;
    }

    for (var i = 0; i < 5; i++) {
      final s = await open(() => lost++);
      s.add([0x16]);
      await s.flush();
    }
    var pushedOut = 0;
    for (var i = 5; i < Limits.preAuthPerAddress; i++) {
      await open(() => pushedOut++);
    }
    await Future<void>.delayed(const Duration(milliseconds: 700));
    const newcomers = Limits.preAuthPerAddress ~/ 2;
    for (var i = 0; i < newcomers; i++) {
      await open(() => pushedOut++);
    }
    await until(() => pushedOut >= newcomers);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(lost, 0);
    await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    await until(() => server.friendLinks.isNotEmpty);
    for (final s in sockets) {
      s.destroy();
    }
  });

  test('SEC-18 a friend about to speak is not pushed out by strangers who have', () async {
    final server = Peer();
    await server.listen();
    final sockets = <Socket>[];
    var lost = 0;
    Future<void> open({required bool speaks}) async {
      final s = await Socket.connect(loopback, server.endpoint.port);
      sockets.add(s);
      s.done.ignore();
      void onClosed() => speaks ? null : lost++;
      s.listen((_) {}, onError: (Object _) => onClosed(), onDone: onClosed);
      if (speaks) s.add([0x16]);
    }

    for (var i = 10; i < Limits.preAuthPerAddress; i++) {
      await open(speaks: true);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    for (var i = 0; i < 10; i++) {
      await open(speaks: false); // friends whose first byte is still on its way
    }
    for (var i = 0; i < 30; i++) {
      await open(speaks: true);
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    // By chance about two of them; all ten if silence alone were the reason.
    expect(lost, lessThan(8));
    for (final s in sockets) {
      s.destroy();
    }
  });

  test('SEC-18 a silent pairing connection is closed at the deadline', () async {
    final quick = Peer(const Duration(milliseconds: 500));
    await quick.listen();
    final (link, _) = await friend.transport
        .dialPairing(quick.endpoint, fingerprint: fingerprintOf(quick.id.certDer));
    link.frames.listen((_) {}, onError: (Object _) {});
    await until(() => quick.pairingLinks.isNotEmpty);
    quick.pairingLinks.single.frames.listen((_) {}, onError: (Object _) {});
    await link.done.timeout(const Duration(seconds: 2));
  });

  test('listening again takes a new socket on the same port and keeps the links', () async {
    final before = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    await until(() => server.friendLinks.isNotEmpty);
    final old = listeningSocket(server.endpoint.port);
    // Twice, as when Wi-Fi goes and comes back at once.
    await Future.wait([server.transport.relisten(), server.transport.relisten()]);
    expect(listeningSocket(server.endpoint.port), isNot(old));

    final after = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    after.frames.listen((_) {}, onError: (Object _) {});
    await until(() => server.friendLinks.length == 2);
    final got = server.friendLinks.first.frames.first;
    before.send(const PingFrame());
    expect(await got, isA<PingFrame>());
  });

  test('listening again waits for its port and stops when closed', () async {
    final port = server.endpoint.port;
    final again = server.transport.relisten();
    await server.transport.close();
    await again.then((_) {}, onError: (Object _) {});
    expect(listeningSocket(port), isNull);
  });

  test('SEC-19 a pairing peer cannot send more than 4 KB', () async {
    final (link, _) = await friend.transport
        .dialPairing(server.endpoint, fingerprint: fingerprintOf(server.id.certDer));
    link.frames.listen((_) {}, onError: (Object _) {});
    expect(
      () => link.send(MessageFrame(id: 'a' * 32, text: 'x' * 5000)),
      throwsA(isA<ProtocolException>()),
    );
  });

  test('garbage before TLS does not stop the listener', () async {
    for (var i = 0; i < 5; i++) {
      final s = await Socket.connect(loopback, server.endpoint.port);
      s.add(encodeFrame(const PingFrame()));
      s.listen((_) {}, onError: (Object _) {});
      await s.flush();
      s.destroy();
    }
    final link = await friend.transport.dial(server.endpoint, certDer: server.id.certDer);
    await until(() => server.friendLinks.isNotEmpty);
    await link.close();
  });
}
