/// Contracts between the core modules. Owned by the lead; helpers do not edit.
///
/// Identity is always the certificate fingerprint. Names are display text only.
library;

import 'dart:io';
import 'dart:typed_data';

/// SHA-256 of a certificate's DER bytes, as 64 lowercase hex characters.
typedef Fingerprint = String;

abstract final class Limits {
  static const maxFrameBytes = 64 * 1024;
  static const maxPairingFrameBytes = 4 * 1024;
  static const maxTextBytes = 16 * 1024; // UTF-8
  static const maxNameChars = 64; // code points; a Bangla letter often takes two
  static const maxEndpoints = 4;
  static const maxCertBytes = 1024;
  // Everybody behind one router shares an address, so the second is not small.
  static const preAuthTotal = 256;
  static const preAuthPerAddress = 128;
  static const preAuthTimeout = Duration(seconds: 10);
  static const qrInviteTtl = Duration(minutes: 5);
  static const linkInviteTtl = Duration(minutes: 30);
  static const approvalTimeout = Duration(minutes: 2);
}

/// The peer broke the protocol. [code] is a fixed identifier, never peer data.
class ProtocolException implements Exception {
  const ProtocolException(this.code);
  final String code;
  @override
  String toString() => 'ProtocolException($code)';
}

/// Raised when core is asked to exchange messages with an unverified contact.
class NotVerifiedException implements Exception {
  const NotVerifiedException();
}

/// A numeric IPv4 address and port. Host names are never accepted.
class Endpoint {
  Endpoint(this.host, this.port) {
    final a = InternetAddress.tryParse(host);
    // Compare with the parsed bytes: dart:io ignores text after a NUL.
    if (a == null ||
        a.type != InternetAddressType.IPv4 ||
        a.rawAddress.join('.') != host) {
      throw const ProtocolException('endpoint-host');
    }
    final b = a.rawAddress;
    if (b[0] == 0 || b[0] >= 224) throw const ProtocolException('endpoint-host');
    if (port < 1 || port > 65535) throw const ProtocolException('endpoint-port');
  }
  final String host;
  final int port;

  @override
  bool operator ==(Object other) =>
      other is Endpoint && other.host == host && other.port == port;
  @override
  int get hashCode => Object.hash(host, port);

  /// Deliberately hides the address so that it cannot leak into logs.
  @override
  String toString() => 'Endpoint(hidden)';
}

// ---------------------------------------------------------------- protocol

/// One decoded protocol message. Wire format: 4-byte big-endian length, then a
/// UTF-8 JSON object `{"t": type, ...}`. Unknown types, unknown keys, missing
/// keys and wrong value types are all protocol errors.
sealed class Frame {
  const Frame();
}

/// First frame each side sends on a friend link, after it has checked the
/// peer's certificate. Nothing else may be sent before the peer's welcome
/// arrives. [ready] is true when the sender has verified the receiver.
class WelcomeFrame extends Frame {
  const WelcomeFrame({required this.ready});
  final bool ready;
}

/// Sent when the sender's verified state for this peer changes.
class ReadyFrame extends Frame {
  const ReadyFrame({required this.ready});
  final bool ready;
}

class MessageFrame extends Frame {
  const MessageFrame({required this.id, required this.text});

  /// 32 lowercase hex characters, random.
  final String id;
  final String text;
}

class AckFrame extends Frame {
  const AckFrame(this.id);
  final String id;
}

/// Where the sender can currently be reached. Replaces the earlier list.
class EndpointsFrame extends Frame {
  const EndpointsFrame(this.endpoints);
  final List<Endpoint> endpoints;
}

class PingFrame extends Frame {
  const PingFrame();
}

class PongFrame extends Frame {
  const PongFrame();
}

/// Only valid on a pairing link, from joiner to inviter.
class PairRequestFrame extends Frame {
  const PairRequestFrame({
    required this.secret,
    required this.certDer,
    required this.name,
    required this.endpoints,
  });
  final Uint8List secret; // 16 bytes
  final Uint8List certDer;
  final String name;
  final List<Endpoint> endpoints;
}

/// The secret was right; the inviter's user is being asked.
class PairPendingFrame extends Frame {
  const PairPendingFrame();
}

class PairAcceptedFrame extends Frame {
  const PairAcceptedFrame({required this.name, required this.endpoints});
  final String name;
  final List<Endpoint> endpoints;
}

enum PairRefusal { invalid, declined }

/// `invalid` covers wrong, used and expired secrets without saying which.
class PairRefusedFrame extends Frame {
  const PairRefusedFrame(this.reason);
  final PairRefusal reason;
}

// --------------------------------------------------------------- transport

/// A TLS 1.3 connection whose limits and framing are already enforced.
abstract interface class Link {
  /// Single-subscription. Ends when the link closes; a protocol violation
  /// closes the link and arrives as a [ProtocolException] error first.
  Stream<Frame> get frames;
  void send(Frame frame);
  Future<void> close();
  Future<void> get done;
}

/// Mutually authenticated: the peer's certificate is exactly [peerCertDer].
abstract interface class FriendLink implements Link {
  Uint8List get peerCertDer;
  Fingerprint get peer;
  bool get outbound;
}

abstract interface class SecureTransport {
  /// Starts listening and returns the bound port.
  Future<int> listen({InternetAddress? address, int port = 0});

  /// Peers that presented a certificate which is exactly one of the trusted ones.
  Stream<FriendLink> get friendLinks;

  /// Peers without a certificate. They may only send one [PairRequestFrame].
  /// The first frame must arrive before the pre-auth deadline.
  Stream<Link> get pairingLinks;

  /// Connects to a friend and pins [certDer] exactly.
  Future<FriendLink> dial(Endpoint endpoint, {required Uint8List certDer});

  /// Connects without a client certificate and pins the invite's fingerprint.
  /// Returns the link and the inviter's full certificate.
  Future<(Link, Uint8List)> dialPairing(
    Endpoint endpoint, {
    required Fingerprint fingerprint,
  });

  Future<void> close();
}

// ------------------------------------------------------------------- store

class Friend {
  const Friend({
    required this.fingerprint,
    required this.certDer,
    required this.name,
    required this.endpoints,
    required this.verified,
  });
  final Fingerprint fingerprint;
  final Uint8List certDer;
  final String name;
  final List<Endpoint> endpoints;
  final bool verified;
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.friend,
    required this.outgoing,
    required this.text,
    required this.shownAt,
    required this.delivered,
  });
  final String id;
  final Fingerprint friend;
  final bool outgoing;
  final String text;

  /// Local wall clock when stored. Display only; order comes from the database.
  final DateTime shownAt;

  /// Outgoing only: the friend acknowledged it.
  final bool delivered;
}

/// Encrypted local database. Synchronous; each call is one transaction.
abstract interface class Store {
  /// Emits the affected friend after each committed change.
  Stream<Fingerprint> get changes;

  List<Friend> friends();
  Friend? friend(Fingerprint fingerprint);

  /// Adds an unverified contact. If this exact certificate already exists, only
  /// its endpoints change: name, verified state and messages are untouched.
  Friend addContact({
    required Uint8List certDer,
    required String name,
    required List<Endpoint> endpoints,
  });
  void setVerified(Fingerprint fingerprint, bool verified);
  void setEndpoints(Fingerprint fingerprint, List<Endpoint> endpoints);
  void rename(Fingerprint fingerprint, String name);

  /// Deletes the contact and all its messages.
  void removeFriend(Fingerprint fingerprint);

  /// Throws [NotVerifiedException] for an unverified contact.
  ChatMessage queueOutgoing(Fingerprint friend, String text);

  /// Undelivered outgoing messages, oldest first; all of them without a [limit].
  List<ChatMessage> pending(Fingerprint friend, {int limit});
  void markDelivered(Fingerprint friend, String id);

  /// False if this id from this friend is already stored. Throws
  /// [NotVerifiedException] for an unverified contact.
  bool storeIncoming(Fingerprint friend, String id, String text);

  /// Newest [limit] messages in display order.
  List<ChatMessage> messages(Fingerprint friend, {int limit = 200});

  String? setting(String key);
  void setSetting(String key, String value);
  void close();
}

/// Platform key storage. Implementations throw rather than fall back.
abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

// ----------------------------------------------------------------- pairing

class Invite {
  const Invite({
    required this.fingerprint,
    required this.secret,
    required this.endpoints,
  });
  final Fingerprint fingerprint;
  final Uint8List secret; // 16 bytes
  final List<Endpoint> endpoints;
}

/// A joiner with a valid secret is waiting for the user's decision.
abstract interface class PairingRequest {
  String get name;
  void approve();
  void decline();

  /// Completes when the joiner leaves or the approval time runs out.
  Future<void> get expired;
}

enum JoinFailure { unreachable, invalidInvite, refused, declined, failed }

class JoinException implements Exception {
  const JoinException(this.reason);
  final JoinFailure reason;
}

abstract interface class PairingService {
  /// At most two invites work at a time, such as a link that was sent and the QR
  /// code on the screen. A third replaces the oldest.
  String createInvite({required Duration ttl, required List<Endpoint> endpoints});
  void cancelInvite(String invite);
  Stream<PairingRequest> get requests;

  /// Approved joiners that have not yet proved possession of their key.
  List<Uint8List> get provisionalCerts;

  /// Called when a mutually authenticated link from [certDer] arrives. If it is
  /// provisional and not a contact yet, saves it unverified and returns true.
  bool promote(Uint8List certDer);

  /// Runs the joiner's side and returns the saved unverified contact.
  /// Throws [JoinException].
  Future<Friend> join(String inviteText);
}

// ----------------------------------------------------------------- network

class NetworkInfo {
  const NetworkInfo({required this.localAddress, required this.gateway});
  final InternetAddress localAddress;
  final InternetAddress gateway;
}

/// Null when there is no usable Wi-Fi or Ethernet network.
typedef NetworkInfoProvider = Future<NetworkInfo?> Function();

enum PortMapStatus { off, searching, mapped, noNetwork, noUpnp, refused }

class PortMapState {
  const PortMapState(this.status, {this.external, this.local});
  final PortMapStatus status;

  /// Address friends in other halls can dial. After a failed renewal it stays
  /// until the router's lease ends, because the port is still open.
  final Endpoint? external;

  /// Address friends on the same router can dial.
  final Endpoint? local;
}

/// Keeps one TCP port open on the home router while running.
abstract interface class PortMapper {
  PortMapState get state;
  Stream<PortMapState> get states;
  Future<void> start(int localPort);

  /// Re-reads the network and maps again, for example after Wi-Fi changes.
  Future<void> refresh();

  /// Removes our own mapping.
  Future<void> stop();
}

// ------------------------------------------------------------- connections

abstract interface class ConnectionManager {
  Future<void> start();
  Future<void> stop();
  bool isOnline(Fingerprint friend);

  /// Emits a friend whose online state or readiness changed.
  Stream<Fingerprint> get presence;

  /// True when the friend is online and has verified us too.
  bool peerReady(Fingerprint friend);

  /// Queues and sends as soon as possible. Throws [NotVerifiedException].
  void sendMessage(Fingerprint friend, String text);

  /// Records the user's confirmation that the safety numbers match.
  void setVerified(Fingerprint friend, bool verified);

  /// Deletes the friend and closes its link at once.
  Future<void> removeFriend(Fingerprint friend);

  /// Our reachable addresses changed; tell connected friends and redial.
  void setOwnEndpoints(List<Endpoint> endpoints);

  /// Finds out quickly which links did not survive a sleep.
  void probeLinks();
}
