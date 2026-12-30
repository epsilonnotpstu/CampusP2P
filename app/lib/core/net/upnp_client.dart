import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:xml/xml.dart';

import '../api.dart';

/// The router did not answer usefully. [code] is a fixed identifier, never
/// router data, so it is safe to log.
class UpnpException implements Exception {
  const UpnpException(this.code);
  final String code;
  @override
  String toString() => 'UpnpException($code)';
}

/// The router answered, but will not give us what we need.
class UpnpRefused extends UpnpException {
  const UpnpRefused(super.code, {this.errorCode});

  /// UPnP error number, when the router sent one.
  final int? errorCode;
}

enum PortProtocol {
  tcp('TCP'),
  udp('UDP');

  const PortProtocol(this.wire);
  final String wire;
}

/// A WAN connection service whose [control] URL is on the gateway.
class UpnpService {
  const UpnpService(this.type, this.control);
  final String type;
  final Uri control;
}

class PortEntry {
  const PortEntry({required this.client, required this.port, required this.lease});
  final String client;
  final int? port;
  final int? lease;
}

/// Talks to one gateway only. Everything it receives is treated as hostile.
class UpnpClient {
  UpnpClient({
    required this.network,
    required this._ssdpTarget,
    required this._ssdpPort,
    required this._searchTime,
    required this._exchangeTime,
  });

  static const _searchTargets = [
    'urn:schemas-upnp-org:device:InternetGatewayDevice:1',
    'urn:schemas-upnp-org:device:InternetGatewayDevice:2',
    'urn:schemas-upnp-org:service:WANIPConnection:1',
  ];
  static const _serviceTypes = {
    'urn:schemas-upnp-org:service:WANIPConnection:1',
    'urn:schemas-upnp-org:service:WANIPConnection:2',
    'urn:schemas-upnp-org:service:WANPPPConnection:1',
  };
  static const _maxReplyBytes = 2048;
  static const _maxLocations = 8;
  static const _maxServices = 4;

  final NetworkInfo network;
  final InternetAddress _ssdpTarget;
  final int _ssdpPort;
  final Duration _searchTime;
  final Duration _exchangeTime;
  final _open = <void Function()>{};
  bool _aborted = false;

  bool get aborted => _aborted;

  /// Closes every socket now. Running and later calls fail.
  void abort() {
    _aborted = true;
    for (final close in _open.toList()) {
      close();
    }
  }

  /// Description URLs offered by the gateway itself, as they arrive. Ends after
  /// the search time; cancelling closes the socket.
  Stream<Uri> search() {
    final found = StreamController<Uri>();
    final seen = <Uri>{};
    final timers = <Timer>[];
    RawDatagramSocket? socket;
    var finished = false;

    void finish() {
      if (finished) return;
      finished = true;
      _open.remove(finish);
      for (final t in timers) {
        t.cancel();
      }
      socket?.close();
      unawaited(found.close());
    }

    void send() {
      for (final target in {_ssdpTarget, network.gateway}) {
        for (final st in _searchTargets) {
          final request = 'M-SEARCH * HTTP/1.1\r\n'
              'HOST: ${target.address}:$_ssdpPort\r\n'
              'MAN: "ssdp:discover"\r\n'
              'MX: 1\r\n'
              'ST: $st\r\n\r\n';
          try {
            socket!.send(ascii.encode(request), target, _ssdpPort);
          } catch (_) {
            // One unreachable target must not prevent trying the other.
          }
        }
      }
    }

    void receive(RawSocketEvent event) {
      if (event != RawSocketEvent.read || finished) return;
      final datagram = socket!.receive();
      if (datagram == null || datagram.address != network.gateway) return;
      final location = _locationOf(datagram.data);
      if (location == null || seen.length >= _maxLocations) return;
      if (seen.add(location)) found.add(location);
    }

    Future<void> begin() async {
      if (_aborted) return finish();
      _open.add(finish);
      timers.add(Timer(_searchTime, finish));
      try {
        final bound = await RawDatagramSocket.bind(network.localAddress, 0);
        if (finished) return bound.close();
        socket = bound;
        bound.listen(receive, onError: (Object _) {}, onDone: finish);
        send();
        // UDP may be lost, so ask once more.
        timers.add(Timer(_searchTime ~/ 3, send));
      } catch (_) {
        finish();
      }
    }

    found
      ..onListen = begin
      ..onCancel = finish;
    return found.stream;
  }

  Uri? _locationOf(Uint8List data) {
    if (data.length > _maxReplyBytes) return null;
    final lines = latin1.decode(data).split('\r\n');
    if (!RegExp(r'^HTTP/1\.[01] 200\b').hasMatch(lines.first)) return null;
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon < 0 || line.substring(0, colon).trim().toLowerCase() != 'location') continue;
      final uri = Uri.tryParse(line.substring(colon + 1).trim());
      return uri != null && _isOnGateway(uri) ? uri : null;
    }
    return null;
  }

  bool _isOnGateway(Uri uri) =>
      uri.scheme == 'http' &&
      uri.host == network.gateway.address &&
      uri.userInfo.isEmpty &&
      uri.port >= 1 &&
      uri.port <= 65535;

  /// Reads a device description and returns its WAN connection services.
  Future<List<UpnpService>> describe(Uri location) async {
    final (status, body) = await _exchange('GET', location);
    if (status != 200) throw const UpnpException('http-status');
    return _readXml(body, (elements) {
      // UPnP 1.0 devices may give a separate base for relative URLs.
      final given = elements
          .where((e) => e.name.local == 'URLBase')
          .map((e) => Uri.tryParse(e.innerText.trim()))
          .firstOrNull;
      final base = given != null && given.hasScheme ? given : location;
      final services = <UpnpService>[];
      for (final e in elements.where((e) => e.name.local == 'service')) {
        final type = _childText(e, 'serviceType');
        final path = Uri.tryParse(_childText(e, 'controlURL') ?? '');
        if (!_serviceTypes.contains(type) || path == null || '$path'.isEmpty) continue;
        final control = base.resolveUri(path);
        if (_isOnGateway(control)) services.add(UpnpService(type!, control));
        if (services.length == _maxServices) break;
      }
      return services;
    });
  }

  /// The router's WAN address, checked to be a valid [Endpoint] host.
  Future<String> externalAddress(UpnpService service) async {
    final out = await _call(service, 'GetExternalIPAddress', const {});
    final address = out['NewExternalIPAddress'] ?? '';
    try {
      return Endpoint(address, 1).host;
    } on ProtocolException {
      throw const UpnpRefused('external-address');
    }
  }

  /// The mapping on [externalPort], or null when that port is free.
  Future<PortEntry?> portEntry(
    UpnpService service, {
    required int externalPort,
    required PortProtocol protocol,
  }) async {
    final Map<String, String> out;
    try {
      out = await _call(service, 'GetSpecificPortMappingEntry', {
        'NewRemoteHost': '',
        'NewExternalPort': '$externalPort',
        'NewProtocol': protocol.wire,
      });
    } on UpnpRefused catch (e) {
      // 714 is the standard "no such entry"; some routers send 501 instead.
      if (e.errorCode == 714 || e.errorCode == 501) return null;
      rethrow;
    }
    return PortEntry(
      client: out['NewInternalClient'] ?? '',
      port: int.tryParse(out['NewInternalPort'] ?? ''),
      lease: int.tryParse(out['NewLeaseDuration'] ?? ''),
    );
  }

  Future<void> addPortMapping(
    UpnpService service, {
    required int externalPort,
    required PortProtocol protocol,
    required String internalClient,
    required int internalPort,
    required String description,
    required int leaseSeconds,
  }) =>
      _call(service, 'AddPortMapping', {
        'NewRemoteHost': '',
        'NewExternalPort': '$externalPort',
        'NewProtocol': protocol.wire,
        'NewInternalPort': '$internalPort',
        'NewInternalClient': internalClient,
        'NewEnabled': '1',
        'NewPortMappingDescription': description,
        'NewLeaseDuration': '$leaseSeconds',
      });

  Future<void> deletePortMapping(
    UpnpService service, {
    required int externalPort,
    required PortProtocol protocol,
  }) =>
      _call(service, 'DeletePortMapping', {
        'NewRemoteHost': '',
        'NewExternalPort': '$externalPort',
        'NewProtocol': protocol.wire,
      });

  Future<Map<String, String>> _call(
    UpnpService service,
    String action,
    Map<String, String> arguments,
  ) async {
    final values = [
      for (final MapEntry(:key, :value) in arguments.entries)
        '<$key>${XmlText(value).toXmlString()}</$key>',
    ].join();
    final (status, body) = await _exchange(
      'POST',
      service.control,
      headers: [
        'Content-Type: text/xml; charset="utf-8"',
        'SOAPAction: "${service.type}#$action"',
      ],
      body: '<?xml version="1.0"?>\r\n'
          '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
          's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
          '<u:$action xmlns:u="${service.type}">$values</u:$action>'
          '</s:Body></s:Envelope>',
    );
    if (status != 200 && status != 500) throw const UpnpException('http-status');
    return _readXml(body, (elements) {
      final error = elements.where((e) => e.name.local == 'errorCode').firstOrNull;
      if (error != null) {
        throw UpnpRefused('soap-error', errorCode: int.tryParse(error.innerText.trim()));
      }
      final answer = elements.where((e) => e.name.local == '${action}Response').firstOrNull;
      if (status != 200 || answer == null) throw const UpnpException('soap-answer');
      return {
        for (final e in answer.childElements) e.name.local: e.innerText.trim(),
      };
    });
  }

  static String? _childText(XmlElement parent, String name) => parent.childElements
      .where((e) => e.name.local == name)
      .firstOrNull
      ?.innerText
      .trim();

  static T _readXml<T>(Uint8List body, T Function(List<XmlElement> elements) read) {
    // Checked on the same decoded text that is parsed, so no other encoding can
    // hide a declaration from this test.
    final text = utf8.decode(body, allowMalformed: true);
    if (RegExp('<!(DOCTYPE|ENTITY)', caseSensitive: false).hasMatch(text)) {
      throw const UpnpException('xml-declaration');
    }
    try {
      return read(XmlDocument.parse(text).descendants.whereType<XmlElement>().toList());
    } on UpnpException {
      rethrow;
    } catch (_) {
      // Also catches a stack overflow from absurd nesting.
      throw const UpnpException('xml');
    }
  }

  /// One request on its own connection: no redirects, no proxy, no cookies.
  /// Written on a plain socket so that headers count towards the size limit and
  /// the deadline closes the connection in every phase.
  Future<(int, Uint8List)> _exchange(
    String method,
    Uri url, {
    List<String> headers = const [],
    String? body,
  }) async {
    if (_aborted) throw const UpnpException('aborted');
    final target = '${url.path.isEmpty ? '/' : url.path}${url.hasQuery ? '?${url.query}' : ''}';
    if (!_isOnGateway(url) || !RegExp(r'^/[\x21-\x7e]*$').hasMatch(target)) {
      throw const UpnpException('url');
    }
    final payload = utf8.encode(body ?? '');
    final request = [
      '$method $target HTTP/1.1',
      'Host: ${url.host}:${url.port}',
      'Connection: close',
      ...headers,
      if (body != null) 'Content-Length: ${payload.length}',
      '\r\n',
    ].join('\r\n');

    final result = Completer<(int, Uint8List)>();
    final reader = _ResponseReader();
    ConnectionTask<Socket>? task;
    Socket? socket;

    void fail(String code) {
      if (!result.isCompleted) result.completeError(UpnpException(code));
      task?.cancel();
      socket?.destroy();
    }

    void read(void Function() step) {
      if (result.isCompleted) return;
      try {
        step();
        final response = reader.response;
        if (response != null) result.complete(response);
      } on UpnpException catch (e) {
        fail(e.code);
      }
    }

    Future<void> run() async {
      try {
        task = await Socket.startConnect(
          network.gateway,
          url.port,
          sourceAddress: network.localAddress,
        );
        if (result.isCompleted) task!.cancel();
        final connected = await task!.socket;
        socket = connected;
        connected.done.ignore();
        if (result.isCompleted) return connected.destroy();
        connected.listen(
          (data) => read(() => reader.add(data)),
          onError: (Object _) => fail('connection'),
          onDone: () => read(reader.end),
        );
        connected
          ..add(ascii.encode(request))
          ..add(payload);
      } catch (_) {
        // Socket errors contain addresses, so only a fixed code leaves here.
        fail('connection');
      }
    }

    void onAbort() => fail('aborted');
    _open.add(onAbort);
    final deadline = Timer(_exchangeTime, () => fail('timeout'));
    unawaited(run());
    try {
      return await result.future;
    } finally {
      deadline.cancel();
      _open.remove(onAbort);
      socket?.destroy();
    }
  }
}

/// Collects one HTTP/1.x response of at most [_maxBytes], headers included.
class _ResponseReader {
  static const _maxBytes = 64 * 1024;

  final _bytes = Uint8List(_maxBytes);
  final _unchunked = BytesBuilder();
  int _length = 0;
  int? _bodyStart;
  int _status = 0;
  int? _contentLength;
  bool _chunked = false;
  int _nextChunk = 0;

  /// Status and body once complete.
  (int, Uint8List)? response;

  void add(Uint8List data) {
    if (_length + data.length > _maxBytes) throw const UpnpException('too-large');
    final from = _length;
    _bytes.setAll(_length, data);
    _length += data.length;
    if (_bodyStart == null) _findHead(from < 3 ? 0 : from - 3);
    final start = _bodyStart;
    if (start == null) return;
    if (_chunked) {
      _readChunks();
    } else if (_contentLength != null && _length - start >= _contentLength!) {
      _complete(Uint8List.sublistView(_bytes, start, start + _contentLength!));
    }
  }

  /// The router closed the connection.
  void end() {
    final start = _bodyStart;
    if (start == null || _chunked || _contentLength != null) {
      throw const UpnpException('truncated');
    }
    _complete(Uint8List.sublistView(_bytes, start, _length));
  }

  void _complete(Uint8List body) => response ??= (_status, body);

  bool _isLineEnd(int at) => _bytes[at] == 13 && _bytes[at + 1] == 10;

  void _findHead(int from) {
    for (var i = from; i + 4 <= _length; i++) {
      if (!_isLineEnd(i) || !_isLineEnd(i + 2)) continue;
      _parseHead(latin1.decode(Uint8List.sublistView(_bytes, 0, i)));
      _bodyStart = _nextChunk = i + 4;
      return;
    }
  }

  void _parseHead(String head) {
    final lines = head.split('\r\n');
    final status = RegExp(r'^HTTP/1\.[01] (\d{3})\b').firstMatch(lines.first);
    if (status == null) throw const UpnpException('http');
    _status = int.parse(status[1]!);
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon < 0) continue;
      final value = line.substring(colon + 1).trim();
      switch (line.substring(0, colon).trim().toLowerCase()) {
        case 'transfer-encoding':
          if (value.toLowerCase() != 'chunked') throw const UpnpException('http');
          _chunked = true;
        case 'content-length':
          if (!RegExp(r'^\d{1,9}$').hasMatch(value)) throw const UpnpException('http');
          _contentLength = int.parse(value);
          if (_contentLength! > _maxBytes) throw const UpnpException('too-large');
      }
    }
  }

  void _readChunks() {
    while (response == null) {
      var lineEnd = _nextChunk;
      while (lineEnd + 2 <= _length && !_isLineEnd(lineEnd)) {
        lineEnd++;
      }
      if (lineEnd + 2 > _length) return;
      final line = latin1.decode(Uint8List.sublistView(_bytes, _nextChunk, lineEnd));
      final size = RegExp(r'^([0-9a-fA-F]{1,6})\s*(;|$)').firstMatch(line);
      if (size == null) throw const UpnpException('http');
      final count = int.parse(size[1]!, radix: 16);
      if (count == 0) return _complete(_unchunked.takeBytes());
      final start = lineEnd + 2;
      if (start + count + 2 > _length) return;
      _unchunked.add(Uint8List.sublistView(_bytes, start, start + count));
      _nextChunk = start + count + 2;
    }
  }
}
