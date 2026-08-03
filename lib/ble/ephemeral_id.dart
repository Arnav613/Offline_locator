import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// The secret the two phones share, established once at pairing.
///
/// Never transmitted, never written to a log, and destroyed when the session
/// ends. Everything else in this file is derived from it.
class SessionKey {
  static const int length = 32;

  final Uint8List bytes;

  SessionKey(this.bytes) {
    if (bytes.length != length) {
      throw ArgumentError('Session key must be $length bytes, got ${bytes.length}');
    }
  }

  /// Generates a fresh key from the platform's cryptographic RNG.
  ///
  /// [Random.secure] specifically — the default [Random] is a seeded PRNG and
  /// would make every session key on a given device guessable from any other.
  factory SessionKey.generate() {
    final rng = Random.secure();
    return SessionKey(
      Uint8List.fromList(List<int>.generate(length, (_) => rng.nextInt(256))),
    );
  }

  /// Reconstructs a key from its pairing representation.
  factory SessionKey.fromBase64(String encoded) =>
      SessionKey(Uint8List.fromList(base64Decode(encoded)));

  /// How the key travels between phones at pairing — a QR code in Phase 4.
  String toBase64() => base64Encode(bytes);

  @override
  String toString() => 'SessionKey(<$length bytes, redacted>)';
}

/// The rotating identifier a phone puts in its BLE advertisement.
///
/// ## Why not a timestamp-derived ID
///
/// The obvious scheme — `HMAC(key, currentTimeSlot)`, as used by contact-tracing
/// protocols — needs both phones to agree on the time. These phones are
/// **offline by definition**, their sensor clocks have arbitrary origins, and
/// their wall clocks can differ by minutes with no network to reconcile them. A
/// pair whose clocks straddle a slot boundary would simply never recognise each
/// other, and the failure would look exactly like being out of range.
///
/// ## The scheme actually used
///
/// The advertiser picks a random [nonce] and broadcasts it alongside a short
/// authentication [tag]:
///
/// ```text
///   payload = nonce (2 bytes) || HMAC-SHA256(key, nonce)[0..3] (4 bytes)
/// ```
///
/// A listener recomputes the tag from the nonce with its own copy of the key
/// and compares. **No shared clock, no shared counter, no state at all** — a
/// phone that has just rebooted recognises its partner on the first
/// advertisement it hears.
///
/// Rotation is then simply "pick a new nonce", which the link manager does on
/// its own schedule without needing the peer to agree.
///
/// ## What this does and does not protect
///
/// It stops a passive observer from **linking** sightings: the payload changes
/// on every rotation and reveals nothing without the key. It is deliberately
/// *not* an authenticated channel — a 4-byte tag has a 1-in-4-billion collision
/// chance per advertisement, which is ample for "is this my friend's phone" and
/// nowhere near enough to secure the packets themselves. Packet-level
/// authentication is a separate concern and is not claimed here.
class EphemeralId {
  static const int nonceLength = 2;
  static const int tagLength = 4;

  /// Total advertised length. Kept small on purpose: a 128-bit service UUID
  /// already consumes 18 of the 31 bytes available in a legacy advertisement,
  /// and iOS in particular is unforgiving about overflow.
  static const int length = nonceLength + tagLength;

  const EphemeralId._();

  /// Builds an advertisement payload for [key] using a fresh random nonce.
  static Uint8List generate(SessionKey key, {Random? random}) {
    final rng = random ?? Random.secure();
    final nonce = Uint8List.fromList(
      List<int>.generate(nonceLength, (_) => rng.nextInt(256)),
    );
    return _payload(key, nonce);
  }

  /// Rebuilds the payload for a known [nonce]. Exposed for tests and for
  /// reproducing an advertisement seen in a log.
  static Uint8List forNonce(SessionKey key, Uint8List nonce) {
    if (nonce.length != nonceLength) {
      throw ArgumentError('Nonce must be $nonceLength bytes');
    }
    return _payload(key, nonce);
  }

  /// Whether [payload] was produced by a holder of [key].
  ///
  /// Returns false rather than throwing on a malformed payload: the radio will
  /// surface advertisements from every unrelated device in the room, and those
  /// are not errors, they are simply not us.
  static bool matches(SessionKey key, Uint8List payload) {
    if (payload.length != length) return false;
    final nonce = Uint8List.sublistView(payload, 0, nonceLength);
    final expected = _tag(key, nonce);
    return _constantTimeEquals(
      expected,
      Uint8List.sublistView(payload, nonceLength, length),
    );
  }

  static Uint8List _payload(SessionKey key, Uint8List nonce) {
    final out = Uint8List(length);
    out.setRange(0, nonceLength, nonce);
    out.setRange(nonceLength, length, _tag(key, nonce));
    return out;
  }

  static Uint8List _tag(SessionKey key, Uint8List nonce) {
    final mac = Hmac(sha256, key.bytes).convert(nonce).bytes;
    return Uint8List.fromList(mac.sublist(0, tagLength));
  }

  /// Compares without an early exit.
  ///
  /// The timing signal here is genuinely tiny, but the alternative costs
  /// nothing and the habit is worth keeping: a comparison that returns early
  /// leaks how many leading bytes were right, which is exactly the primitive
  /// needed to forge a tag one byte at a time.
  static bool _constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}
