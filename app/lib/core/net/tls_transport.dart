import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../api.dart';
import '../identity/cert_builder.dart';
import '../identity/fingerprint.dart';
import '../protocol/frame_codec.dart';

/// Mutual TLS 1.3 with pinned self-signed certificates.
///
/// Uses raw sockets on purpose: `SecureSocket.secureServer` detaches the plain
/// socket, so a silent peer could not be disconnected when its time runs out.
class TlsTransport implements SecureTransport {
  TlsTransport({
    required this._identity,
    required this._trustedCerts,
    this._preAuthTimeout = Limits.preAuthTimeout,
  });

  final DeviceCert _identity;
  final List<Uint8List> Function() _trustedCerts;
  final Duration _preAuthTimeout;
  final _friendLinks = StreamController<FriendLink>();
  final _pairingLinks = StreamController<Link>();
  final _links = <_TlsLink>{};
  final _waiting = <_Guard>[];
  final _dialling = <_Guard>{};
  final _random = Random();
  (List<Uint8List>, SecurityContext)? _serverContext;
  RawServerSocket? _server;
  Future<void> _relistening = Future.value();
  bool _closed = false;

  @override
  Stream<FriendLink> get friendLinks => _friendLinks.stream;
  @override
  Stream<Link> get pairingLinks => _pairingLinks.stream;

  SecurityContext _context({bool present = true, List<Uint8List> trust = const []}) {
    final c = SecurityContext(withTrustedRoots: false)
      ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;
    if (present) {
      c
        ..useCertificateChainBytes(_identity.certPem.codeUnits)
        ..usePrivateKeyBytes(_identity.keyPem.codeUnits);
    }
    for (final der in trust) {
      c.setTrustedCertificatesBytes(DeviceCert.certToPem(der).codeUnits);
    }
    return c;
  }

  /// Loading certificates takes time and any stranger can make us do it, so the
  /// context is kept until the list changes.
  SecurityContext _contextFor(List<Uint8List> trusted) {
    final kept = _serverContext;
    if (kept != null && _sameCerts(kept.$1, trusted)) return kept.$2;
    final context = _context(trust: trusted);
    _serverContext = (trusted, context);
    return context;
  }

  @override
  Future<int> listen({InternetAddress? address, int port = 0}) async {
    if (_closed || _server != null) throw StateError('already listening or closed');
    return _open(address ?? InternetAddress.anyIPv4, port);
  }

  /// Opens the listening socket again on the same port. On Android a socket
  /// belongs to the network it was opened on: after a change of Wi-Fi the old one
  /// still gets connections, but its answers are lost. Links are not affected.
  Future<void> relisten() => _relistening = _relistening.then((_) async {
        final old = _server;
        if (old == null) return;
        final address = old.address, port = old.port;
        await old.close();
        while (!_closed) {
          try {
            await _open(address, port);
            return;
          } on SocketException {
            // Friends know this port, so wait for it instead of taking another.
            await Future<void>.delayed(const Duration(seconds: 1));
          }
        }
      });

  Future<int> _open(InternetAddress address, int port) async {
    final server = await RawServerSocket.bind(address, port);
    if (_closed) {
      await server.close();
      throw StateError('closed');
    }
    _server = server;
    server.listen(
      (raw) => unawaited(_serve(raw)),
      // A failed accept must not end the listener.
      onError: (Object _) {},
      cancelOnError: false,
    );
    return server.port;
  }

  Future<void> _serve(RawSocket raw) async {
    final _Guard guard;
    try {
      guard = _admit(raw);
    } catch (_) {
      _discard(raw);
      return;
    }
    try {
      // Nothing is spent on a socket before it has spoken.
      final hello = await guard.race(guard.firstBytes());
      final tls = await guard.race(RawSecureSocket.secureServer(
        raw,
        _contextFor(_trustedCerts()),
        subscription: guard.events,
        bufferedData: hello,
        requestClientCertificate: true,
      ));
      final der = tls.peerCertificate?.der;
      if (der == null) {
        final link = _TlsLink(tls, raw, Limits.maxPairingFrameBytes, _links.remove);
        _track(link);
        // The guard keeps running until the first valid frame arrives, so a
        // silent stranger is still disconnected and can still be evicted.
        link.onFirstFrame = () => _release(guard);
        unawaited(link.done.then((_) => _release(guard)));
        _pairingLinks.add(link);
        return;
      }
      // TLS also accepts certificates signed BY a friend; only exact bytes count.
      // Re-read the list: the friend may have been removed during the handshake.
      if (!_trustedCerts().any((t) => sameBytes(t, der))) {
        throw const ProtocolException('untrusted');
      }
      _release(guard);
      final link = _TlsLink(tls, raw, Limits.maxFrameBytes, _links.remove,
          peerCertDer: Uint8List.fromList(der), outbound: false);
      _track(link);
      _friendLinks.add(link);
    } catch (_) {
      _release(guard);
      _discard(raw);
    }
  }

  void _track(_TlsLink link) {
    if (_closed) {
      unawaited(link.close());
      throw StateError('closed');
    }
    _links.add(link);
  }

  /// A newcomer pushes out a waiting connection instead of being refused. First
  /// go those that are late: a friend is through within a few round trips. Among
  /// the others the choice is random, so whoever opens many sockets mostly hits
  /// their own. Always pushing out the oldest, or any socket that is still silent,
  /// would hit friends in the middle of their handshake.
  _Guard _admit(RawSocket raw) {
    final address = raw.remoteAddress.address;
    final sameAddress = _waiting.where((g) => g.address == address).toList();
    if (sameAddress.length >= Limits.preAuthPerAddress) _evictOneOf(sameAddress);
    if (_waiting.length >= Limits.preAuthTotal) _evictOneOf(_waiting);
    final guard = _Guard(raw, address, _preAuthTimeout);
    _waiting.add(guard);
    return guard;
  }

  void _evictOneOf(List<_Guard> guards) {
    final late = guards.where((g) => g.isLate).toList();
    final from = late.isEmpty ? guards : late;
    final victim = from[_random.nextInt(from.length)];
    _waiting.remove(victim);
    victim.abort();
  }

  void _release(_Guard guard) {
    guard.release();
    _waiting.remove(guard);
  }

  @override
  Future<FriendLink> dial(Endpoint endpoint, {required Uint8List certDer}) async {
    final (tls, raw, der) = await _connect(
      endpoint,
      _context(),
      (der) => sameBytes(der, certDer),
    );
    final link = _TlsLink(tls, raw, Limits.maxFrameBytes, _links.remove,
        peerCertDer: der, outbound: true);
    _track(link);
    return link;
  }

  @override
  Future<(Link, Uint8List)> dialPairing(
    Endpoint endpoint, {
    required Fingerprint fingerprint,
  }) async {
    final (tls, raw, der) = await _connect(
      endpoint,
      _context(present: false),
      (der) => sameBytes(fingerprintOf(der).codeUnits, fingerprint.codeUnits),
    );
    final link = _TlsLink(tls, raw, Limits.maxPairingFrameBytes, _links.remove);
    _track(link);
    return (link as Link, der);
  }

  Future<(RawSecureSocket, RawSocket, Uint8List)> _connect(
    Endpoint endpoint,
    SecurityContext context,
    bool Function(Uint8List der) accept,
  ) async {
    if (_closed) throw StateError('closed');
    final raw = await RawSocket.connect(
      InternetAddress(endpoint.host),
      endpoint.port,
      timeout: _preAuthTimeout,
    );
    final guard = _Guard(raw, '', _preAuthTimeout);
    _dialling.add(guard);
    try {
      if (_closed) throw StateError('closed');
      final tls = await guard.race(RawSecureSocket.secure(
        raw,
        context: context,
        onBadCertificate: (c) => accept(c.der),
      ));
      // The callback only runs when normal validation fails, so check again.
      final der = tls.peerCertificate?.der;
      if (der == null || !accept(der)) throw const ProtocolException('pin');
      return (tls, raw, Uint8List.fromList(der));
    } catch (_) {
      _discard(raw);
      rethrow;
    } finally {
      guard.release();
      _dialling.remove(guard);
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _server?.close();
    for (final g in [..._waiting, ..._dialling]) {
      g.abort();
    }
    _waiting.clear();
    await Future.wait([for (final l in _links.toList()) l.close()]);
    unawaited(_friendLinks.close());
    unawaited(_pairingLinks.close());
  }
}

bool _sameCerts(List<Uint8List> a, List<Uint8List> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!sameBytes(a[i], b[i])) return false;
  }
  return true;
}

void _discard(RawSocket raw) {
  // Closing an already closed socket is fine; its errors have no reader.
  unawaited(raw.close().then<void>((_) {}, onError: (Object _) {}));
}

/// Closes a socket whose peer has not proved itself in time.
class _Guard {
  _Guard(this._raw, this.address, Duration limit) {
    _timer = Timer(limit, abort);
  }
  final RawSocket _raw;
  final String address;
  final _aborted = Completer<Never>();
  final _age = Stopwatch()..start();
  late final Timer _timer;
  StreamSubscription<RawSocketEvent>? events;
  bool _spoke = false;

  bool get isLate => _age.elapsedMilliseconds > (_spoke ? 3000 : 500);

  /// Waits for the start of the peer's TLS hello, which TLS must then be given.
  Future<Uint8List> firstBytes() {
    final bytes = Completer<Uint8List>();
    void fail([Object? _]) {
      if (!bytes.isCompleted) bytes.completeError(const ProtocolException('no-hello'));
    }

    events = _raw.listen((event) {
      if (event == RawSocketEvent.read && !bytes.isCompleted) {
        final data = _raw.read();
        if (data == null || data.isEmpty) return;
        if (data.first != 0x16) return fail(); // not a TLS handshake
        _spoke = true;
        _raw.readEventsEnabled = false; // whatever follows belongs to TLS
        bytes.complete(data);
      } else if (event == RawSocketEvent.readClosed || event == RawSocketEvent.closed) {
        fail();
      }
    }, onError: fail, onDone: fail);
    return bytes.future;
  }

  Future<T> race<T>(Future<T> work) {
    // The loser's late error must not become an unhandled exception.
    unawaited(work.then<void>((_) {}, onError: (Object _) {}));
    return Future.any([work, _aborted.future]);
  }

  void abort() {
    release();
    _discard(_raw);
    if (!_aborted.isCompleted) {
      _aborted.future.ignore();
      _aborted.completeError(const ProtocolException('pre-auth-limit'));
    }
  }

  void release() => _timer.cancel();
}

class _TlsLink implements FriendLink {
  _TlsLink(
    this._tls,
    this._raw,
    int maxFrameBytes,
    this._onClosed, {
    this._peerCertDer,
    this.outbound = false,
  })  : _decoder = FrameDecoder(maxFrameBytes: maxFrameBytes),
        _maxFrameBytes = maxFrameBytes {
    _frames = StreamController<Frame>(
      onListen: _start,
      onPause: () => _tls.readEventsEnabled = false,
      onResume: () {
        if (!_done.isCompleted) _tls.readEventsEnabled = true;
      },
      onCancel: close,
    );
    _tls.readEventsEnabled = false;
    _tls.writeEventsEnabled = false;
  }

  static const _maxQueuedBytes = 1024 * 1024;

  final RawSecureSocket _tls;
  final RawSocket _raw;
  final void Function(_TlsLink) _onClosed;
  final Uint8List? _peerCertDer;
  final FrameDecoder _decoder;
  final int _maxFrameBytes;
  final _done = Completer<void>();
  final _outbox = Queue<Uint8List>();
  int _outboxBytes = 0;
  int _sentOfFirst = 0;
  bool _closing = false;
  late final StreamController<Frame> _frames;
  void Function()? onFirstFrame;

  @override
  final bool outbound;
  @override
  Uint8List get peerCertDer => _peerCertDer!;
  @override
  late final Fingerprint peer = fingerprintOf(_peerCertDer!);
  @override
  Stream<Frame> get frames => _frames.stream;
  @override
  Future<void> get done => _done.future;

  void _start() {
    _tls.listen(
      (event) {
        switch (event) {
          case RawSocketEvent.read:
            _read();
          case RawSocketEvent.write:
            _flush();
          case RawSocketEvent.readClosed:
          case RawSocketEvent.closed:
            _finish();
        }
      },
      onError: (Object _) => _finish(),
      onDone: _finish,
      cancelOnError: true,
    );
    _tls.readEventsEnabled = true;
    _flush();
  }

  void _read() {
    try {
      final data = _tls.read();
      if (data == null || _closing) return;
      for (final frame in _decoder.add(data)) {
        onFirstFrame?.call();
        onFirstFrame = null;
        _frames.add(frame);
      }
      // An error behind valid frames is reported by the next call.
      _decoder.add(Uint8List(0));
    } on ProtocolException catch (e) {
      _frames.addError(e);
      _finish();
    } catch (_) {
      _finish();
    }
  }

  @override
  void send(Frame frame) {
    if (_closing || _done.isCompleted) return;
    final bytes = encodeFrame(frame);
    if (bytes.length > _maxFrameBytes + 4) throw const ProtocolException('frame-size');
    _outbox.add(bytes);
    _outboxBytes += bytes.length;
    if (_outboxBytes > _maxQueuedBytes) {
      _finish(); // the peer stopped reading
      return;
    }
    _flush();
  }

  void _flush() {
    if (_done.isCompleted) return;
    try {
      while (_outbox.isNotEmpty) {
        final first = _outbox.first;
        final n = _tls.write(first, _sentOfFirst);
        _sentOfFirst += n;
        if (_sentOfFirst < first.length) {
          _tls.writeEventsEnabled = true;
          return;
        }
        _outbox.removeFirst();
        _outboxBytes -= first.length;
        _sentOfFirst = 0;
      }
      if (_closing) _finish();
    } catch (_) {
      _finish();
    }
  }

  /// Sends what is queued, then closes; a peer that stops reading is cut off.
  @override
  Future<void> close() async {
    if (_done.isCompleted) return;
    _closing = true;
    _flush();
    if (!_done.isCompleted) Timer(const Duration(seconds: 1), _finish);
    return done;
  }

  void _finish() {
    if (_done.isCompleted) return;
    _done.complete();
    _onClosed(this);
    unawaited(_tls
        .close()
        .timeout(const Duration(seconds: 2))
        .then<void>((_) {}, onError: (Object _) {})
        .whenComplete(() => _discard(_raw)));
    unawaited(_frames.close());
  }
}
