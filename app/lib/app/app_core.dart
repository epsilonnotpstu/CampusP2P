import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../core/api.dart';
import '../core/identity/fingerprint.dart';
import '../core/net/connection_manager.dart';
import '../core/net/tls_transport.dart';
import '../core/net/upnp_port_mapper.dart';
import '../core/pairing/pairing_service.dart';
import '../core/protocol/frame_codec.dart' show isValidName;
import '../core/store/encrypted_store.dart';
import '../core/store/identity_loader.dart';
import 'language.dart';

/// Wires the core modules together and exposes what the screens need.
class AppCore extends ChangeNotifier {
  AppCore._(this.store, this.self, this._transport, this._lock, this._networkInfo);

  final Store store;
  final Fingerprint self;
  final TlsTransport _transport;
  final RandomAccessFile _lock;
  final NetworkInfoProvider _networkInfo;
  late final PairingService pairing;
  late final ConnectionManager connections;
  late final PortMapper mapper;
  final _incoming = StreamController<Friend>.broadcast();
  final _lastIncoming = <Fingerprint, String?>{};
  final _subs = <StreamSubscription<void>>[];
  Future<void>? _closing;

  /// Emits the sender when a new message has been stored.
  Stream<Friend> get incoming => _incoming.stream;

  static const _portKey = 'listen-port', _manualKey = 'manual-endpoint', _nameKey = 'own-name',
      _languageKey = 'language';

  static Future<AppCore> boot({
    required Directory directory,
    required SecretStore secrets,
    required NetworkInfoProvider networkInfo,
    bool onlyWithNetworkInfo = false,
  }) async {
    await directory.create(recursive: true);
    if (Platform.isLinux) {
      final chmod = await Process.run('/bin/chmod', ['700', directory.path]);
      if (chmod.exitCode != 0) throw const FileSystemException('permissions');
    }
    // Two running copies would fight over the database and the port.
    final lock = await File(p.join(directory.path, 'lock')).open(mode: FileMode.write);
    await lock.lock(FileLock.exclusive);

    final database = File(p.join(directory.path, 'campus.db'));
    final loaded = await loadOrCreateSecrets(secrets, databaseExists: database.existsSync());
    final store = EncryptedStore.open(path: database.path, key: loaded.databaseKey);

    late final PairingService pairing;
    final transport = TlsTransport(
      identity: loaded.identity,
      trustedCerts: () => [
        for (final f in store.friends()) f.certDer,
        ...pairing.provisionalCerts,
      ],
    );
    final self = fingerprintOf(loaded.identity.certDer);
    final core = AppCore._(store, self, transport, lock, networkInfo);
    pairing = core.pairing = DefaultPairingService(
      transport: transport,
      store: store,
      identity: loaded.identity,
      ownName: () => core.ownName ?? 'CampusP2P',
      ownEndpoints: () => core.ownEndpoints,
    );
    core.connections = DefaultConnectionManager(
      transport: transport,
      store: store,
      pairing: pairing,
      self: self,
      // On a phone without Wi-Fi, dials would leave through mobile data.
      mayDial: () => !onlyWithNetworkInfo || core.mapper.state.local != null,
    );
    core.mapper = UpnpPortMapper(networkInfo: networkInfo);
    appLanguage.value = core.language;
    await core._start();
    return core;
  }

  Future<void> _start() async {
    for (final f in store.friends()) {
      _lastIncoming[f.fingerprint] = _newestIncoming(f.fingerprint);
    }
    _subs
      ..add(store.changes.listen(_onStoreChange))
      ..add(connections.presence.listen((_) => notifyListeners()))
      ..add(mapper.states.listen((_) {
        connections.setOwnEndpoints(ownEndpoints);
        notifyListeners();
      }));
    final port = await _listen();
    await connections.start();
    connections.setOwnEndpoints(ownEndpoints);
    unawaited(mapper.start(port));
  }

  /// Keeps the same port across restarts so that a manual router rule stays valid.
  Future<int> _listen() async {
    final saved = int.tryParse(store.setting(_portKey) ?? '');
    final wanted = saved ?? 20000 + Random.secure().nextInt(40000);
    int port;
    try {
      port = await _transport.listen(port: wanted);
    } on SocketException {
      port = await _transport.listen();
    }
    if (saved == null) store.setSetting(_portKey, '$port');
    return listenPort = port;
  }

  late int listenPort;

  void _onStoreChange(Fingerprint fp) {
    final friend = store.friend(fp);
    if (friend == null) {
      _lastIncoming.remove(fp);
    } else {
      final newest = _newestIncoming(fp);
      if (newest != null && newest != _lastIncoming[fp]) _incoming.add(friend);
      _lastIncoming[fp] = newest;
    }
    notifyListeners();
  }

  String? _newestIncoming(Fingerprint fp) {
    final last = store.messages(fp, limit: 1);
    return last.isEmpty || last.single.outgoing ? _lastIncoming[fp] : last.single.id;
  }

  String? get ownName => store.setting(_nameKey);
  set ownName(String? value) {
    // With a name the other side refuses, no pairing would ever succeed.
    if (!isValidName(value!)) throw ArgumentError('name');
    store.setSetting(_nameKey, value);
    notifyListeners();
  }

  AppLanguage get language =>
      AppLanguage.values.asNameMap()[store.setting(_languageKey)] ?? AppLanguage.bn;
  set language(AppLanguage value) {
    store.setSetting(_languageKey, value.name);
    appLanguage.value = value;
    notifyListeners();
  }

  /// Address of a port-forwarding rule the user made by hand.
  Endpoint? get manualEndpoint {
    final parts = (store.setting(_manualKey) ?? '').split(':');
    return parts.length == 2 ? Endpoint(parts[0], int.parse(parts[1])) : null;
  }

  set manualEndpoint(Endpoint? e) {
    store.setSetting(_manualKey, e == null ? '' : '${e.host}:${e.port}');
    connections.setOwnEndpoints(ownEndpoints);
    notifyListeners();
  }

  List<Endpoint> get ownEndpoints => {
        ?mapper.state.external,
        ?manualEndpoint,
        ?mapper.state.local,
      }.toList();

  /// False means only people on the same router can use an invite.
  bool get reachableFromOutside =>
      mapper.state.status == PortMapStatus.mapped || manualEndpoint != null;

  Future<NetworkInfo?> networkInfo() => _networkInfo();

  void networkChanged() {
    unawaited(_transport.relisten().catchError((Object _) {})); // only fails when closing
    connections.probeLinks();
    unawaited(mapper.refresh());
  }

  /// The app came back to the front or the phone woke up. Timers stood still
  /// meanwhile: the router may have dropped our port, and friends may be back.
  void resumed() {
    unawaited(mapper.refresh());
    connections
      ..probeLinks()
      ..setOwnEndpoints(ownEndpoints);
  }

  Future<void> shutdown() => _closing ??= () async {
        for (final s in _subs) {
          await s.cancel();
        }
        await mapper.stop().timeout(const Duration(seconds: 5), onTimeout: () {});
        await connections.stop();
        await _transport.close();
        store.close();
        await _lock.close();
      }();
}
