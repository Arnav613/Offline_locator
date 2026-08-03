import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/gnss_frame.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/core/types.dart';

const double kLat = 19.0760;
const double kLon = 72.8777;

Uint8List _frame({
  double latitude = kLat,
  double longitude = kLon,
  double accuracyM = 6.0,
  Micros ageMicros = 0,
}) =>
    GnssFrame.encode(
      latitude: latitude,
      longitude: longitude,
      accuracyM: accuracyM,
      ageMicros: ageMicros,
    );

void main() {
  group('GnssFrame', () {
    test('fits in a single control fragment at the MTU floor', () {
      expect(GnssFrame.length,
          lessThanOrEqualTo(ControlFrameCodec.defaultFragmentPayload));
      final frames = ControlFrameCodec.encode(
        ControlFrameType.gnssFix,
        _frame(),
        messageId: 1,
      );
      expect(frames, hasLength(1));
      expect(frames.first.length, lessThanOrEqualTo(20));
    });

    test('round-trips a fix to well under a metre', () {
      final decoded = GnssFrame.decode(_frame(), t: 5000);
      // 1e-7 degrees is about 1.1 cm of latitude, so anything at metre scale is
      // carried intact.
      expect(decoded.latitude, closeTo(kLat, 1e-7));
      expect(decoded.longitude, closeTo(kLon, 1e-7));
      expect(decoded.accuracyM, closeTo(6.0, 0.25));
      expect(decoded.t, 5000);
    });

    test('carries the fix age, not a timestamp', () {
      final decoded = GnssFrame.decode(
        _frame(ageMicros: (2.5 * kMicrosPerSecond).round()),
        t: 9000,
      );
      // Arrival time is ours; the age is theirs. The fix itself is therefore
      // 2.5 s before arrival on *our* clock, which is the only way the two
      // phones' timing can be related at all.
      expect(decoded.ageMicros, (2.5 * kMicrosPerSecond).round());
      expect(decoded.t - decoded.ageMicros, 9000 - 2500000);
    });

    test('saturates an absurd age rather than wrapping it to fresh', () {
      final decoded = GnssFrame.decode(
        _frame(ageMicros: (10 * 3600 * kMicrosPerSecond).round()),
        t: 0,
      );
      expect(decoded.ageMicros, 0xFFFF * GnssFrame.ageStepMicros);
      // The point of saturating: it still reads as hopelessly stale.
      expect(decoded.ageMicros, greaterThan((60 * kMicrosPerSecond).round()));
    });

    test('saturates accuracy rather than wrapping a bad fix into a good one', () {
      final decoded = GnssFrame.decode(_frame(accuracyM: 400), t: 0);
      expect(decoded.accuracyM, GnssFrame.accuracyMaxM);
    });

    test('survives the southern and western hemispheres', () {
      final decoded = GnssFrame.decode(
        _frame(latitude: -33.8688, longitude: -70.6693),
        t: 0,
      );
      expect(decoded.latitude, closeTo(-33.8688, 1e-7));
      expect(decoded.longitude, closeTo(-70.6693, 1e-7));
    });

    test('rejects a truncated frame instead of guessing at coordinates', () {
      final short = Uint8List.sublistView(_frame(), 0, GnssFrame.length - 1);
      expect(() => GnssFrame.decode(short, t: 0),
          throwsA(isA<PacketFormatException>()));
    });

    test('rejects a frame from a build that speaks a different layout', () {
      final bytes = _frame();
      bytes[0] = GnssFrame.version + 1;
      expect(() => GnssFrame.decode(bytes, t: 0),
          throwsA(isA<PacketFormatException>()));
    });

    test('rejects coordinates that are not on Earth', () {
      // A frame whose body is garbage but whose version byte happens to be
      // right. Decoding it would put the peer somewhere impossible with total
      // confidence.
      final bytes = Uint8List(GnssFrame.length)..fillRange(1, GnssFrame.length, 0xFF);
      bytes[0] = GnssFrame.version;
      bytes[1] = 0x7F;
      expect(() => GnssFrame.decode(bytes, t: 0),
          throwsA(isA<PacketFormatException>()));
    });

    test('a state packet is never mistaken for a GNSS frame', () {
      // The two share a characteristic, so the routing bit is what keeps them
      // apart — see StatePacket.decode.
      expect(ControlFrameCodec.isControlFrame(_frame()), isFalse,
          reason: 'the payload alone carries no control bit; the frame header '
              'ControlFrameCodec adds is what marks it');
    });
  });
}
