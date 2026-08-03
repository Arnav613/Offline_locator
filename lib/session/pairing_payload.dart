import 'dart:convert';
import 'dart:typed_data';

import '../ble/ephemeral_id.dart';

/// Raised when a scanned code is not one of ours, or is damaged.
class PairingPayloadException implements Exception {
  final String message;
  const PairingPayloadException(this.message);

  @override
  String toString() => message;
}

/// What travels between the two phones at pairing, as the contents of one QR
/// code.
///
/// ## Format
///
/// ```text
///   ofl1:<key>:<name>
/// ```
///
/// where `<key>` is the 32-byte session key in unpadded base64url and `<name>`
/// is the displaying user's chosen name, percent-encoded. Text rather than
/// binary, because a QR scanner hands back a string and a text payload is one a
/// human can read out over the phone when the camera will not focus.
///
/// ## Why it is versioned
///
/// A camera pointed at a crowded table will read posters, receipts and other
/// apps' codes. The prefix is what lets a scan be *rejected* rather than
/// mis-parsed into a 32-byte key that is not a key, which would pair the phone
/// with nothing and then fail as "your friend is out of range" for the rest of
/// the night.
///
/// It is also the hook for changing this later: a phone on an old build must
/// say "update the app", not silently derive a different secret from the same
/// bytes. Both sides of that comparison are one string, so it costs four
/// characters.
///
/// ## What it is not
///
/// It is not authenticated and does not need to be. The threat model for
/// showing a QR code on your own screen to a friend standing next to you is a
/// shoulder-surfer, and the mitigation for that is the code being on screen for
/// seconds rather than any property of these bytes. What it *does* protect is
/// everything afterwards: nothing identifying is broadcast, because the
/// advertisement carries only a rotating tag derived from this key.
class PairingPayload {
  /// The freshly generated shared secret.
  final SessionKey key;

  /// What the phone displaying the code calls its owner. Shown to the scanner
  /// so the pairing has a name on it; never transmitted over BLE afterwards.
  final String name;

  const PairingPayload({required this.key, this.name = ''});

  /// Current format tag. Bump on any change to what follows it.
  static const String scheme = 'ofl1';

  /// The string to render as a QR code.
  String encode() {
    final k = base64Url.encode(key.bytes).replaceAll('=', '');
    return '$scheme:$k:${Uri.encodeComponent(name)}';
  }

  /// Parses a scanned string.
  ///
  /// Throws [PairingPayloadException] with a message written for the user
  /// rather than for a log: whatever went wrong, they are standing in front of
  /// a phone holding another phone, and the only useful distinctions are "that
  /// is not this app's code", "that is an older version of this app" and "try
  /// again".
  static PairingPayload decode(String raw) {
    final text = raw.trim();
    final parts = text.split(':');
    if (parts.length < 2 || !parts.first.startsWith('ofl')) {
      throw const PairingPayloadException(
          'That is not a pairing code for this app.');
    }
    if (parts.first != scheme) {
      throw const PairingPayloadException(
          'That code was made by a different version of the app. Update both '
          'phones and pair again.');
    }

    final Uint8List bytes;
    try {
      // Restore the padding base64Url.decode insists on but QR payloads are
      // better off without.
      final k = parts[1];
      final padded = k.padRight((k.length + 3) & ~3, '=');
      bytes = base64Url.decode(padded);
    } catch (_) {
      throw const PairingPayloadException(
          'That pairing code is damaged. Show it again and rescan.');
    }
    if (bytes.length != SessionKey.length) {
      throw const PairingPayloadException(
          'That pairing code is incomplete. Show it again and rescan.');
    }

    // Everything after the second colon is the name, rejoined: a name is free
    // text and may well contain one.
    final name = parts.length > 2 ? parts.sublist(2).join(':') : '';
    return PairingPayload(
      key: SessionKey(bytes),
      name: _decodeName(name),
    );
  }

  static String _decodeName(String encoded) {
    try {
      return Uri.decodeComponent(encoded).trim();
    } catch (_) {
      // A name that will not decode is not worth failing a pairing over.
      return '';
    }
  }

  /// Redacted: the key is the whole secret, and this class is the one most
  /// likely to end up in a debug print.
  @override
  String toString() => 'PairingPayload($scheme, name: "$name", key: <redacted>)';
}
