import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:campus_p2p/core/api.dart';
import 'package:campus_p2p/core/net/upnp_client.dart';
import 'package:campus_p2p/core/net/upnp_port_mapper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

// Linux answers on all of 127.0.0.0/8, so every role gets its own address.
final gateway = InternetAddress('127.0.0.1');
final attacker = InternetAddress('127.0.0.2');
final phone = InternetAddress('127.0.0.3');
final phoneMoved = InternetAddress('127.0.0.4');
const appPort = 45678;
const wanIp1 = 'urn:schemas-upnp-org:service:WANIPConnection:1';

/// A permissive router: it lets anyone overwrite or delete any mapping, so
/// only the client's own checks protect other people's entries.
class FakeIgd {
  FakeIgd._(this.udp, this.http);

  static Future<FakeIgd> start(
    InternetAddress address, {
    int ssdpPort = 0,
    int httpPort = 0,
  }) async {
    final igd = FakeIgd._(
      await RawDatagramSocket.bind(address, ssdpPort),
      await HttpServer.bind(address, httpPort),
    );
    igd.location = 'http://${address.address}:${igd.http.port}/desc.xml';
    igd.udp.listen((event) {
      final d = event == RawSocketEvent.read ? igd.udp.receive() : null;
      if (d == null) return;
      igd.searches.add(utf8.decode(d.data));
      igd.searcher = (d.address, d.port);
      if (igd.answersSearch) igd.reply();
    });
    igd.http.listen((r) => igd._serve(r).catchError((Object _) {}));
    addTearDown(() async {
      igd.udp.close();
      await igd.http.close(force: true);
    });
    return igd;
  }

  final RawDatagramSocket udp;
  final HttpServer http;
  final searches = <String>[];
  final requests = <String>[];
  final soapArgs = <Map<String, String>>[];
  final mappings = <String, Map<String, String>>{};
  late String location;
  (InternetAddress, int)? searcher;
  bool answersSearch = true;
  bool sawInjectedHeader = false;
  String externalIp = '10.20.30.40';
  String controlUrl = '/ctl';
  String serviceType = wanIp1;
  String? leaseReadBack;
  String? description;
  Future<void> Function(HttpRequest)? onDescription;
  int? Function(String action, Map<String, String> args)? fault;
  Future<void> Function(String action)? afterAction;

  int count(String request) => requests.where((r) => r == request).length;

  void reply() {
    final (address, port) = searcher!;
    udp.send(
      utf8.encode('HTTP/1.1 200 OK\r\nST: upnp:rootdevice\r\nLocation: $location\r\n\r\n'),
      address,
      port,
    );
  }

  void addForeign(int port, {String client = '127.0.0.9', int internalPort = appPort}) {
    mappings['TCP:$port'] = {
      'NewInternalClient': client,
      'NewInternalPort': '$internalPort',
      'NewPortMappingDescription': 'someone else',
      'NewLeaseDuration': '0',
    };
  }

  String get validDescription => '<?xml version="1.0"?>'
      '<root xmlns="urn:schemas-upnp-org:device-1-0"><device><deviceList><device>'
      '<deviceList><device><serviceList><service>'
      '<serviceType>$serviceType</serviceType><controlURL>$controlUrl</controlURL>'
      '</service></serviceList></device></deviceList>'
      '</device></deviceList></device></root>';

  Future<void> _serve(HttpRequest r) async {
    if (r.headers.value('x-evil') != null) sawInjectedHeader = true;
    if (r.method == 'GET') {
      requests.add('GET ${r.uri.path}');
      if (r.uri.path == '/desc.xml' && onDescription != null) return onDescription!(r);
      r.response.write(description ?? validDescription);
      return r.response.close();
    }
    if (r.uri.path == '/dead') {
      r.response.statusCode = 404;
      return r.response.close();
    }
    final doc = XmlDocument.parse(await utf8.decodeStream(r));
    final header = r.headers.value('soapaction')!.replaceAll('"', '').split('#');
    final action = header.last;
    final call = doc.descendants
        .whereType<XmlElement>()
        .singleWhere((e) => e.name.local == action);
    final args = {for (final e in call.childElements) e.name.local: e.innerText};
    requests.add(action);
    soapArgs.add(args);

    var code = header.first == serviceType ? fault?.call(action, args) : 401;
    final key = '${args['NewProtocol']}:${args['NewExternalPort']}';
    var out = <String, String>{};
    if (code == null) {
      switch (action) {
        case 'GetExternalIPAddress':
          out = {'NewExternalIPAddress': externalIp};
        case 'GetSpecificPortMappingEntry':
          final m = mappings[key];
          if (m == null) {
            code = 501;
          } else {
            out = {...m, 'NewLeaseDuration': leaseReadBack ?? m['NewLeaseDuration']!};
          }
        case 'AddPortMapping':
          mappings[key] = args;
        case 'DeletePortMapping':
          mappings.remove(key);
      }
    }
    await afterAction?.call(action);
    final body = code == null
        ? '<u:${action}Response xmlns:u="$serviceType">'
            '${out.entries.map((e) => '<${e.key}>${e.value}</${e.key}>').join()}'
            '</u:${action}Response>'
        : '<s:Fault><detail><UPnPError><errorCode>$code</errorCode></UPnPError></detail></s:Fault>';
    r.response
      ..statusCode = code == null ? 200 : 500
      ..write('<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">'
          '<s:Body>$body</s:Body></s:Envelope>');
    await r.response.close();
  }
}

/// Hands out the given external ports in order, then repeats the last one.
class FixedPorts implements Random {
  FixedPorts(this.ports);
  final List<int> ports;
  int _next = 0;
  @override
  int nextInt(int max) => ports[min(_next++, ports.length - 1)] - 20000;
  @override
  bool nextBool() => throw UnimplementedError();
  @override
  double nextDouble() => throw UnimplementedError();
}

Future<void> waitFor(bool Function() condition, {String? reason}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsedMilliseconds > 3000) fail('timed out: ${reason ?? 'condition'}');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late FakeIgd igd;
  late NetworkInfo? network;
  late List<PortMapState> log;

  UpnpPortMapper build({
    InternetAddress? target,
    List<int> ports = const [30001, 30002, 30003],
    Duration search = const Duration(milliseconds: 150),
    Duration exchange = const Duration(milliseconds: 1000),
    Duration renew = const Duration(minutes: 30),
    Duration retry = const Duration(minutes: 5),
    NetworkInfoProvider? provider,
    Duration Function()? clock,
  }) {
    final mapper = UpnpPortMapper(
      clock: clock,
      networkInfo: provider ?? () async => network,
      ssdpTarget: target ?? gateway,
      ssdpPort: igd.udp.port,
      random: FixedPorts(ports),
      searchTime: search,
      exchangeTime: exchange,
      renewAfter: renew,
      retryMin: retry,
      retryMax: retry * 4,
    );
    log = [];
    mapper.states.listen(log.add);
    // Bounded, so that a broken deadline fails a test instead of hanging the run.
    addTearDown(() => mapper.stop().timeout(const Duration(seconds: 3)));
    return mapper;
  }

  List<PortMapStatus> statuses() => [for (final s in log) s.status];

  setUp(() async {
    igd = await FakeIgd.start(gateway);
    network = NetworkInfo(localAddress: phone, gateway: gateway);
  });

  group('mapping', () {
    test('maps, reads back, reports both endpoints, and stop removes it', () async {
      final mapper = build();
      expect(mapper.state.status, PortMapStatus.off);
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.mapped);
      expect(mapper.state.external, Endpoint('10.20.30.40', 30001));
      expect(mapper.state.local, Endpoint(phone.address, appPort));
      expect(igd.mappings['TCP:30001'], {
        'NewRemoteHost': '',
        'NewExternalPort': '30001',
        'NewProtocol': 'TCP',
        'NewInternalPort': '$appPort',
        'NewInternalClient': phone.address,
        'NewEnabled': '1',
        'NewPortMappingDescription': 'CampusP2P',
        'NewLeaseDuration': '3600',
      });
      await mapper.stop();
      expect(igd.mappings, isEmpty);
      expect(mapper.state.status, PortMapStatus.off);
      await pumpEventQueue();
      expect(statuses(), [PortMapStatus.searching, PortMapStatus.mapped, PortMapStatus.off]);
      expect(log.first.local, isNotNull);
    });

    test('asks for all three search targets, by multicast target and unicast', () async {
      final other = await FakeIgd.start(attacker, ssdpPort: igd.udp.port);
      other.answersSearch = false;
      igd.answersSearch = false;
      await build(target: attacker).start(appPort);
      for (final heard in [igd.searches, other.searches]) {
        for (final st in [
          'urn:schemas-upnp-org:device:InternetGatewayDevice:1',
          'urn:schemas-upnp-org:device:InternetGatewayDevice:2',
          wanIp1,
        ]) {
          expect(heard.where((s) => s.contains('ST: $st\r\n')), isNotEmpty);
        }
      }
    });

    for (final type in ['WANIPConnection:2', 'WANPPPConnection:1']) {
      test('supports $type', () async {
        igd.serviceType = 'urn:schemas-upnp-org:service:$type';
        final mapper = build();
        await mapper.start(appPort);
        expect(mapper.state.status, PortMapStatus.mapped);
      });
    }

    test('a dead WAN service does not hide a working one', () async {
      igd.description = igd.validDescription.replaceFirst(
          '<serviceList>',
          '<serviceList><service><serviceType>$wanIp1</serviceType>'
              '<controlURL>/dead</controlURL></service>');
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.mapped);
    });

    test('error 714 also means free', () async {
      igd.fault = (action, args) => action == 'GetSpecificPortMappingEntry' &&
              !igd.mappings.containsKey('TCP:${args['NewExternalPort']}')
          ? 714
          : null;
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.mapped);
    });

    test('any other lookup error is refused without adding', () async {
      igd.fault = (action, _) => action == 'GetSpecificPortMappingEntry' ? 606 : null;
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.refused);
      expect(igd.count('AddPortMapping'), 0);
    });

    test('725 is refused and never becomes a permanent mapping', () async {
      igd.fault = (action, _) => action == 'AddPortMapping' ? 725 : null;
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.refused);
      expect(mapper.state.external, isNull);
      expect(mapper.state.local, isNotNull);
      expect(igd.count('AddPortMapping'), 1);
      expect(igd.soapArgs.where((a) => a['NewLeaseDuration'] == '0'), isEmpty);
    });

    test('a router that silently ignores the lease is refused and cleaned up', () async {
      igd.leaseReadBack = '0';
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.refused);
      expect(igd.mappings, isEmpty);
    });

    test('718 tries another port', () async {
      igd.fault = (action, args) =>
          action == 'AddPortMapping' && args['NewExternalPort'] == '30001' ? 718 : null;
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.external, Endpoint('10.20.30.40', 30002));
    });

    test('718 gives up after eight ports', () async {
      igd.fault = (action, _) => action == 'AddPortMapping' ? 718 : null;
      final mapper = build(ports: [for (var i = 0; i < 20; i++) 30001 + i]);
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.refused);
      expect(igd.count('AddPortMapping'), 8);
    });

    test('an entry that reads back as someone else is not reported or deleted', () async {
      igd.afterAction = (action) async {
        if (action == 'AddPortMapping') igd.addForeign(30001);
      };
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.refused);
      await mapper.stop();
      expect(igd.mappings['TCP:30001']!['NewInternalClient'], '127.0.0.9');
    });

    for (final ip in ['0.0.0.0', '', 'router.example', '255.255.255.255', '1.2.3.4&lt;x&gt;']) {
      test('external address "$ip" is refused before mapping', () async {
        igd.externalIp = ip;
        final mapper = build();
        await mapper.start(appPort);
        expect(mapper.state.status, PortMapStatus.refused);
        expect(igd.count('AddPortMapping'), 0);
      });
    }

    test('random ports stay inside 20000-59999', () async {
      for (final edge in [0, 39999]) {
        final mapper = UpnpPortMapper(
          networkInfo: () async => network,
          ssdpTarget: gateway,
          ssdpPort: igd.udp.port,
          random: _Edge(edge),
        );
        await mapper.start(appPort);
        expect(mapper.state.external!.port, 20000 + edge);
        await mapper.stop();
      }
    });
  });

  group('SEC-29', () {
    Future<void> expectNoUpnp({InternetAddress? target}) async {
      final mapper = build(target: target);
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.noUpnp);
      expect(mapper.state.external, isNull);
      expect(igd.mappings, isEmpty);
    }

    test('a reply from another source address is ignored', () async {
      final rogue = await FakeIgd.start(attacker, ssdpPort: igd.udp.port);
      // The location itself is valid, so only the source check can stop it.
      rogue.location = igd.location;
      igd.answersSearch = false;
      await expectNoUpnp(target: attacker);
      expect(rogue.searches, isNotEmpty);
      expect(igd.requests, isEmpty);
    });

    test('a LOCATION on another host is never contacted', () async {
      // Same port on both, so a client that only ignores the host still maps.
      final rogue = await FakeIgd.start(attacker, httpPort: igd.http.port);
      igd.location = rogue.location;
      await expectNoUpnp();
      expect(rogue.requests, isEmpty);
    });

    test('a LOCATION with userinfo, a host name or another scheme is refused', () async {
      final port = igd.http.port;
      for (final bad in [
        'http://user@127.0.0.1:$port/desc.xml',
        'http://localhost:$port/desc.xml',
        'https://127.0.0.1:$port/desc.xml',
        'ftp://127.0.0.1:$port/desc.xml',
        '//127.0.0.1:$port/desc.xml',
        'http://127.0.0.1:99999/desc.xml',
        '::::',
      ]) {
        igd.location = bad;
        await expectNoUpnp();
      }
      expect(igd.requests, isEmpty);
    });

    test('a bad reply does not hide a later good one', () async {
      final good = igd.location;
      igd.answersSearch = false;
      final mapper = build();
      final started = mapper.start(appPort);
      await waitFor(() => igd.searcher != null);
      igd.udp.send([0xff, 0x00, 0x0a], igd.searcher!.$1, igd.searcher!.$2);
      igd.location = 'http://127.0.0.2:1/desc.xml';
      igd.reply();
      igd.location = good;
      igd.reply();
      await started;
      expect(mapper.state.status, PortMapStatus.mapped);
    });

    test('a redirect is not followed', () async {
      igd.onDescription = (r) async {
        r.response
          ..statusCode = 302
          ..headers.set('location', '/real.xml')
          ..write(igd.validDescription);
        await r.response.close();
      };
      await expectNoUpnp();
      expect(igd.requests, ['GET /desc.xml']);
    });

    for (final chunked in [false, true]) {
      test('an oversized description is refused (chunked: $chunked)', () async {
        Future<void> serve(HttpRequest r, int padding) async {
          final body = '${igd.validDescription}<!--${'x' * padding}-->';
          if (!chunked) r.response.contentLength = body.length;
          r.response.write(body);
          await r.response.close();
        }

        igd.onDescription = (r) => serve(r, 64 * 1024);
        await expectNoUpnp();
        igd.onDescription = (r) => serve(r, 60 * 1024);
        final mapper = build();
        await mapper.start(appPort);
        expect(mapper.state.status, PortMapStatus.mapped, reason: 'just below the limit');
      });
    }

    test('an endless description is cut off by size, not by time', () async {
      final server = await ServerSocket.bind(gateway, 0);
      addTearDown(server.close);
      final closed = Completer<void>();
      server.listen((s) {
        s.done.ignore();
        s.write('HTTP/1.1 200 OK\r\n\r\n');
        final timer = Timer.periodic(
            const Duration(milliseconds: 1), (_) => s.add(List.filled(8192, 0x20)));
        s.listen((_) {}, onError: (Object _) {}, onDone: () {
          timer.cancel();
          s.destroy();
          if (!closed.isCompleted) closed.complete();
        });
      });
      igd.location = 'http://127.0.0.1:${server.port}/desc.xml';
      final mapper = build(exchange: const Duration(seconds: 30));
      await mapper.start(appPort).timeout(const Duration(seconds: 5));
      expect(mapper.state.status, PortMapStatus.noUpnp);
      await closed.future.timeout(const Duration(seconds: 2));
    });

    test('a silent web server is disconnected at the deadline', () async {
      final server = await ServerSocket.bind(gateway, 0);
      addTearDown(server.close);
      final closed = Completer<void>();
      server.listen((s) {
        s.done.ignore();
        s.listen((_) {}, onError: (Object _) {}, onDone: () {
          s.destroy();
          closed.complete();
        });
      });
      igd.location = 'http://127.0.0.1:${server.port}/desc.xml';
      final mapper = build(exchange: const Duration(milliseconds: 100));
      await mapper.start(appPort).timeout(const Duration(seconds: 3));
      expect(mapper.state.status, PortMapStatus.noUpnp);
      await closed.future.timeout(const Duration(seconds: 2));
    });

    for (final prolog in [
      '<!DOCTYPE root>',
      '<!DOCTYPE root [<!ENTITY a "b">]>',
      // In comments, so that the XML parser itself has no objection.
      '<!-- <!doctype root> -->',
      '<!-- <!EnTiTy a "b"> -->',
    ]) {
      test('a description containing $prolog is refused', () async {
        igd.description =
            igd.validDescription.replaceFirst('<root', '$prolog<root');
        await expectNoUpnp();
        expect(igd.requests, ['GET /desc.xml']);
      });
    }

    test('a DOCTYPE in a SOAP answer is refused', () async {
      igd.externalIp = '10.20.30.40<!--<!DOCTYPE x>-->';
      await expectNoUpnp();
    });

    test('malformed and deeply nested XML fail closed', () async {
      for (final body in ['', '<root>', 'not xml', '<a>' * 20000, '${'<a>' * 9000}${'</a>' * 9000}']) {
        igd.description = body;
        await expectNoUpnp();
      }
    });

    test('a controlURL on another host is never contacted', () async {
      final rogue = await FakeIgd.start(attacker, httpPort: igd.http.port);
      for (final url in [
        'http://127.0.0.2:${rogue.http.port}/ctl',
        '//127.0.0.2:${rogue.http.port}/ctl',
      ]) {
        igd.controlUrl = url;
        await expectNoUpnp();
      }
      igd
        ..controlUrl = 'ctl'
        ..description = igd.validDescription.replaceFirst(
            '<device>', '<URLBase>http://127.0.0.2:${rogue.http.port}/</URLBase><device>');
      await expectNoUpnp();
      expect(rogue.requests, isEmpty);
    });

    test('an absolute controlURL on the gateway works', () async {
      igd.controlUrl = 'http://127.0.0.1:${igd.http.port}/ctl';
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.mapped);
    });

    test('line breaks in a controlURL cannot add request headers', () async {
      igd.controlUrl = '/ctl&#13;&#10;X-Evil:1&#13;&#10;a';
      await build().start(appPort);
      expect(igd.sawInjectedHeader, isFalse);
    });

    for (final (name, client, port) in [
      ('client', '127.0.0.9', appPort),
      ('port', '127.0.0.3', appPort + 1),
    ]) {
      test('a mapping with another internal $name survives start and stop', () async {
        igd.addForeign(30001, client: client, internalPort: port);
        final before = Map.of(igd.mappings['TCP:30001']!);
        final mapper = build();
        await mapper.start(appPort);
        expect(mapper.state.external, Endpoint('10.20.30.40', 30002));
        expect(igd.mappings['TCP:30001'], before);
        await mapper.stop();
        expect(igd.mappings, {'TCP:30001': before});
      });
    }

    test('stop and refresh keep an entry that someone else took over', () async {
      final mapper = build();
      await mapper.start(appPort);
      igd.addForeign(30001);
      await mapper.stop();
      expect(igd.mappings.keys, ['TCP:30001']);

      await mapper.start(appPort);
      final port = mapper.state.external!.port;
      expect(port, isNot(30001));
      igd.addForeign(port);
      network = NetworkInfo(localAddress: phoneMoved, gateway: gateway);
      await mapper.refresh();
      expect(igd.mappings['TCP:$port']!['NewInternalClient'], '127.0.0.9');
      expect(igd.count('DeletePortMapping'), 0);
    });

    test('values are escaped in SOAP requests', () async {
      const hostile = '</NewPortMappingDescription><NewEnabled>0</NewEnabled>&"\'<!--';
      final client = _client(igd);
      final service = (await client.describe(Uri.parse(igd.location))).single;
      await client.addPortMapping(service,
          externalPort: 30001,
          protocol: PortProtocol.udp,
          internalClient: 'a<b>&amp;',
          internalPort: 1,
          description: hostile,
          leaseSeconds: 60);
      expect(igd.soapArgs.last, hasLength(8));
      expect(igd.soapArgs.last['NewPortMappingDescription'], hostile);
      expect(igd.soapArgs.last['NewInternalClient'], 'a<b>&amp;');
      expect(igd.mappings.keys, ['UDP:30001']);
    });
  });

  group('lifecycle', () {
    test('renews with the same port and stays mapped', () async {
      final mapper = build(renew: const Duration(milliseconds: 40));
      await mapper.start(appPort);
      await waitFor(() => igd.count('AddPortMapping') >= 3, reason: 'renewals');
      expect(igd.mappings.keys, ['TCP:30001']);
      expect(statuses(), [PortMapStatus.searching, PortMapStatus.mapped]);
      expect(igd.count('GET /desc.xml'), 1);
    });

    test('an external address change at renewal emits a new mapped state', () async {
      final mapper = build(renew: const Duration(milliseconds: 40));
      await mapper.start(appPort);
      igd.externalIp = '10.99.0.1';
      await waitFor(() => log.length == 3);
      expect(log.last.status, PortMapStatus.mapped);
      expect(log.last.external, Endpoint('10.99.0.1', 30001));
    });

    test('a failed renewal leaves mapped, backs off, then recovers', () async {
      final mapper = build(
        renew: const Duration(milliseconds: 40),
        retry: const Duration(milliseconds: 60),
      );
      await mapper.start(appPort);
      igd.fault = (_, _) => 501;
      await waitFor(() => mapper.state.status == PortMapStatus.refused);
      igd.fault = null;
      await waitFor(() => mapper.state.status == PortMapStatus.mapped);
      expect(mapper.state.external, Endpoint('10.20.30.40', 30001));
    });

    test('after failed renewals the address stays until the lease ends', () async {
      var now = Duration.zero;
      final mapper = build(clock: () => now);
      await mapper.start(appPort);
      final external = mapper.state.external;
      igd.fault = (_, _) => 501;
      now = const Duration(minutes: 59);
      await mapper.refresh();
      expect(mapper.state.status, PortMapStatus.refused);
      expect(mapper.state.external, external);
      now = const Duration(minutes: 60);
      await mapper.refresh();
      expect(mapper.state.external, isNull);
    });

    test('on another router the old address is dropped at once', () async {
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.external, isNotNull);
      igd.fault = (_, _) => 501;
      network = NetworkInfo(localAddress: InternetAddress('127.0.0.77'), gateway: gateway);
      await mapper.refresh();
      expect(mapper.state.status, PortMapStatus.refused);
      expect(mapper.state.external, isNull);
    });

    test('retries slow down up to the maximum', () async {
      igd.answersSearch = false;
      final attempts = <int>[];
      final watch = Stopwatch()..start();
      build(
        search: const Duration(milliseconds: 1),
        retry: const Duration(milliseconds: 40),
        provider: () async {
          attempts.add(watch.elapsedMilliseconds);
          return null;
        },
      ).start(appPort).ignore();
      await waitFor(() => attempts.length == 6);
      final gaps = [for (var i = 1; i < 6; i++) attempts[i] - attempts[i - 1]];
      expect(gaps[0], greaterThanOrEqualTo(35));
      expect(gaps[1], greaterThanOrEqualTo(75));
      expect(gaps[2], greaterThanOrEqualTo(155));
      expect(gaps[4], lessThan(600), reason: 'would be 640 without retryMax');
    });

    test('no network, then refresh maps', () async {
      final info = network;
      network = null;
      final mapper = build();
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.noNetwork);
      expect(mapper.state.local, isNull);
      expect(igd.searches, isEmpty);
      network = info;
      await mapper.refresh();
      expect(mapper.state.status, PortMapStatus.mapped);
    });

    test('a changed local address moves the mapping', () async {
      final mapper = build();
      await mapper.start(appPort);
      network = NetworkInfo(localAddress: phoneMoved, gateway: gateway);
      await mapper.refresh();
      expect(mapper.state.local, Endpoint(phoneMoved.address, appPort));
      expect(igd.mappings.keys, ['TCP:30001']);
      expect(igd.mappings['TCP:30001']!['NewInternalClient'], phoneMoved.address);
      await pumpEventQueue();
      expect(statuses(), [
        PortMapStatus.searching,
        PortMapStatus.mapped,
        PortMapStatus.searching,
        PortMapStatus.mapped,
      ]);
    });

    test('stop during discovery ends at once and stays silent', () async {
      igd.answersSearch = false;
      final mapper = build(search: const Duration(seconds: 20));
      final started = mapper.start(appPort);
      await waitFor(() => igd.searcher != null);
      await mapper.stop().timeout(const Duration(seconds: 1));
      await started.timeout(const Duration(seconds: 1));
      igd.reply();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(igd.requests, isEmpty);
      expect(statuses(), [PortMapStatus.searching, PortMapStatus.off]);
    });

    test('stop while the router is adding still removes the mapping', () async {
      final gate = Completer<void>();
      igd.afterAction = (action) => action == 'AddPortMapping' ? gate.future : Future.value();
      final mapper = build(exchange: const Duration(seconds: 20));
      final started = mapper.start(appPort);
      await waitFor(() => igd.mappings.isNotEmpty);
      await mapper.stop().timeout(const Duration(seconds: 2));
      gate.complete();
      await started;
      expect(igd.mappings, isEmpty);
      await pumpEventQueue();
      expect(statuses(), [PortMapStatus.searching, PortMapStatus.off]);
    });

    test('no timer survives stop', () async {
      final mapper = build(
        renew: const Duration(milliseconds: 40),
        retry: const Duration(milliseconds: 40),
      );
      await mapper.start(appPort);
      await mapper.stop();
      final requests = igd.requests.length, searches = igd.searches.length;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(igd.requests, hasLength(requests));
      expect(igd.searches, hasLength(searches));
      await mapper.refresh();
      expect(mapper.state.status, PortMapStatus.off);
    });

    test('overlapping calls run one after another; the last one wins', () async {
      var running = 0, most = 0;
      final mapper = build(provider: () async {
        most = max(most, ++running);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        running--;
        return network;
      });
      final calls = [
        mapper.start(appPort),
        mapper.refresh(),
        mapper.stop(),
        mapper.start(appPort),
        mapper.refresh(),
      ];
      await Future.wait(calls);
      expect(most, 1);
      expect(mapper.state.status, PortMapStatus.mapped);
      expect(igd.mappings.keys, ['TCP:30001']);
      await Future.wait([mapper.refresh(), mapper.stop()]);
      expect(igd.mappings, isEmpty);
      expect(mapper.state.status, PortMapStatus.off);
    });
  });

  group('SEC-30', () {
    final address = RegExp(r'\d+\.\d+\.\d+\.\d+');

    test('states do not print addresses', () async {
      final mapper = build();
      await mapper.start(appPort);
      await mapper.stop();
      await pumpEventQueue();
      expect(log, hasLength(3));
      for (final s in log) {
        expect('$s ${s.external} ${s.local}', isNot(contains(address)));
      }
    });

    test('client exceptions carry fixed codes only', () async {
      final closedPort = await ServerSocket.bind(gateway, 0);
      final port = closedPort.port;
      await closedPort.close();
      final client = _client(igd);
      igd.description = '<x>10.1.2.3';
      igd.externalIp = '999.1.2.3';
      final service = UpnpService(wanIp1, Uri.parse(igd.location).resolve('/ctl'));
      for (final call in <Future<Object?> Function()>[
        () => client.describe(Uri.parse('http://127.0.0.1:$port/')),
        () => client.describe(Uri.parse('http://127.0.0.2:$port/')),
        () => client.describe(Uri.parse(igd.location)),
        () => client.externalAddress(service),
      ]) {
        Object? error;
        try {
          await call();
        } catch (e) {
          error = e;
        }
        expect(error, isA<UpnpException>());
        expect('$error', isNot(contains(address)));
        expect('$error', isNot(contains('$port')));
      }
    });

    test('a failing network provider becomes a state, not an error', () async {
      final mapper = build(provider: () async => throw const SocketException('10.1.2.3'));
      await mapper.start(appPort);
      expect(mapper.state.status, PortMapStatus.noNetwork);
    });
  });
}

UpnpClient _client(FakeIgd igd) => UpnpClient(
      network: NetworkInfo(localAddress: phone, gateway: gateway),
      ssdpTarget: gateway,
      ssdpPort: igd.udp.port,
      searchTime: const Duration(milliseconds: 150),
      exchangeTime: const Duration(seconds: 1),
    );

class _Edge implements Random {
  _Edge(this.value);
  final int value;
  @override
  int nextInt(int max) {
    expect(max, 40000);
    return value;
  }

  @override
  bool nextBool() => throw UnimplementedError();
  @override
  double nextDouble() => throw UnimplementedError();
}
