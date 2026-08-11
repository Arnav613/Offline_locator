import 'dart:typed_data';

import 'packet_codec.dart';

/// Wire format for one relayed signal-strength reading, carried as a
/// [ControlFrameType.rssiReport] control message.
///
/// **This is a wire format.** Same rules as [StatePacket] and [GnssFrame]: a
/// field that moves or changes width silently reinterprets everything after it,
/// and the receiving phone has no way to tell. [version] is checked on decode,
/// so a mismatched build is a rejected frame rather than a peer who appears to
/// be pressed against you.
///
/// Two bytes: a version and a signed dBm. See [ControlFrameType.rssiReport] for
/// why the reading has to travel at all, and why a relayed one is good enough
/// for the single question it is asked.
///
/// ## Why one byte is enough
///
/// Signal strength is reported by both platforms as a whole dBm and lives
/// between roughly -100 (at the edge of usable range) and -20 (touching). An
/// int8 spans -128..127, so the useful range sits comfortably inside it with no
/// scaling and therefore no quantisation to reason about. Values outside that
/// are clamped rather than wrapped, on the same principle as [StatePacket]: a
/// clamped reading is degraded and true, where a wrapped one would turn a
/// distant peer into a touching one and fire a rendezvous reset.
class RssiReportFrame {
  /// Layout version. Bump on **any** change to field order or width.
  static const int version = 1;

  static const int length = 2;

  /// The int8 range the reading is clamped into before encoding.
  static const int minRssi = -128;
  static const int maxRssi = 127;

  const RssiReportFrame._();

  static Uint8List encode(int rssiDbm) {
    final bytes = ByteData(length);
    bytes.setUint8(0, version);
    bytes.setInt8(1, rssiDbm.clamp(minRssi, maxRssi));
    return bytes.buffer.asUint8List();
  }

  /// Reads a frame, or throws [PacketFormatException] if it cannot be trusted.
  ///
  /// Rejects rather than guesses, for the same reason the state packet does: a
  /// fabricated strong reading is not a cosmetic error here — it is what makes
  /// two phones on opposite sides of a venue decide they have met and zero the
  /// estimate that was telling them otherwise.
  static int decode(Uint8List data) {
    if (data.length < length) {
      throw PacketFormatException(
        'rssi report too short: ${data.length} bytes, expected $length',
      );
    }
    final bytes = ByteData.sublistView(data);
    final v = bytes.getUint8(0);
    if (v != version) {
      throw PacketFormatException(
        'rssi report version $v, expected $version',
      );
    }
    return bytes.getInt8(1);
  }
}
