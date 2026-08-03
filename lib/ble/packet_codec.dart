import 'dart:math' as math;
import 'dart:typed_data';

import '../core/model.dart';
import '../core/types.dart';
import 'control_frame.dart';

/// Binary wire format for the state packet the two phones exchange.
///
/// **This is a wire format.** Like the log tags, changing a field's position,
/// width or scale silently reinterprets every byte after it, and a phone running
/// the old build will decode the new packet into plausible-looking nonsense
/// rather than failing. [version] exists so that mismatch is detected instead:
/// bump it on any layout change and old builds reject the packet outright.
///
/// ## Why binary rather than JSON
///
/// The whole packet fits in **18 bytes**, inside the 20-byte payload of the
/// default 23-byte BLE MTU. That means the link works before MTU negotiation
/// completes and keeps working if negotiation fails — which on a cross-platform
/// pair is a real possibility, not a theoretical one. The equivalent JSON is
/// ~200 bytes and would need both a larger MTU and fragmentation logic.
///
/// ## Quantisation is deliberate, not lossy-by-accident
///
/// Every field is quantised to just past the precision the estimate actually
/// has. Position lands on 1 cm when the underlying PDR uncertainty is metres;
/// heading on 0.005 deg when the heading sigma is tens of degrees. Sending
/// float64s would cost 3x the bytes to transmit noise.
class StatePacket {
  /// Layout version. Bump on **any** change to field order, width or scale.
  static const int version = 1;

  /// Total encoded size with no barometer, in bytes.
  static const int baseLength = 16;

  /// Total encoded size with a barometric reading appended.
  static const int pressureLength = 18;

  // --- Quantisation constants ------------------------------------------------

  /// Position is int16 centimetres: +/-327.67 m about the local origin.
  ///
  /// Ample for a venue and for the walk to it. A festival field could exceed it,
  /// which is why [encode] clamps rather than wrapping — a peer pinned at the
  /// edge of the range reads as "far away in that direction", which is degraded
  /// but true, whereas a wrapped int16 would put them behind you.
  static const double positionScale = 100.0;
  static const double positionMaxM = 327.67;

  /// Position sigma is uint8 in 0.25 m steps, saturating at 63.75 m. Beyond
  /// that the estimate is worthless anyway and the tier will have degraded.
  static const double positionSigmaScale = 4.0;
  static const double positionSigmaMaxM = 63.75;

  /// Heading is uint16 over a full turn: 2*pi/65536 ~= 0.0055 deg.
  static const double headingScale = 65536 / (2 * math.pi);

  /// Heading sigma is uint8 over 0..pi, ~0.7 deg per step.
  static const double headingSigmaScale = 255 / math.pi;

  /// Pressure is uint16 in 0.5 Pa steps offset from 87000 Pa, covering
  /// 87000..119767 Pa — every habitable altitude with room to spare. Absolute
  /// accuracy is irrelevant because only the *difference* between the two
  /// phones is used, but resolution matters: 12 Pa is a metre, so 0.5 Pa steps
  /// keep quantisation well under the sensor's own noise.
  static const double pressureOffsetPa = 87000.0;
  static const double pressureScale = 2.0;

  // --- Header bits -----------------------------------------------------------

  static const int _flagHasPressure = 0x10;
  static const int _versionMask = 0x0F;

  /// Bit 0x80 of byte 0 belongs to [ControlFrameCodec] and marks a control
  /// frame. Never set by [encode]; rejected outright by [decode].
  static const int _flagControl = ControlFrameCodec.controlFlag;

  const StatePacket._();

  /// Encodes [state] into its wire representation.
  ///
  /// Out-of-range values are clamped, never wrapped. A packet is always
  /// produced: dropping one because a field looked odd would starve the peer of
  /// updates at exactly the moment something interesting is happening.
  static Uint8List encode(PeerState state) {
    final hasPressure = state.pressurePa != null;
    final bytes = ByteData(hasPressure ? pressureLength : baseLength);

    bytes.setUint8(0, (version & _versionMask) | (hasPressure ? _flagHasPressure : 0));

    // Sequence is deliberately one byte. It exists to spot duplicates and
    // reordering across a handful of packets at 1-2 Hz, not to count them for
    // the night, so a wrap every 256 packets costs nothing.
    bytes.setUint8(1, state.sequence & 0xFF);

    // Milliseconds, truncated to 32 bits. This is the peer's own monotonic
    // sensor clock, whose origin is arbitrary, so only differences are ever
    // meaningful — see [decodeTimeMicros].
    bytes.setUint32(2, (state.peerTime ~/ 1000) & 0xFFFFFFFF);

    bytes.setInt16(6, _quantiseSigned(state.position.x, positionScale, positionMaxM));
    bytes.setInt16(8, _quantiseSigned(state.position.y, positionScale, positionMaxM));

    bytes.setUint8(10, _quantiseUnsigned(state.positionSigma, positionSigmaScale, 255));

    // wrapPi first so a heading of -pi and one of +pi encode identically.
    final heading = wrapPi(state.heading);
    bytes.setUint16(11, ((heading + math.pi) * headingScale).round() & 0xFFFF);

    bytes.setUint8(13, _quantiseUnsigned(state.headingSigma, headingSigmaScale, 255));

    // Motion state in the low 3 bits, capability flags in the high 5. Both are
    // small enumerations and neither is worth its own byte.
    final caps = state.capabilities;
    bytes.setUint8(
      14,
      (state.motionState.wireValue & 0x07) |
          (caps.hasUwb ? 0x08 : 0) |
          (caps.hasBarometer ? 0x10 : 0) |
          (caps.hasMagnetometer ? 0x20 : 0) |
          (caps.hasGyroscope ? 0x40 : 0) |
          (_platformBit(caps.platform) ? 0x80 : 0),
    );

    bytes.setUint8(15, (state.batteryFraction.clamp(0.0, 1.0) * 255).round());

    if (hasPressure) {
      final raw = ((state.pressurePa! - pressureOffsetPa) * pressureScale).round();
      bytes.setUint16(16, raw.clamp(0, 0xFFFF));
    }

    return bytes.buffer.asUint8List();
  }

  /// Decodes a packet, or throws [PacketFormatException] if it cannot be trusted.
  ///
  /// Throwing rather than returning a best-effort [PeerState] is the point. A
  /// packet from an incompatible build, or one truncated by a flaky link, decodes
  /// into a position that looks entirely reasonable and is entirely wrong — and
  /// the user would walk in that direction.
  static PeerState decode(Uint8List data) {
    if (data.length < baseLength) {
      throw PacketFormatException(
        'Packet is ${data.length} bytes, need at least $baseLength',
      );
    }

    final bytes = ByteData.sublistView(data);
    final header = bytes.getUint8(0);

    // Checked *before* the version, and this order is the whole point.
    //
    // A control frame of type 1 has a header byte of 0x81, whose low nibble is
    // 1 — the current layout version. The version check below would wave it
    // through, and the 17 bytes of an opaque handshake blob would decode into a
    // position, a heading and a sigma that all look entirely reasonable. There
    // is no downstream test that could catch that; the peer would simply appear
    // somewhere they are not.
    if (header & _flagControl != 0) {
      throw const PacketFormatException(
        'Control frame handed to StatePacket.decode — route on '
        'ControlFrameCodec.isControlFrame first',
      );
    }

    final packetVersion = header & _versionMask;
    if (packetVersion != version) {
      throw PacketFormatException(
        'Packet version $packetVersion, this build speaks $version',
      );
    }

    final hasPressure = header & _flagHasPressure != 0;
    if (hasPressure && data.length < pressureLength) {
      throw PacketFormatException(
        'Packet claims a barometer reading but is only ${data.length} bytes',
      );
    }

    final flags = bytes.getUint8(14);

    return PeerState(
      sequence: bytes.getUint8(1),
      peerTime: bytes.getUint32(2) * 1000,
      position: Vec2(
        bytes.getInt16(6) / positionScale,
        bytes.getInt16(8) / positionScale,
      ),
      positionSigma: bytes.getUint8(10) / positionSigmaScale,
      heading: wrapPi(bytes.getUint16(11) / headingScale - math.pi),
      headingSigma: bytes.getUint8(13) / headingSigmaScale,
      pressurePa:
          hasPressure ? bytes.getUint16(16) / pressureScale + pressureOffsetPa : null,
      // Step count is deliberately absent from the wire format: nothing outside
      // the owning device reads it, and the peer's displacement is carried by
      // [position] already. Reconstructed as zero rather than invented.
      stepCount: 0,
      motionState: MotionState.fromWire(flags & 0x07),
      capabilities: DeviceCapabilities(
        platform: flags & 0x80 != 0 ? 'ios' : 'android',
        hasUwb: flags & 0x08 != 0,
        hasBarometer: flags & 0x10 != 0,
        hasMagnetometer: flags & 0x20 != 0,
        hasGyroscope: flags & 0x40 != 0,
      ),
      batteryFraction: bytes.getUint8(15) / 255,
    );
  }

  /// Elapsed microseconds between two decoded [PeerState.peerTime] values,
  /// correct across the 32-bit millisecond wrap.
  ///
  /// The raw field wraps roughly every 49.7 days of device uptime. That is rare
  /// but not impossible on a phone that is never rebooted, and an unguarded
  /// subtraction there yields a ~49-day negative gap — which would look to the
  /// fusion filter like the peer teleporting.
  /// Kept as the link layer's name for it; the implementation lives beside
  /// [PeerState] so the engine can make the same calculation without importing
  /// this file. See [wireElapsedMicros].
  static Micros elapsedMicros(Micros earlier, Micros later) =>
      wireElapsedMicros(earlier, later);

  static bool _platformBit(String platform) => platform == 'ios';

  static int _quantiseSigned(double value, double scale, double limit) =>
      (value.clamp(-limit, limit) * scale).round();

  static int _quantiseUnsigned(double value, double scale, int max) {
    if (value.isNaN) return max;
    if (!value.isFinite) return max;
    return (value * scale).round().clamp(0, max);
  }
}

/// A packet that could not be decoded into something trustworthy.
class PacketFormatException implements Exception {
  final String message;
  const PacketFormatException(this.message);

  @override
  String toString() => 'PacketFormatException: $message';
}
