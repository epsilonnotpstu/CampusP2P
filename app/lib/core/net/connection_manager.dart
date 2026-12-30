import 'dart:async';
import 'dart:io' show SocketException;
import 'dart:math';
import 'dart:typed_data';

import '../api.dart';
import '../identity/fingerprint.dart';
import '../protocol/frame_codec.dart';
import 'friend_session.dart';

export 'friend_session.dart' show ConnectionLimits;

/// Keeps one working link to every reachable friend.
class DefaultConnectionManager implements ConnectionManager {
  DefaultConnectionManager({
    required this._transport,
    required this._store,
    required this._pairing,
    required this._self,
    this._limits = const ConnectionLimits(),
    this._mayDial = _always,
    Random? random,
    Stopwatch? clock,
  })  : _random = random ?? Random.secure(),
        _clock = (clock ?? Stopwatch())..start();

  static bool _always() => true;

  static const _maxInboundPerFriend = 2;
  static const _maxFriendsDialled = 6;
  static const _answeredTries = 20;

  final SecureTransport _transport;
  final Store _store;
  final PairingService _pairing;
  final Fingerprint _self;
  final ConnectionLimits _limits;

  /// False while dialling would leave through the wrong network. When it turns
  /// true, [setOwnEndpoints] must be called to start again.
  final bool Function() _mayDial;
  final Random _random;
  final Stopwatch _clock;

  final _presence = StreamController<Fingerprint>.broadcast();
  final _peers = <Fingerprint, _Peer>{};
  final _waitingToDial = <_Peer>{}; // in order of request
  int _dialling = 0;
  List<Endpoint> _own = const [];
  StreamSubscription<Fingerprint>? _changes;
  bool _started = false;
  bool _stopped = false;

  @override
  Stream<Fingerprint> get presence => _presence.stream;

  @override
  bool isOnline(Fingerprint friend) => _peers[friend]?.active != null;

  @override
  bool peerReady(Fingerprint friend) => _peers[friend]?.active?.peerReady ?? false;

  @override
  Future<void> start() async {
    if (_started || _stopped) throw StateError('already started or stopped');
    _started = true;
    // Never cancelled: a link that arrives after stop() must still be closed.
    // The subscription ends with the transport.
    _transport.friendLinks.listen(_acceptInbound, onError: (Object _) {});
    _changes = _store.changes.listen(_storeChanged);
    for (final friend in _store.friends()) {
      _dialSoon(_peerFor(friend));
    }
  }

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    final peers = _peers.values.toList();
    _peers.clear();
    _waitingToDial.clear();
    unawaited(_changes?.cancel());
    unawaited(_presence.close());
    await Future.wait([for (final peer in peers) _dismantle(peer)]);
  }

  @override
  void sendMessage(Fingerprint friend, String text) {
    if (_store.friend(friend)?.verified != true) throw const NotVerifiedException();
    // Refuse now what could never be sent; the id does not matter here.
    encodeFrame(MessageFrame(id: '0' * 32, text: text));
    _store.queueOutgoing(friend, text);
    if (!_started || _stopped) return;
    final peer = _peers[friend];
    if (peer == null) return; // _storeChanged is about to dial this friend
    peer.active?.flush();
    _redial(peer);
  }

  @override
  void setVerified(Fingerprint friend, bool verified) {
    _store.setVerified(friend, verified);
    final peer = _peers[friend];
    if (peer == null) return;
    for (final session in peer.sessions.toList()) {
      session.announceReady();
      if (verified && session.missedMessages) {
        // The peer still waits for acknowledgements of what we dropped. Storing
        // later messages from this link would put them in the wrong order; on a
        // new link the peer starts again from the oldest.
        unawaited(session.close());
      } else {
        session.flush();
      }
    }
    _redial(peer);
  }

  @override
  Future<void> removeFriend(Fingerprint friend) async {
    try {
      _store.removeFriend(friend);
    } finally {
      await _forget(friend);
    }
  }

  @override
  void setOwnEndpoints(List<Endpoint> endpoints) {
    final before = _own;
    _own = List.unmodifiable(endpoints.toSet().take(Limits.maxEndpoints));
    for (final peer in _peers.values.toList()) {
      if (!_sameEndpoints(before, _own)) {
        for (final session in peer.sessions.toList()) {
          session.announceEndpoints();
        }
      }
      _redial(peer);
    }
  }

  @override
  void probeLinks() {
    for (final peer in _peers.values.toList()) {
      for (final session in peer.sessions.toList()) {
        session.probe();
      }
    }
  }

  // ---------------------------------------------------------------- friends

  _Peer _peerFor(Friend friend) => _peers.putIfAbsent(
      friend.fingerprint, () => _Peer(friend.fingerprint, friend.endpoints));

  /// Contacts are also added and changed by pairing, without telling us.
  void _storeChanged(Fingerprint fingerprint) {
    if (_stopped) return;
    final Friend? friend;
    try {
      friend = _store.friend(fingerprint);
    } catch (_) {
      return; // the next change or dial reads it again
    }
    if (friend == null) {
      unawaited(_forget(fingerprint));
      return;
    }
    final isNew = !_peers.containsKey(fingerprint);
    final peer = _peerFor(friend);
    if (isNew || !_sameEndpoints(peer.endpoints, friend.endpoints)) {
      peer.endpoints = friend.endpoints;
      _redial(peer);
    }
  }

  Future<void> _forget(Fingerprint fingerprint) async {
    final peer = _peers.remove(fingerprint);
    if (peer == null) return;
    _waitingToDial.remove(peer);
    final closed = _dismantle(peer);
    _showPresence(peer);
    await closed;
  }

  /// Ends everything that belongs to a peer already taken out of [_peers].
  Future<void> _dismantle(_Peer peer) {
    peer.gone = true;
    peer.active = null;
    peer.retry?.cancel();
    peer.probe?.cancel();
    final attempt = peer.attempt;
    if (attempt != null) _endAttempt(peer, attempt);
    return Future.wait([for (final s in peer.sessions.toList()) s.close()]);
  }

  void _showPresence(_Peer peer) {
    final now = (peer.active != null, peer.active?.peerReady ?? false);
    if (_stopped || now == peer.shown) return;
    peer.shown = now;
    _presence.add(peer.fingerprint);
  }

  // ------------------------------------------------------------------ links

  void _acceptInbound(FriendLink link) {
    try {
      if (!_stopped) _pairing.promote(link.peerCertDer);
      _open(link);
    } catch (_) {
      unawaited(closeLink(link));
    }
  }

  void _open(FriendLink link) {
    final friend = _stopped ? null : _store.friend(link.peer);
    if (friend == null || !sameBytes(friend.certDer, link.peerCertDer)) {
      unawaited(closeLink(link));
      return;
    }
    final peer = _peerFor(friend);
    // Our own dials are limited by having one attempt per friend.
    if (!link.outbound &&
        peer.sessions.where((s) => !s.link.outbound).length >= _maxInboundPerFriend) {
      unawaited(closeLink(link));
      return;
    }
    final session = FriendSession(
      link: link,
      store: _store,
      limits: _limits,
      clock: _clock,
      ownEndpoints: () => _own,
      onEstablished: (s) => _established(peer, s),
      onTraffic: (s) => _traffic(peer, s),
      onEnded: (s) => _ended(peer, s),
    );
    peer.sessions.add(session);
    session.start();
  }

  void _established(_Peer peer, FriendSession session) {
    if (peer.active == null) {
      _activate(peer, session);
    } else {
      _compareLinks(peer);
    }
  }

  void _activate(_Peer peer, FriendSession session) {
    peer.active = session;
    _showPresence(peer);
    session.startSending();
  }

  /// Both sides must keep the same one of two links, so the choice depends only
  /// on who dialled. The other link stays until the preferred one has shown a
  /// sign of life: it may be a leftover from before the friend changed networks,
  /// and an answer also proves that the friend has finished setting it up.
  void _compareLinks(_Peer peer) {
    peer.probe?.cancel();
    peer.preferred = null;
    final links = peer.sessions.where((s) => s.established);
    if (links.length < 2) return;
    final preferred = peer.preferred = _preferredOf(peer, links);
    peer.probe = Timer(_limits.probeTimeout, preferred.close);
    preferred.ping();
  }

  FriendSession _preferredOf(_Peer peer, Iterable<FriendSession> oldestFirst) {
    final ours = _self.compareTo(peer.fingerprint) < 0;
    return oldestFirst.reduce((older, newer) {
      if (older.link.outbound == newer.link.outbound) return newer;
      return older.link.outbound == ours ? older : newer;
    });
  }

  void _traffic(_Peer peer, FriendSession session) {
    if (session == peer.preferred) {
      peer.probe?.cancel();
      peer.preferred = null;
      if (session != peer.active) _activate(peer, session);
      for (final other in peer.sessions.toList()) {
        if (other != session && other.established) unawaited(other.close());
      }
    }
    _showPresence(peer);
  }

  void _ended(_Peer peer, FriendSession session) {
    peer.sessions.remove(session);
    if (peer.gone) return;
    if (session == peer.active) {
      peer.active = null;
      final others = peer.sessions.where((s) => s.established);
      if (others.isNotEmpty) _activate(peer, _preferredOf(peer, others));
      _showPresence(peer);
    }
    _compareLinks(peer);
    if (peer.sessions.isNotEmpty) return;
    // A friend that accepts and drops us at once must not cause a tight loop.
    if (session.establishedFor >= _limits.minBackoff) {
      _redial(peer);
    } else {
      _dialLater(peer, answered: true);
    }
  }

  // ---------------------------------------------------------------- dialling

  /// Dials without waiting for the backoff, which starts over.
  void _redial(_Peer peer) {
    peer.failures = 0;
    _dialSoon(peer);
  }

  void _dialLater(_Peer peer, {bool answered = false}) {
    if (_stopped || peer.gone) return;
    var longest = _limits.maxBackoff.inMicroseconds;
    // Not for good: the friend may have removed us, or somebody else lives there.
    if (answered && peer.failures < _answeredTries) {
      longest = min(longest, _limits.answeredBackoff.inMicroseconds);
    }
    final step = _limits.minBackoff.inMicroseconds * pow(2, min(++peer.failures, 30));
    final limit = min(step, longest).toDouble();
    // Between half of the limit and all of it, so that two sides drift apart.
    final wait = limit / 2 * (1 + _random.nextDouble());
    peer.retry?.cancel();
    peer.retry = Timer(Duration(microseconds: wait.round()), () => _dialSoon(peer));
  }

  void _dialSoon(_Peer peer) {
    if (!_started || _stopped || peer.gone || peer.fingerprint == _self) return;
    if (peer.sessions.isNotEmpty || peer.attempt != null || !_mayDial()) return;
    peer.retry?.cancel();
    _waitingToDial.add(peer);
    _startDials();
  }

  void _startDials() {
    while (_dialling < _maxFriendsDialled && _waitingToDial.isNotEmpty) {
      final peer = _waitingToDial.first;
      _waitingToDial.remove(peer);
      if (peer.sessions.isNotEmpty) continue;
      try {
        final friend = _store.friend(peer.fingerprint);
        if (friend != null) _dial(peer, friend);
      } catch (_) {
        _dialLater(peer);
      }
    }
  }

  void _dial(_Peer peer, Friend friend) {
    // Another household can use the same private address as we do.
    final targets = friend.endpoints
        .where((e) => !_own.contains(e))
        .take(Limits.maxEndpoints)
        .toList();
    if (targets.isEmpty) return; // new endpoints on either side dial again
    final attempt = peer.attempt = _Attempt(targets.length);
    _dialling++;
    for (final endpoint in targets) {
      unawaited(_tryEndpoint(peer, attempt, endpoint, friend.certDer));
    }
  }

  Future<void> _tryEndpoint(
      _Peer peer, _Attempt attempt, Endpoint endpoint, Uint8List certDer) async {
    FriendLink? link;
    try {
      link = await _transport.dial(endpoint, certDer: certDer);
    } on SocketException {
      // Unreachable.
    } catch (_) {
      attempt.answered = true; // cut off, refused, or somebody else lives there now
    }
    attempt.open--;
    if (attempt.over) {
      // Another endpoint was faster, the friend was removed, or we stopped.
      if (link != null) unawaited(closeLink(link));
      return;
    }
    if (link == null) {
      if (attempt.open > 0) return;
      _endAttempt(peer, attempt);
      if (peer.sessions.isEmpty) _dialLater(peer, answered: attempt.answered);
      return;
    }
    _endAttempt(peer, attempt);
    try {
      _open(link);
    } catch (_) {
      unawaited(closeLink(link));
      if (peer.sessions.isEmpty) _dialLater(peer);
    }
  }

  void _endAttempt(_Peer peer, _Attempt attempt) {
    attempt.over = true;
    peer.attempt = null;
    _dialling--;
    _startDials();
  }
}

bool _sameEndpoints(List<Endpoint> a, List<Endpoint> b) =>
    a.length == b.length && a.toSet().containsAll(b);

/// One round of dialling all endpoints of one friend.
class _Attempt {
  _Attempt(this.open);
  int open;
  bool over = false;
  bool answered = false;
}

class _Peer {
  _Peer(this.fingerprint, this.endpoints);
  final Fingerprint fingerprint;

  /// As last seen in the store, to notice changes.
  List<Endpoint> endpoints;
  final sessions = <FriendSession>[]; // oldest first

  /// The established link that carries our messages.
  FriendSession? active;

  /// The link to keep once it has shown that it works. Null unless there are
  /// several.
  FriendSession? preferred;
  Timer? probe;
  Timer? retry;
  _Attempt? attempt;
  int failures = 0;
  (bool, bool) shown = (false, false);
  bool gone = false;
}
