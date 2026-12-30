import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../api.dart';
import '../elapsed.dart';
import '../identity/cert_builder.dart';
import '../identity/fingerprint.dart';
import '../protocol/invite_codec.dart';

/// Turns an invite into a pair of unverified contacts.
///
/// The invite's secret only earns the right to ask. A contact is saved after the
/// user approved it and the joiner proved, with a mutual TLS connection, that it
/// holds the key of the certificate it sent.
class DefaultPairingService implements PairingService {
  DefaultPairingService({
    required SecureTransport transport,
    required this._store,
    required DeviceCert identity,
    required this._ownName,
    required this._ownEndpoints,
    Duration approvalTimeout = Limits.approvalTimeout,
    this._provisionalTtl = const Duration(seconds: 60),
    Duration answerGrace = const Duration(seconds: 10),
    this._welcomeTimeout = const Duration(seconds: 10),
    Duration Function()? monotonic,
    Random? random,
  })  : _transport = transport,
        _ownCert = identity.certDer,
        _approvalTimeout = approvalTimeout,
        _answerTimeout = approvalTimeout + answerGrace,
        _now = monotonic ?? elapsedWithSleep(),
        _random = random ?? Random.secure() {
    transport.pairingLinks.listen(_serve);
    _store.changes.listen((fingerprint) {
      // Removing a friend also withdraws an approval they have not used yet.
      if (_store.friend(fingerprint) == null) _provisional.remove(fingerprint);
    });
  }

  final SecureTransport _transport;
  final Store _store;
  final Uint8List _ownCert;
  final String Function() _ownName;
  final List<Endpoint> Function() _ownEndpoints;
  final Duration _approvalTimeout;
  final Duration _provisionalTtl;
  final Duration _answerTimeout;
  final Duration _welcomeTimeout;
  final Duration Function() _now;
  final Random _random;

  static const _maxInvites = 2;

  final _requests = StreamController<PairingRequest>.broadcast();
  final _provisional = <Fingerprint, _Provisional>{};
  final _invites = <_LiveInvite>[]; // oldest first
  _Request? _pending;

  // ------------------------------------------------------------- inviter

  @override
  Stream<PairingRequest> get requests => _requests.stream;

  @override
  String createInvite({required Duration ttl, required List<Endpoint> endpoints}) {
    if (ttl <= Duration.zero || ttl > Limits.linkInviteTtl) {
      throw ArgumentError('invite lifetime');
    }
    final secret = Uint8List.fromList(List.generate(16, (_) => _random.nextInt(256)));
    final text = encodeInvite(Invite(
      fingerprint: fingerprintOf(_ownCert),
      secret: secret,
      endpoints: endpoints,
    ));
    _invites.removeWhere((i) => _now() >= i.deadline);
    if (_invites.length >= _maxInvites) _invites.removeAt(0);
    _invites.add(_LiveInvite(text, sha256.convert(secret).bytes, _now() + ttl));
    return text;
  }

  @override
  void cancelInvite(String text) => _invites.removeWhere((i) => i.text == text);

  void _serve(Link link) {
    var first = true;
    _Request? request;
    void end() {
      request?._expire();
      unawaited(link.close());
    }

    link.frames.listen(
      (frame) {
        // Frames that were already queued still arrive after a refusal, so this
        // also limits each connection to one guess.
        if (!first) return end();
        first = false;
        try {
          request = _redeem(link, frame);
        } catch (_) {
          end();
        }
      },
      onError: (Object _) => end(),
      onDone: end,
    );
  }

  /// Synchronous on purpose: no other link can run between the check of the
  /// invite and its removal.
  _Request? _redeem(Link link, Frame frame) {
    if (frame is! PairRequestFrame) {
      unawaited(link.close());
      return null;
    }
    // While another request waits for the user, an invite is not used up.
    if (_pending != null ||
        !_consumeInvite(frame.secret) ||
        !_isUsableCert(frame.certDer)) {
      _refuse(link, PairRefusal.invalid);
      return null;
    }
    final request = _pending = _Request(this, link, frame);
    link.send(const PairPendingFrame());
    _requests.add(request);
    return request;
  }

  bool _consumeInvite(Uint8List secret) {
    final hash = sha256.convert(secret).bytes;
    final at = _invites.indexWhere((i) => sameBytes(hash, i.secretHash));
    // Wrong guesses change nothing: 128 bits cannot be guessed, and a limit
    // would let any stranger cancel every invite.
    return at >= 0 && _now() < _invites.removeAt(at).deadline;
  }

  /// A certificate that does not parse would make every later handshake fail,
  /// because the transport loads all trusted certificates each time.
  bool _isUsableCert(Uint8List der) {
    if (der.isEmpty || der.length > Limits.maxCertBytes || sameBytes(der, _ownCert)) {
      return false;
    }
    try {
      SecurityContext(withTrustedRoots: false)
          .setTrustedCertificatesBytes(DeviceCert.certToPem(der).codeUnits);
      return true;
    } catch (_) {
      return false;
    }
  }

  void _refuse(Link link, PairRefusal reason) {
    link.send(PairRefusedFrame(reason));
    unawaited(link.close());
  }

  void _accept(Link link, PairRequestFrame frame) {
    final fingerprint = fingerprintOf(frame.certDer);
    // Before the answer: the joiner dials back as soon as it arrives.
    _provisional[fingerprint] = _Provisional(frame, _now() + _provisionalTtl);
    try {
      link.send(PairAcceptedFrame(name: _ownName(), endpoints: _ownEndpoints()));
    } catch (_) {
      _provisional.remove(fingerprint);
    }
    unawaited(link.close());
  }

  @override
  List<Uint8List> get provisionalCerts {
    _provisional.removeWhere((_, p) => _now() >= p.deadline);
    return [for (final p in _provisional.values) p.frame.certDer];
  }

  @override
  bool promote(Uint8List certDer) {
    if (!provisionalCerts.any((c) => sameBytes(c, certDer))) return false;
    final fingerprint = fingerprintOf(certDer);
    final frame = _provisional.remove(fingerprint)!.frame;
    try {
      // The frame came from whoever had the code, who need not own the
      // certificate. A friend tells us new endpoints on the link itself.
      if (_store.friend(fingerprint) != null) return false;
      _store.addContact(
        certDer: frame.certDer,
        name: frame.name,
        endpoints: frame.endpoints,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  // -------------------------------------------------------------- joiner

  @override
  Future<Friend> join(String inviteText) async {
    try {
      final invite = _readInvite(inviteText);
      final (endpoint, link, certDer) = await _reach(invite);
      final accepted = await _ask(link, invite.secret);
      await _proveKey(endpoint, certDer);
      final known = accepted.endpoints;
      return _store.addContact(
        certDer: certDer,
        name: accepted.name,
        endpoints: known.contains(endpoint)
            ? known
            : [...known.take(Limits.maxEndpoints - 1), endpoint],
      );
    } on JoinException {
      rethrow;
    } catch (_) {
      throw const JoinException(JoinFailure.failed);
    }
  }

  Invite _readInvite(String text) {
    try {
      final invite = decodeInvite(text);
      if (invite.fingerprint != fingerprintOf(_ownCert)) return invite;
    } on ProtocolException {
      // Reported below, without the codec's details.
    }
    throw const JoinException(JoinFailure.invalidInvite);
  }

  /// The first endpoint where a server proves the invite's fingerprint.
  Future<(Endpoint, Link, Uint8List)> _reach(Invite invite) async {
    for (final endpoint in invite.endpoints) {
      try {
        final (link, certDer) =
            await _transport.dialPairing(endpoint, fingerprint: invite.fingerprint);
        return (endpoint, link, certDer);
      } catch (_) {
        continue;
      }
    }
    throw const JoinException(JoinFailure.unreachable);
  }

  Future<PairAcceptedFrame> _ask(Link link, Uint8List secret) =>
      _converse(link, _answerTimeout, (next) async {
        link.send(PairRequestFrame(
          secret: secret,
          certDer: _ownCert,
          name: _ownName(),
          endpoints: _ownEndpoints(),
        ));
        final first = await next();
        final answer = first is PairPendingFrame ? await next() : first;
        if (answer is PairRefusedFrame) {
          throw JoinException(switch (answer.reason) {
            PairRefusal.invalid => JoinFailure.refused,
            PairRefusal.declined => JoinFailure.declined,
          });
        }
        if (first is PairPendingFrame && answer is PairAcceptedFrame) return answer;
        throw const JoinException(JoinFailure.failed);
      });

  /// Connecting proves nothing in TLS 1.3; only the welcome shows that the
  /// inviter accepted our certificate.
  Future<void> _proveKey(Endpoint endpoint, Uint8List certDer) async {
    final link = await _transport.dial(endpoint, certDer: certDer);
    await _converse(link, _welcomeTimeout, (next) async {
      if (await next() is! WelcomeFrame) throw const JoinException(JoinFailure.failed);
    });
  }

  /// Runs [talk] and closes [link] when it ends or [limit] has passed. Closing
  /// ends the frame stream, after which `next` returns null.
  Future<T> _converse<T>(
    Link link,
    Duration limit,
    Future<T> Function(Future<Frame?> Function() next) talk,
  ) async {
    final frames = StreamIterator(link.frames);
    final timer = Timer(limit, () => unawaited(link.close()));
    try {
      return await talk(() async => await frames.moveNext() ? frames.current : null);
    } finally {
      timer.cancel();
      unawaited(link.close());
    }
  }
}

class _LiveInvite {
  _LiveInvite(this.text, this.secretHash, this.deadline);
  final String text;
  final List<int> secretHash;
  final Duration deadline;
}

class _Provisional {
  const _Provisional(this.frame, this.deadline);
  final PairRequestFrame frame;
  final Duration deadline;
}

/// Open for as long as it is the service's pending request.
class _Request implements PairingRequest {
  _Request(this._service, this._link, this._frame)
      : _deadline = _service._now() + _service._approvalTimeout {
    _timer = Timer(_service._approvalTimeout, _expire);
  }

  final DefaultPairingService _service;
  final Link _link;
  final PairRequestFrame _frame;
  final Duration _deadline;
  final _expired = Completer<void>();
  late final Timer _timer;

  @override
  String get name => _frame.name;
  @override
  Future<void> get expired => _expired.future;

  @override
  void approve() {
    if (_settleInTime()) _service._accept(_link, _frame);
  }

  @override
  void decline() {
    if (_settleInTime()) _service._refuse(_link, PairRefusal.declined);
  }

  bool _settleInTime() {
    // A suspended app can deliver the tap before the overdue timer.
    if (_service._now() >= _deadline) _expire();
    return _settle();
  }

  void _expire() {
    if (!_settle()) return;
    _expired.complete();
    unawaited(_link.close());
  }

  bool _settle() {
    if (!identical(_service._pending, this)) return false;
    _service._pending = null;
    _timer.cancel();
    return true;
  }
}
