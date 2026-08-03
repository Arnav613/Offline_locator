import 'dart:typed_data';

import '../core/events.dart';
import '../core/types.dart';
import 'packet_codec.dart';

/// Wire format for one GNSS fix, carried as a [ControlFrameType.gnssFix]
/// control message.
///
/// **This is a wire format.** Same rules as [StatePacket]: a field that moves or
/// changes scale silently reinterprets everything after it, and the receiving
/// phone has no way to tell. [version] is checked on decode so a mismatch is a
/// rejected frame rather than a peer who appears to be in another country.
///
/// Twelve bytes, one fragment, comfortably inside the 17 payload bytes a control
/// frame carries at the BLE MTU floor.
///
/// ## Why these resolutions
///
/// Latitude and longitude are signed 1e-7 degrees, the de-facto standard for
/// NMEA-derived coordinates: about 1.1 cm of latitude, and less in longitude
/// away from the equator. Four orders of magnitude finer than the fix error it
/// carries, which is the right side to err on — quantisation must never be a
/// term anyone has to reason about.
///
/// Accuracy is 0.25 m steps saturating at 63.75 m, well past the point where a
/// fix is refused anyway. Age is 100 ms steps over 16 bits, so a fix can be
/// declared up to 109 minutes old; anything near that is long dead, and saying
/// so truthfully is better than wrapping to "fresh".
class GnssFrame {
  /// Layout version. Bump on **any** change to field order, width or scale.
  static const int version = 1;

  static const int length = 12;

  static const double coordinateScale = 1e7;
  static const double accuracyScale = 4.0;
  static const double accuracyMaxM = 63.75;

  /// Age is 100 ms per unit.
  static const int ageStepMicros = 100000;

  const GnssFrame._();

  /// Encodes one fix, [ageMicros] old at the moment of sending.
  static Uint8List encode({
    required double latitude,
    required double longitude,
    required double accuracyM,
    required Micros ageMicros,
  }) {
    final bytes = ByteData(length);
    bytes.setUint8(0, version);
    bytes.setInt32(1, _quantiseCoordinate(latitude, 90.0));
    bytes.setInt32(5, _quantiseCoordinate(longitude, 180.0));
    final accuracy = accuracyM.isFinite ? accuracyM : accuracyMaxM;
    bytes.setUint8(
      9,
      (accuracy.clamp(0.0, accuracyMaxM) * accuracyScale).round(),
    );

    // Clamped rather than wrapped: an absurdly old fix must read as absurdly
    // old, because the receiver's staleness gate is the only thing standing
    // between it and a position from ten minutes ago drawn as current.
    final age = ageMicros < 0 ? 0 : ageMicros ~/ ageStepMicros;
    bytes.setUint16(10, age > 0xFFFF ? 0xFFFF : age);

    return bytes.buffer.asUint8List();
  }

  /// Decodes a frame into an event stamped [t] on our own sensor clock, or
  /// throws [PacketFormatException] if it cannot be trusted.
  ///
  /// Throws rather than returning a best-effort value for the same reason
  /// [StatePacket.decode] does: a truncated or foreign frame decodes into
  /// coordinates that look entirely reasonable, and the user walks that way.
  static PeerGpsEvent decode(Uint8List data, {required Micros t}) {
    if (data.length < length) {
      throw PacketFormatException(
        'GNSS frame is ${data.length} bytes, need $length',
      );
    }

    final bytes = ByteData.sublistView(data);
    final frameVersion = bytes.getUint8(0);
    if (frameVersion != version) {
      throw PacketFormatException(
        'GNSS frame version $frameVersion, this build speaks $version',
      );
    }

    final latitude = bytes.getInt32(1) / coordinateScale;
    final longitude = bytes.getInt32(5) / coordinateScale;
    if (latitude.abs() > 90.0 || longitude.abs() > 180.0) {
      throw PacketFormatException(
        'GNSS frame carries ($latitude, $longitude), which is not on Earth',
      );
    }

    return PeerGpsEvent(
      t,
      latitude: latitude,
      longitude: longitude,
      accuracyM: bytes.getUint8(9) / accuracyScale,
      ageMicros: bytes.getUint16(10) * ageStepMicros,
    );
  }

  static int _quantiseCoordinate(double degrees, double limit) =>
      (degrees.clamp(-limit, limit) * coordinateScale).round();
}
