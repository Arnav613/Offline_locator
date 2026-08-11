import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'ephemeral_id.dart';

/// What a phone puts in its advertisement while it is discoverable, and how a
/// scanner tells that apart from a paired phone's rotating tag.
///
/// ## The constraint that shapes this
///
/// A legacy BLE advertisement carries 31 bytes and the 128-bit service UUID
/// eats 18 of them. On top of that the two platforms disagree about where the
/// remaining bytes may go: Android puts them in service data in the scan
/// response, and iOS **cannot advertise service data at all**, so on that side
/// they travel as the local name. Both encodings are already read on both ends —
/// see `BleHandler.peerId(from:)`, which exists because an iPhone reading only
/// its own encoding could never see an Android peer.
///
/// So there is room for a name and not much else, and nothing here may assume
/// the advert survived intact.
///
/// ## Why the discriminator is the length
///
/// A paired phone advertises exactly [EphemeralId.length] bytes — six — of
/// nonce and authentication tag. A discoverable phone advertises this. The
/// scanner has to tell them apart from the bytes alone.
///
/// A marker byte is the obvious answer and it cannot work: the ephemeral ID
/// begins with a *random* nonce byte, so no value can be reserved without
/// making one nonce in 256 undecodable — a pair who would then silently fail to
/// find each other, occasionally, for no reason anyone could reproduce.
///
/// Length is free of that problem. This payload is a version byte, a token and
/// a name, so it is never six bytes long by construction: the encoder pads a
/// name too short to clear the boundary. That is the only reason [minLength]
/// exists.
class DiscoveryPayload {
  /// Layout version. Bump on **any** change to what follows it.
  static const int version = 1;

  /// Shortest payload emitted, bytes.
  ///
  /// Chosen so an encoded payload can never collide with [EphemeralId.length].
  /// Seven rather than six, and a short name is padded up to it rather than
  /// sent as-is — an unnamed discoverable phone would otherwise encode to
  /// exactly one byte and be indistinguishable from nothing at all.
  static const int minLength = EphemeralId.length + 1;

  /// Longest payload emitted, bytes.
  ///
  /// Thirteen, and the number is forced rather than chosen. Android carries this
  /// as service data in the 31-byte scan response, and a service-data AD
  /// structure spends one byte on its length, one on its type, and **sixteen
  /// repeating the 128-bit service UUID** — which leaves thirteen. A payload
  /// over that does not truncate; the advertisement simply fails to start, and
  /// the phone is invisible with nothing on screen to say why.
  ///
  ///     31 - 1 (length) - 1 (type) - 16 (UUID) = 13
  ///
  /// iOS is the looser of the two here — the payload travels as a hex local
  /// name, which the stack will spill into the scan response — so Android sets
  /// the budget for both.
  ///
  /// Twelve bytes of name is short, and it does not have to be enough to *name*
  /// someone: the full name arrives over the connection immediately afterwards
  /// ([PeerNameFrame]). It only has to be enough to recognise a friend in a
  /// list long enough to tap them.
  static const int maxLength = 13;

  /// Bytes of random token, after the version byte.
  ///
  /// ## Why a phone needs to recognise its own advertisement
  ///
  /// Some Android scanners report the device's own advertisement back to it —
  /// observed on an A55, and already guarded against on the paired path in
  /// `LinkManager`. Here the symptom is worse than a wasted connection attempt:
  /// the user is offered *themselves* as a person to pair with.
  ///
  /// ## Why the name cannot do that job
  ///
  /// The obvious filter is "drop any advertisement identical to the one we are
  /// sending", and it is quietly wrong. Two people called Arnav produce byte-
  /// identical payloads, so each would be invisible to the other — a pair who
  /// simply cannot find each other, for a reason neither could ever guess.
  ///
  /// Two random bytes fix that for the cost of two characters of name. They are
  /// not an identity and are not meant to be: they last one pairing screen,
  /// they are never persisted, and a one-in-65536 collision costs a wrongly
  /// hidden row on a screen the user can back out of and re-enter.
  static const int tokenBytes = 2;

  /// Name bytes carried, after the version byte and the token.
  static const int maxNameBytes = maxLength - 1 - tokenBytes;

  /// This phone's token for the current pairing attempt.
  final Uint8List token;

  final String name;

  const DiscoveryPayload({required this.token, required this.name});

  /// A token for one pairing attempt.
  ///
  /// [Random.secure] is deliberate even though this is not a secret: the
  /// default [Random] is seeded, so two phones that launched the app in the
  /// same second could draw the same token and hide each other.
  static Uint8List newToken({Random? random}) {
    final rng = random ?? Random.secure();
    return Uint8List.fromList(
      List<int>.generate(tokenBytes, (_) => rng.nextInt(256)),
    );
  }

  /// Whether this payload came from the phone holding [ourToken].
  bool isFrom(Uint8List ourToken) {
    if (token.length != ourToken.length) return false;
    for (var i = 0; i < token.length; i++) {
      if (token[i] != ourToken[i]) return false;
    }
    return true;
  }

  /// Whether [payload] is a discovery advert rather than a paired phone's tag.
  ///
  /// Length alone, deliberately. This is asked of every advertisement from every
  /// device in the room, so it must be cheap and must never throw.
  static bool looksLikeDiscovery(Uint8List payload) =>
      payload.length >= minLength &&
      payload.length <= maxLength &&
      payload[0] == version;

  /// Where the name starts, after the version byte and the token.
  static const int _nameOffset = 1 + tokenBytes;

  Uint8List encode() {
    final body = _fit(name.trim());

    // Padded with zeros to clear the ephemeral-ID length rather than sent
    // short. A trailing NUL is stripped on decode, so a one-character name
    // survives the round trip unchanged.
    final used = _nameOffset + body.length;
    final out = Uint8List(used < minLength ? minLength : used);
    out[0] = version;
    out.setRange(1, _nameOffset, token);
    out.setRange(_nameOffset, used, body);
    return out;
  }

  /// Reads an advertisement, or null when it is not one of ours.
  ///
  /// Null rather than an exception, because the caller is looping over every
  /// device in a crowded room. Those are not errors; they are simply not us.
  static DiscoveryPayload? decode(Uint8List payload) {
    if (!looksLikeDiscovery(payload)) return null;

    // Zero bytes are padding, never part of a name: UTF-8 never encodes a NUL
    // inside a multi-byte sequence, so stripping them cannot damage a character.
    var end = payload.length;
    while (end > _nameOffset && payload[end - 1] == 0) {
      end--;
    }

    final name = utf8
        .decode(payload.sublist(_nameOffset, end), allowMalformed: true)
        // A name cut mid-character by the byte limit arrives with a replacement
        // character on the end. Dropping it is better than showing it: the list
        // is for recognising a friend, and a stray glyph reads as corruption.
        .replaceAll('�', '')
        .trim();

    return DiscoveryPayload(
      token: Uint8List.sublistView(payload, 1, _nameOffset),
      name: name,
    );
  }

  /// The longest prefix of [text] fitting [maxNameBytes], cut between runes.
  ///
  /// Same rule and same reasoning as [PeerNameFrame]: slicing UTF-8 at a byte
  /// offset breaks anything outside ASCII.
  static Uint8List _fit(String text) {
    final runes = text.runes.toList();
    var end = runes.length;
    while (end > 0) {
      final bytes = utf8.encode(String.fromCharCodes(runes.take(end)));
      if (bytes.length <= maxNameBytes) return Uint8List.fromList(bytes);
      end--;
    }
    return Uint8List(0);
  }

  @override
  String toString() => 'DiscoveryPayload("$name")';
}
