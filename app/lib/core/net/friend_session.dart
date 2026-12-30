import 'dart:async';
import 'dart:math';

import '../api.dart';

/// Timing and rate limits of the connection layer. Tests shorten them.
class ConnectionLimits {
  const ConnectionLimits({
    this.welcomeTimeout = const Duration(seconds: 10),
    this.pingInterval = const Duration(seconds: 25),
    this.idleTimeout = const Duration(seconds: 60),
    this.maxLinkAge = const Duration(minutes: 60),
    this.probeTimeout = const Duration(seconds: 5),
    this.minBackoff = const Duration(seconds: 2),
    this.maxBackoff = const Duration(minutes: 5),
    this.answeredBackoff = const Duration(seconds: 20),
    this.endpointInterval = const Duration(seconds: 5),
    this.burst = 60,
    this.perSecond = 10,
  });

  final Duration welcomeTimeout;
  final Duration pingInterval;
  final Duration idleTimeout;
  final Duration maxLinkAge;

  /// How long the preferred one of two links may take to show that it works.
  final Duration probeTimeout;
  final Duration minBackoff;
  final Duration maxBackoff;

  /// The longest wait when somebody answered but the link did not come about.
  /// The friend is probably there, with strangers crowding the door.
  final Duration answeredBackoff;

  /// A peer's new endpoints are stored at most this often.
  final Duration endpointInterval;

  /// What a peer may send us on one link.
  final int burst;
  final double perSecond;

  /// What we allow ourselves. A stalled network can deliver a full window and a
  /// full burst at once, so both together must stay below the peer's [burst].
  int get ownBurst => burst * 5 ~/ 12;
  double get ownPerSecond => perSecond * 0.8;
}

class TokenBucket {
  TokenBucket(this._burst, this._perSecond, this._clock)
      : _tokens = _burst.toDouble(),
        _filledAt = _clock.elapsed;

  final int _burst;
  final double _perSecond;
  final Stopwatch _clock;
  double _tokens;
  Duration _filledAt;

  bool take() {
    _refill();
    if (_tokens < 1) return false;
    _tokens--;
    return true;
  }

  /// Takes a token even if that leaves a debt.
  void force() {
    _refill();
    _tokens--;
  }

  void _refill() {
    final now = _clock.elapsed;
    final seconds = (now - _filledAt).inMicroseconds / Duration.microsecondsPerSecond;
    _tokens = min(_burst.toDouble(), _tokens + seconds * _perSecond);
    _filledAt = now;
  }
}

/// Closes [link] and swallows its errors: nobody could act on them.
Future<void> closeLink(Link link) async {
  try {
    await link.close();
  } catch (_) {}
}

/// The protocol on one friend link. It never throws into its caller: whatever
/// goes wrong closes this link only.
class FriendSession {
  FriendSession({
    required this.link,
    required this._store,
    required ConnectionLimits limits,
    required Stopwatch clock,
    required this._ownEndpoints,
    required this.onEstablished,
    required this.onTraffic,
    required this.onEnded,
  })  : _limits = limits,
        _clock = clock,
        _incoming = TokenBucket(limits.burst, limits.perSecond, clock),
        _outgoing = TokenBucket(limits.ownBurst, limits.ownPerSecond, clock);

  final FriendLink link;
  final Store _store;
  final ConnectionLimits _limits;
  final Stopwatch _clock;
  final List<Endpoint> Function() _ownEndpoints;

  /// Both welcomes are done and our endpoints have been sent.
  final void Function(FriendSession) onEstablished;

  /// A valid frame after the welcome was handled.
  final void Function(FriendSession) onTraffic;

  /// Called once, whoever closed the link.
  final void Function(FriendSession) onEnded;

  final TokenBucket _incoming;
  final TokenBucket _outgoing;

  /// Sent on this link and not acknowledged yet.
  final _inFlight = <String>{};
  final _unsendable = <String>{};
  Duration? _establishedAt;
  bool _ended = false;
  bool _sending = false;
  bool _announcedReady = false;
  bool _peerReady = false;
  bool _missedMessages = false;
  Timer? _deadline, _ping, _age, _refill, _endpointPause;
  List<Endpoint>? _latestEndpoints;

  bool get established => _establishedAt != null;
  bool get peerReady => _peerReady;

  /// We dropped a message because the friend was not verified.
  bool get missedMessages => _missedMessages;

  Duration get establishedFor {
    final since = _establishedAt;
    return since == null ? Duration.zero : _clock.elapsed - since;
  }

  bool get _verified => _store.friend(link.peer)?.verified ?? false;

  void start() => _guard(() {
        _deadline = Timer(_limits.welcomeTimeout, close);
        _announcedReady = _verified;
        _send(WelcomeFrame(ready: _announcedReady));
        link.frames.listen(
          (frame) => _guard(() => _receive(frame)),
          onError: (Object _) => close(),
          onDone: close,
        );
      });

  /// From now on this is the link that carries our messages.
  void startSending() {
    _sending = true;
    flush();
  }

  /// Sends queued messages as far as verification, window and rate allow.
  void flush() => _guard(() {
        if (!_sending || !_peerReady || !_verified) return;
        // Enough to fill the window; a long queue is not read again for every ack.
        final enough = _inFlight.length + _unsendable.length + _limits.ownBurst;
        for (final message in _store.pending(link.peer, limit: enough)) {
          final id = message.id;
          if (_inFlight.contains(id) || _unsendable.contains(id)) continue;
          if (_inFlight.length >= _limits.ownBurst) return; // an ack continues
          if (!_outgoing.take()) {
            _refill ??= Timer(
              Duration(microseconds: 1000000 ~/ _limits.ownPerSecond),
              () {
                _refill = null;
                flush();
              },
            );
            return;
          }
          try {
            link.send(MessageFrame(id: id, text: message.text));
          } on ProtocolException {
            // One message that cannot be encoded must not block the others.
            _unsendable.add(id);
            continue;
          }
          _inFlight.add(id);
        }
      });

  /// Tells the peer if our verified state is not what we last told it.
  void announceReady() => _guard(() {
        final ready = _verified;
        if (!established || ready == _announcedReady) return;
        _announcedReady = ready;
        _send(ReadyFrame(ready: ready));
      });

  void announceEndpoints() => _guard(() {
        if (established) _send(EndpointsFrame(_ownEndpoints()));
      });

  void ping() => _guard(() => _send(const PingFrame()));

  /// Closes the link soon unless the peer answers. For use after a sleep, in
  /// which the usual timers stood still.
  void probe() => _guard(() {
        if (!established) return;
        _send(const PingFrame());
        _deadline?.cancel();
        _deadline = Timer(_limits.probeTimeout, close);
      });

  Future<void> close() {
    final closed = closeLink(link);
    if (!_ended) {
      _ended = true;
      for (final timer in [_deadline, _ping, _age, _refill, _endpointPause]) {
        timer?.cancel();
      }
      try {
        _storeEndpoints();
      } catch (_) {} // the friend may have been removed
      onEnded(this);
    }
    return closed;
  }

  void _guard(void Function() action) {
    if (_ended) return;
    try {
      action();
    } catch (_) {
      unawaited(close());
    }
  }

  void _send(Frame frame) {
    _outgoing.force();
    link.send(frame);
  }

  void _receive(Frame frame) {
    if (!established) {
      if (frame is! WelcomeFrame) throw const ProtocolException('no-welcome');
      _peerReady = frame.ready;
      _establishedAt = _clock.elapsed;
      _age = Timer(_limits.maxLinkAge, close);
      _expectTraffic();
      announceEndpoints();
      // The user may have decided while the peer's welcome was on its way.
      announceReady();
      if (!_ended) onEstablished(this);
      return;
    }
    // Acknowledgements we are waiting for are free. Otherwise a peer answering
    // our messages while sending its own would exceed the limit.
    final awaited = frame is AckFrame && _inFlight.remove(frame.id);
    if (!awaited && !_incoming.take()) throw const ProtocolException('rate');
    _expectTraffic();
    switch (frame) {
      case MessageFrame():
        _receiveMessage(frame);
      case AckFrame():
        if (awaited) {
          _store.markDelivered(link.peer, frame.id);
          flush();
        }
      case ReadyFrame():
        _peerReady = frame.ready;
        flush();
      case EndpointsFrame():
        if (frame.endpoints.isEmpty) break;
        _latestEndpoints = frame.endpoints;
        if (_endpointPause == null) {
          _storeEndpoints();
          _endpointPause = Timer(_limits.endpointInterval, () {
            _endpointPause = null;
            _guard(_storeEndpoints);
          });
        }
      case PingFrame():
        _send(const PongFrame());
      case PongFrame():
        break;
      case WelcomeFrame() ||
            PairRequestFrame() ||
            PairPendingFrame() ||
            PairAcceptedFrame() ||
            PairRefusedFrame():
        throw const ProtocolException('unexpected-frame');
    }
    if (!_ended) onTraffic(this);
  }

  /// Each write waits for the disk, so a peer must not cause many of them.
  void _storeEndpoints() {
    final latest = _latestEndpoints;
    _latestEndpoints = null;
    if (latest != null) _store.setEndpoints(link.peer, latest);
  }

  void _receiveMessage(MessageFrame frame) {
    if (!_verified) {
      _missedMessages = true;
      return;
    }
    _store.storeIncoming(link.peer, frame.id, frame.text);
    link.send(AckFrame(frame.id));
  }

  /// Restarts the idle clocks. Only received frames count: a send succeeds
  /// locally even when the peer is long gone.
  void _expectTraffic() {
    _deadline?.cancel();
    _deadline = Timer(_limits.idleTimeout, close);
    _ping?.cancel();
    _ping = Timer.periodic(_limits.pingInterval, (_) => ping());
  }
}
