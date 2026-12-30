import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../api.dart';
import '../elapsed.dart';
import 'upnp_client.dart';

/// Keeps one TCP port open on the home router through UPnP.
///
/// Calls never throw; problems become a [PortMapState] and are retried.
class UpnpPortMapper implements PortMapper {
  UpnpPortMapper({
    required this._networkInfo,
    InternetAddress? ssdpTarget,
    this._ssdpPort = 1900,
    Random? random,
    Duration Function()? clock,
    this._searchTime = const Duration(seconds: 3),
    this._exchangeTime = const Duration(seconds: 5),
    this._renewAfter = const Duration(seconds: _leaseSeconds ~/ 2),
    this._retryMin = const Duration(seconds: 30),
    this._retryMax = const Duration(minutes: 10),
  })  : _ssdpTarget = ssdpTarget ?? InternetAddress('239.255.255.250'),
        _givenRandom = random,
        _now = clock ?? elapsedWithSleep();

  static const _leaseSeconds = 3600;
  static const _maxPortTries = 8;
  static const _description = 'CampusP2P';
  static const _protocol = PortProtocol.tcp;

  final NetworkInfoProvider _networkInfo;
  final InternetAddress _ssdpTarget;
  final int _ssdpPort;
  final Random? _givenRandom;
  final Duration Function() _now;

  /// Seeded with our own port, so that every start of the app tries the same
  /// external ports in the same order. Friends know the last one, and those
  /// without a mapping of their own cannot be told about a new one.
  late Random _random;
  final Duration _searchTime;
  final Duration _exchangeTime;
  final Duration _renewAfter;
  final Duration _retryMin;
  final Duration _retryMax;

  final _states = StreamController<PortMapState>.broadcast();
  PortMapState _state = const PortMapState(PortMapStatus.off);

  Future<void> _queue = Future.value();

  /// Raised by [stop], so that work queued or running before it goes stale.
  int _epoch = 0;
  int? _localPort; // null while stopped
  Timer? _timer;
  int _failures = 0;

  UpnpClient? _client; // the one [stop] may abort
  UpnpService? _service; // null: discover first
  NetworkInfo? _network;
  int? _chosenPort;
  int get _externalPort => _chosenPort!;
  _Placed? _placed;
  int? _seed;

  /// The last address that worked, and when the router's lease on it ends.
  Endpoint? _external;
  Duration _leaseEnd = Duration.zero;
  Endpoint? get _stillOpen => _now() < _leaseEnd ? _external : null;

  @override
  PortMapState get state => _state;
  @override
  Stream<PortMapState> get states => _states.stream;

  /// Completes after the first attempt, whatever its result.
  @override
  Future<void> start(int localPort) {
    if (_chosenPort == null || localPort != _seed) {
      _seed = localPort;
      _random = _givenRandom ?? Random(localPort);
      _chosenPort = _pickPort();
    }
    _localPort = localPort;
    return _requestAttempt();
  }

  @override
  Future<void> refresh() => _localPort == null ? _queue : _requestAttempt();

  @override
  Future<void> stop() {
    _epoch++;
    _localPort = null;
    _timer?.cancel();
    _client?.abort();
    return _enqueue(() async {
      final placed = _placed;
      if (placed != null) await _removePlaced(_newClient(placed.network));
      _service = null;
      _network = null;
      _emit(const PortMapState(PortMapStatus.off));
    });
  }

  Future<void> _requestAttempt() {
    final epoch = _epoch;
    return _enqueue(() {
      _failures = 0;
      return _attempt(epoch);
    });
  }

  Future<void> _enqueue(Future<void> Function() work) => _queue = _queue.then((_) => work());

  Future<void> _attempt(int epoch) async {
    if (epoch != _epoch) return;
    _timer?.cancel();
    final localPort = _localPort!;
    final (network, local) = await _readNetwork(localPort);
    if (epoch != _epoch) return;
    if (network == null) {
      _emit(const PortMapState(PortMapStatus.noNetwork));
      return _retryLater(epoch);
    }

    final placed = _placed;
    final moved = !_sameNetwork(_network, network) ||
        (placed != null && placed.localPort != localPort);
    if (moved) {
      _service = null;
      _external = null;
    }
    _network = network;
    if (moved || _state.status != PortMapStatus.mapped) {
      _emit(PortMapState(PortMapStatus.searching, external: _stillOpen, local: local));
    }
    if (moved && placed != null) {
      // The old address no longer works as a source on the same router.
      final from = _sameGateway(placed.network, network) ? network : placed.network;
      await _removePlaced(_client = _newClient(from));
      if (epoch != _epoch) return;
    }
    final client = _client = _newClient(network);
    try {
      final (service, address) = await _findRouter(client);
      _service = service;
      final asked = _now();
      await _map(client, service, localPort);
      _external = Endpoint(address, _externalPort);
      _leaseEnd = asked + const Duration(seconds: _leaseSeconds);
      if (epoch != _epoch) return;
      _failures = 0;
      _emit(PortMapState(
        PortMapStatus.mapped,
        external: _external,
        local: local,
      ));
      _timer = Timer(_renewAfter, () => _enqueue(() => _attempt(epoch)));
    } catch (e) {
      if (epoch != _epoch) return;
      _service = null;
      final status = e is UpnpRefused ? PortMapStatus.refused : PortMapStatus.noUpnp;
      _emit(PortMapState(status, external: _stillOpen, local: local));
      _retryLater(epoch);
    }
  }

  /// The network with our endpoint on it, or nulls when there is none usable.
  Future<(NetworkInfo?, Endpoint?)> _readNetwork(int localPort) async {
    try {
      final info = await _networkInfo().timeout(_exchangeTime);
      if (info == null || info.gateway.type != InternetAddressType.IPv4) return (null, null);
      return (info, Endpoint(info.localAddress.address, localPort));
    } catch (_) {
      return (null, null);
    }
  }

  /// Returns the working service and the router's external address.
  Future<(UpnpService, String)> _findRouter(UpnpClient client) async {
    final known = _service;
    if (known != null) return (known, await client.externalAddress(known));
    UpnpRefused? refusal;
    await for (final location in client.search()) {
      try {
        for (final service in await client.describe(location)) {
          try {
            return (service, await client.externalAddress(service));
          } on UpnpException catch (e) {
            // Routers may list an unused connection before the active one.
            if (e is UpnpRefused) refusal = e;
          }
        }
      } on UpnpException {
        continue;
      }
    }
    throw refusal ?? const UpnpException('no-gateway');
  }

  Future<void> _map(UpnpClient client, UpnpService service, int localPort) async {
    for (var tries = 0; tries < _maxPortTries; tries++) {
      final target = _Placed(client.network, service, _externalPort, localPort);
      final existing = await _entry(client, target);
      if (existing != null && !target.owns(existing)) {
        _chosenPort = _pickPort();
        continue;
      }
      // Remembered before asking: if the answer is lost, the mapping may exist.
      _placed = target;
      try {
        await client.addPortMapping(
          service,
          externalPort: _externalPort,
          protocol: _protocol,
          internalClient: client.network.localAddress.address,
          internalPort: localPort,
          description: _description,
          leaseSeconds: _leaseSeconds,
        );
      } on UpnpRefused catch (e) {
        if (e.errorCode != 718) rethrow;
        _chosenPort = _pickPort();
        continue;
      }
      final added = await _entry(client, target);
      if (added == null || !target.owns(added)) throw const UpnpRefused('not-ours');
      if ((added.lease ?? 0) <= 0) {
        // No lease that we can confirm; the port might stay open forever.
        await _removePlaced(client);
        throw const UpnpRefused('permanent');
      }
      return;
    }
    throw const UpnpRefused('no-free-port');
  }

  /// Deletes our last mapping, but only after reading it back as ours.
  Future<void> _removePlaced(UpnpClient client) async {
    final placed = _placed;
    if (placed == null) return;
    _external = null;
    try {
      final entry = await _entry(client, placed);
      if (entry != null && placed.owns(entry)) {
        await client.deletePortMapping(
          placed.service,
          externalPort: placed.externalPort,
          protocol: _protocol,
        );
      }
    } on UpnpException {
      // Interrupted by stop(), which will try again itself.
      if (client.aborted) return;
      // Otherwise the router is gone, and the lease ends the mapping.
    }
    _placed = null;
  }

  Future<PortEntry?> _entry(UpnpClient client, _Placed placed) => client.portEntry(
        placed.service,
        externalPort: placed.externalPort,
        protocol: _protocol,
      );

  UpnpClient _newClient(NetworkInfo network) => UpnpClient(
        network: network,
        ssdpTarget: _ssdpTarget,
        ssdpPort: _ssdpPort,
        searchTime: _searchTime,
        exchangeTime: _exchangeTime,
      );

  int _pickPort() => 20000 + _random.nextInt(40000);

  void _retryLater(int epoch) {
    final delay = _retryMin * (1 << min(_failures++, 10));
    _timer = Timer(
      delay < _retryMax ? delay : _retryMax,
      () => _enqueue(() => _attempt(epoch)),
    );
  }

  void _emit(PortMapState next) {
    final same = next.status == _state.status &&
        next.external == _state.external &&
        next.local == _state.local;
    if (same) return;
    _state = next;
    _states.add(next);
  }

  static bool _sameGateway(NetworkInfo a, NetworkInfo b) => a.gateway == b.gateway;

  static bool _sameNetwork(NetworkInfo? a, NetworkInfo b) =>
      a != null && _sameGateway(a, b) && a.localAddress == b.localAddress;
}

/// A mapping we asked for, with everything needed to recognise and remove it.
class _Placed {
  const _Placed(this.network, this.service, this.externalPort, this.localPort);
  final NetworkInfo network;
  final UpnpService service;
  final int externalPort;
  final int localPort;

  bool owns(PortEntry entry) =>
      entry.client == network.localAddress.address && entry.port == localPort;
}
