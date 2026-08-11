import 'dart:convert';
import 'dart:typed_data';

import 'packet_codec.dart';

/// Wire format for the name a phone's owner goes by, carried as a
/// [ControlFrameType.peerName] control message.
///
/// **This is a wire format.** Same rules as [StatePacket], [GnssFrame] and
/// [RssiReportFrame]: [version] is checked on decode so a mismatched build is a
/// rejected frame rather than a peer called something made of replacement
/// characters.
///
/// Variable length — a version byte, then UTF-8 — which makes it the first frame
/// here that is not fixed width. That is fine and is what the control channel is
/// for: the reassembler already carries a fragment count, and a name is sent
/// once per connection rather than at a rate anything depends on.
///
/// ## Why it is truncated, and why in bytes rather than characters
///
/// A control message is capped at 272 bytes by the 4-bit fragment index (see
/// [ControlFrameCodec]), so *some* limit exists whether or not one is chosen.
/// [maxNameBytes] is far below it, because the name is display text in a fixed
/// space and a peer sending two hundred bytes of it is either confused or
/// hostile — neither is worth sixteen fragments at the MTU floor.
///
/// The cut is made on a **character** boundary and measured in bytes, which is
/// the part that is easy to get wrong. Slicing UTF-8 at a byte offset lands
/// mid-sequence for anything outside ASCII and produces a name ending in a
/// broken code point; a name in Devanagari or an emoji in a name is not an edge
/// case in an app whose whole premise is two friends in a city. So the string is
/// shortened by runes until its encoding fits.
class PeerNameFrame {
  /// Layout version. Bump on **any** change to what follows it.
  static const int version = 1;

  /// Longest name carried, in UTF-8 bytes after encoding.
  ///
  /// Matches the input limit on both places a name is typed, so what a user sees
  /// themselves enter is what their friend receives — a field that silently drops
  /// the end of a name is worse than one that would not accept it.
  static const int maxNameBytes = 48;

  const PeerNameFrame._();

  /// Encodes [name], truncated to fit and with surrounding whitespace removed.
  ///
  /// An empty name is a legitimate payload rather than something to refuse: it
  /// is how a user who has cleared their name tells the peer to go back to the
  /// fallback. Refusing to send it would leave the old name on their screen
  /// forever.
  static Uint8List encode(String name) {
    final text = _fit(name.trim());
    final utf8Bytes = utf8.encode(text);

    final out = Uint8List(1 + utf8Bytes.length);
    out[0] = version;
    out.setRange(1, out.length, utf8Bytes);
    return out;
  }

  /// Reads a frame, or throws [PacketFormatException] if it cannot be trusted.
  ///
  /// Invalid UTF-8 is *replaced* rather than rejected, which is the one place
  /// this is more forgiving than its siblings. The others decode into numbers
  /// that steer an estimate, so a plausible-but-wrong value is dangerous and
  /// refusing is the safe move. This decodes into a label on a screen: the worst
  /// a mangled one does is look wrong, and dropping the frame would instead
  /// leave the peer permanently nameless for a reason no user could diagnose.
  static String decode(Uint8List data) {
    if (data.isEmpty) {
      throw const PacketFormatException('peer name frame is empty');
    }
    final v = data[0];
    if (v != version) {
      throw PacketFormatException(
        'peer name frame version $v, this build speaks $version',
      );
    }
    if (data.length > 1 + maxNameBytes) {
      throw PacketFormatException(
        'peer name frame carries ${data.length - 1} bytes, '
        'the limit is $maxNameBytes',
      );
    }

    return _fit(utf8.decode(data.sublist(1), allowMalformed: true).trim());
  }

  /// The longest prefix of [text] whose UTF-8 encoding is within
  /// [maxNameBytes], cut between characters.
  static String _fit(String text) {
    if (utf8.encode(text).length <= maxNameBytes) return text;

    // By runes, not by code units: a surrogate pair split down the middle is
    // exactly the broken output this exists to avoid, and `String.substring`
    // works in code units.
    final runes = text.runes.toList();
    var end = runes.length;
    while (end > 0) {
      final candidate = String.fromCharCodes(runes.take(end));
      if (utf8.encode(candidate).length <= maxNameBytes) return candidate;
      end--;
    }
    return '';
  }
}
