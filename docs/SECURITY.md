# CampusP2P security requirements

## Attackers
| Attacker | Stopped | Reduced | Not stopped |
|---|---|---|---|
| Stranger on campus | Reading, impersonation | Connection floods | Finding the port, bandwidth floods |
| Hostile device on the same LAN | Reading, impersonation | UPnP spoofing | Deleting or redirecting port mappings |
| Network admin, active MITM | Reading or altering content | - | Blocking; seeing who, when, how much |
| Malicious friend | Access to other chats | Spam | Keeping or sharing what you send them |
| Stolen phone | Reading the database offline | Risk while locked | An unlocked or rooted phone |
| Intercepted invite link | Reuse; chatting before numbers match | - | Being added as an unverified contact |

Also accepted in this release: a stranger who finds the port sees the device's permanent certificate, so they can recognise the same device at another address, but not its name or friends; a verified friend can fill storage with messages until they are deleted; contact names appear in notifications; before Android 13 the recent-apps list can show an open chat; while a stranger opens many hundreds of connections a second, friends may only get in after several tries (messages wait and are not lost); an approved contact can cause small disk writes by reconnecting; the port also listens on mobile data and hotspot interfaces, with the same checks.

Recorded traffic is not claimed to resist a future quantum computer. The identity key is in app memory while the app runs.

## Owner's decision
Until a user confirms that the 60-digit safety numbers match, that contact is **unverified** and the app neither sends nor accepts messages or calls with it. This is enforced in core code, not only in the UI. Each side confirms for itself.

## Requirements and negative tests
| ID | Requirement | Negative test |
|---|---|---|
| SEC-01 | TLS 1.3 only | TLS 1.2 client is refused |
| SEC-02 | Client pins the server certificate | Swapped server certificate: nothing is sent |
| SEC-03 | Unknown client certificates refused | Random self-signed certificate fails |
| SEC-04 | Exact DER match on both sides | Certificate signed by a friend's key fails |
| SEC-05 | No certificate means pairing only | A chat frame closes the connection |
| SEC-06 | No public roots trusted | `withTrustedRoots` is false; CA-issued certificate fails |
| SEC-07 | Works with a wrong clock | 1971 and 2045 clocks connect |
| SEC-08 | `welcome` needed before sending | Withheld welcome: message stays queued |
| SEC-09 | Invite is single-use | Two parallel redemptions: one wins |
| SEC-10 | Invite expiry is monotonic | Clock set back: still expires; deep sleep counts |
| SEC-11 | Pairing proves key possession | Joiner sending someone else's certificate never becomes a friend |
| SEC-12 | Inviter must approve | Declined or unanswered: nothing saved |
| SEC-13 | Every new contact starts unverified, and unverified contacts cannot exchange messages in either direction | Send is refused by core; an incoming message is not stored, shown or acknowledged |
| SEC-14 | A changed key is never accepted automatically | Same name, new key: a separate unverified contact, old one untouched |
| SEC-15 | Removing a friend is immediate | Live session closes; new session fails |
| SEC-16 | The sender is the TLS identity | A sender field in a frame is rejected |
| SEC-17 | Replayed message IDs are ignored | Same ID twice: one message, acknowledged twice |
| SEC-18 | Pre-auth limits: 256 total, 128 per address, 10 s, 4 KB; a newcomer evicts a waiting connection, first one that is late (silent for 0.5 s, or not through the handshake after 3 s), otherwise a random one | 100 silent sockets, or 100 new ones a second: a friend still connects; strangers that send a byte do not push out friends about to speak |
| SEC-19 | Length checked before allocation; 64 KB frames, 16 KB text | 4 GB prefix: closed, no allocation |
| SEC-20 | Parser survives garbage | Fuzzing never throws anything but the protocol error |
| SEC-21 | (calls) Media fingerprint enforced | Altered fingerprint: no media |
| SEC-22 | (calls) Unsafe SDP refused | `a=crypto` or SHA-1 fails |
| SEC-23 | (calls) No capture before accept | Microphone off while ringing |
| SEC-24 | Database encrypted | Plain SQLite cannot open it; startup fails if the cipher is missing |
| SEC-25 | No plaintext key fallback | Secure storage fails: app refuses to start |
| SEC-26 | No backups | Manifest excludes cloud backup and device transfer |
| SEC-27 | (files) Paths contained | `../../x` and `CON` stay inside |
| SEC-28 | (files) Size enforced | Extra bytes: aborted and deleted |
| SEC-29 | UPnP hygiene: gateway only, no redirects, 64 KB replies, no entities, escaped values, random port, finite lease, foreign mappings untouched | Spoofed gateway ignored; foreign mapping kept |
| SEC-30 | Clean logs | Planted secrets are absent |

SEC-21, 22, 23, 27 and 28 belong to the next release.
