import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';

import 'ephemeral_id.dart';
import 'packet_codec.dart';

/// The key agreement two phones run over an already-open BLE connection, and
/// the short code the humans compare to check nobody got in the middle of it.
///
/// ## Why this exists at all
///
/// The QR code was the key exchange. Showing a secret on your own screen to
/// someone standing next to you is an *out-of-band* channel — an attacker needs
/// line of sight to the glass — and that is what made simply printing the
/// session key acceptable. Discovery by Bluetooth scan has no such channel:
/// everything both phones say travels over the same radio anyone else in the
/// room can hear, so a key sent that way is a key that has been published.
///
/// So the key is never sent. Each phone generates an X25519 pair, they trade
/// public keys, and both derive the same shared secret independently. A passive
/// listener records both public keys and learns nothing from them.
///
/// ## Why there is a code for the humans to read
///
/// X25519 alone stops the eavesdropper and not the impostor. Nothing in the
/// exchange says *whose* public key arrived, so someone running a modified app
/// can sit in the middle, agree one key with each side, and relay — and both
/// screens look perfect. This is the standard attack on unauthenticated key
/// agreement and the standard fix is what Bluetooth's own pairing calls numeric
/// comparison: derive a short code from the transcript, show it on both phones,
/// and let the two people confirm it matches.
///
/// The attacker in the middle holds two *different* shared secrets, so the two
/// codes cannot agree — they would have to find a second transcript hashing to
/// the same four digits, in the seconds the screen is up, against two people
/// looking at each other. Four digits is weak as a key and entirely sufficient
/// as a live comparison nobody can retry.
///
/// **The code is worthless if the users are not actually asked to compare it.**
/// It is not a progress indicator. See `PairConfirmScreen`.
class PairHandshake {
  /// Length of an X25519 public key, bytes. Fixed by the curve.
  static const int publicKeyLength = 32;

  /// Digits in the comparison code.
  ///
  /// Four, matching Bluetooth's own numeric comparison, because the security
  /// here does not come from the length. An attacker gets one attempt, in real
  /// time, in front of two people who are about to say a number out loud; the
  /// cost of a sixth digit is paid by every honest user on every pairing, and it
  /// buys defence against a retry that cannot happen.
  static const int codeDigits = 4;

  static final X25519 _x25519 = X25519();

  /// Generates a fresh key pair for one pairing attempt.
  ///
  /// Never reused across attempts. A pair reused after a failed handshake would
  /// let someone who watched the first attempt correlate it with the second,
  /// and the whole point of the exchange is that watching it teaches nothing.
  static Future<SimpleKeyPair> generateKeyPair() => _x25519.newKeyPair();

  static Future<Uint8List> publicKeyBytes(SimpleKeyPair pair) async =>
      Uint8List.fromList((await pair.extractPublicKey()).bytes);

  /// Derives the session key and the comparison code from our pair and the
  /// peer's public key.
  ///
  /// Throws [PacketFormatException] on a public key of the wrong length, which
  /// is the shape a truncated or foreign frame arrives in.
  static Future<PairResult> derive({
    required SimpleKeyPair ours,
    required Uint8List theirPublicKey,
  }) async {
    if (theirPublicKey.length != publicKeyLength) {
      throw PacketFormatException(
        'public key is ${theirPublicKey.length} bytes, need $publicKeyLength',
      );
    }

    final ourPublic = await publicKeyBytes(ours);

    // Rejected before the curve sees it. An all-zero public key produces the
    // all-zero shared secret whatever our private key is, so accepting one lets
    // anyone in range fix the session key to a value they already know. This is
    // the small-order point check every X25519 protocol needs and the one thing
    // here that is a real vulnerability rather than a robustness nicety.
    if (theirPublicKey.every((b) => b == 0)) {
      throw const PacketFormatException(
        'peer offered the all-zero public key, which fixes the shared secret',
      );
    }

    final shared = await _x25519.sharedSecretKey(
      keyPair: ours,
      remotePublicKey:
          SimplePublicKey(theirPublicKey, type: KeyPairType.x25519),
    );
    final sharedBytes = Uint8List.fromList(await shared.extractBytes());

    // Both public keys go into the hash alongside the secret, sorted so the two
    // phones feed the same bytes in the same order without needing to have
    // agreed who is first. Binding the transcript is what stops a relay from
    // pairing the two halves of its attack under one code — the secret alone
    // would not, since the attacker knows both of its own secrets.
    final transcript = _sorted(ourPublic, theirPublicKey);

    return PairResult(
      key: SessionKey(
        Uint8List.fromList(
          sha256.convert([...sharedBytes, ..._label('key'), ...transcript]).bytes,
        ),
      ),
      code: _code(
        sha256.convert([...sharedBytes, ..._label('code'), ...transcript]).bytes,
      ),
    );
  }

  /// The two public keys concatenated in a canonical order.
  static List<int> _sorted(Uint8List a, Uint8List b) {
    for (var i = 0; i < publicKeyLength; i++) {
      if (a[i] != b[i]) {
        return a[i] < b[i] ? [...a, ...b] : [...b, ...a];
      }
    }
    // Identical public keys. Cannot happen between two honest phones — it means
    // our own frame was reflected back — and the ordering is irrelevant either
    // way, so this simply avoids a special case rather than handling one.
    return [...a, ...b];
  }

  /// Domain separation, so the session key and the code are not two names for
  /// the same hash of the same input.
  ///
  /// Without it the code shown on screen would be a prefix of a hash the key is
  /// also derived from — a small leak, and one that costs four bytes to not
  /// have.
  static List<int> _label(String purpose) => 'ofl-pair-$purpose'.codeUnits;

  /// Four digits from the first four bytes of [digest].
  ///
  /// Taken as one 32-bit number modulo 10^4 rather than a digit per byte: byte
  /// values are 0..255, so `byte % 10` is very slightly biased toward the low
  /// digits, and a code that is subtly non-uniform is a code that is subtly
  /// easier to guess.
  static String _code(List<int> digest) {
    final n = (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) |
        digest[3];
    final modulus = _pow10(codeDigits);
    return (n % modulus).toString().padLeft(codeDigits, '0');
  }

  static int _pow10(int n) {
    var out = 1;
    for (var i = 0; i < n; i++) {
      out *= 10;
    }
    return out;
  }
}

/// What a completed key agreement produces.
class PairResult {
  /// The shared secret both phones now hold. Identical on both ends, and never
  /// transmitted by either.
  final SessionKey key;

  /// The digits shown to both users to confirm no one is in the middle.
  final String code;

  const PairResult({required this.key, required this.code});

  /// Redacted: this is the class most likely to end up in a debug print, and it
  /// holds the only secret in the app.
  @override
  String toString() => 'PairResult(code: $code, key: <redacted>)';
}
