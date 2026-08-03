import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

PeerState sample({
  int sequence = 7,
  Micros peerTime = 1234567000,
  Vec2 position = const Vec2(12.34, -56.78),
  double positionSigma = 4.5,
  double heading = 1.2,
  double headingSigma = 0.35,
  double? pressurePa,
  MotionState motionState = MotionState.walking,
  DeviceCapabilities? capabilities,
  double batteryFraction = 0.75,
}) =>
    PeerState(
      sequence: sequence,
      peerTime: peerTime,
      position: position,
      positionSigma: positionSigma,
      heading: heading,
      headingSigma: headingSigma,
      pressurePa: pressurePa,
      stepCount: 0,
      motionState: motionState,
      capabilities: capabilities ??
          const DeviceCapabilities(platform: 'android', hasBarometer: false),
      batteryFraction: batteryFraction,
    );

void main() {
  group('size', () {
    test('fits the default 20-byte BLE payload', () {
      // The whole reason for a binary format. If this fails the link stops
      // working before MTU negotiation completes.
      expect(StatePacket.encode(sample()).length, lessThanOrEqualTo(20));
      expect(StatePacket.encode(sample(pressurePa: 101325)).length,
          lessThanOrEqualTo(20));
    });

    test('omits the pressure field when there is no barometer', () {
      expect(StatePacket.encode(sample()).length, StatePacket.baseLength);
      expect(StatePacket.encode(sample(pressurePa: 101325)).length,
          StatePacket.pressureLength);
    });
  });

  group('round trip', () {
    test('preserves every field within its quantisation step', () {
      final original = sample(pressurePa: 101325.0);
      final decoded = StatePacket.decode(StatePacket.encode(original));

      expect(decoded.sequence, original.sequence);
      expect(decoded.peerTime, 1234567 * 1000);
      expect(decoded.position.x, closeTo(original.position.x, 0.01));
      expect(decoded.position.y, closeTo(original.position.y, 0.01));
      expect(decoded.positionSigma, closeTo(original.positionSigma, 0.25));
      expect(decoded.heading, closeTo(original.heading, 0.001));
      expect(decoded.headingSigma, closeTo(original.headingSigma, 0.02));
      expect(decoded.pressurePa, closeTo(101325.0, 0.5));
      expect(decoded.motionState, original.motionState);
      expect(decoded.batteryFraction, closeTo(original.batteryFraction, 0.01));
    });

    test('carries capabilities and platform intact', () {
      const caps = DeviceCapabilities(
        platform: 'ios',
        hasUwb: true,
        hasBarometer: true,
        hasMagnetometer: false,
        hasGyroscope: true,
      );
      final decoded =
          StatePacket.decode(StatePacket.encode(sample(capabilities: caps)));

      expect(decoded.capabilities.platform, 'ios');
      expect(decoded.capabilities.hasUwb, isTrue);
      expect(decoded.capabilities.hasBarometer, isTrue);
      expect(decoded.capabilities.hasMagnetometer, isFalse);
      expect(decoded.capabilities.hasGyroscope, isTrue);
    });

    test('a mixed pair never selects UWB, through the codec', () {
      // The settled decision, asserted end to end rather than assumed: whatever
      // the flags say, an iOS/Android pair must not reach the ranged tier.
      const ios = DeviceCapabilities(platform: 'ios', hasUwb: true);
      const android = DeviceCapabilities(platform: 'android', hasUwb: true);
      final decoded =
          StatePacket.decode(StatePacket.encode(sample(capabilities: ios)));
      expect(android.canRangeWith(decoded.capabilities), isFalse);
    });

    test('every motion state survives the 3-bit field', () {
      for (final state in MotionState.values) {
        final decoded =
            StatePacket.decode(StatePacket.encode(sample(motionState: state)));
        expect(decoded.motionState, state, reason: 'for $state');
      }
    });

    test('heading round-trips across the full circle', () {
      for (var deg = -180; deg <= 180; deg += 5) {
        final heading = deg * math.pi / 180;
        final decoded =
            StatePacket.decode(StatePacket.encode(sample(heading: heading)));
        expect(angleDiff(decoded.heading, wrapPi(heading)).abs(),
            lessThan(0.001),
            reason: 'at $deg deg');
      }
    });

    test('+pi and -pi encode identically', () {
      expect(StatePacket.encode(sample(heading: math.pi)),
          StatePacket.encode(sample(heading: -math.pi)));
    });
  });

  group('clamping', () {
    test('position saturates rather than wrapping', () {
      // A wrapped int16 would put a peer 400 m north at 250 m *south* — an
      // arrow pointing exactly backwards, which is far worse than a short one.
      final decoded = StatePacket.decode(
        StatePacket.encode(sample(position: const Vec2(500, -500))),
      );
      expect(decoded.position.x, closeTo(StatePacket.positionMaxM, 0.01));
      expect(decoded.position.y, closeTo(-StatePacket.positionMaxM, 0.01));
    });

    test('sigmas saturate at the top of their range', () {
      final decoded = StatePacket.decode(
        StatePacket.encode(sample(positionSigma: 900, headingSigma: 99)),
      );
      expect(decoded.positionSigma, closeTo(StatePacket.positionSigmaMaxM, 0.01));
      expect(decoded.headingSigma, closeTo(math.pi, 0.01));
    });

    test('an infinite sigma encodes as maximum uncertainty, not zero', () {
      // Before the first magnetic fix the heading sigma is genuinely infinite.
      // Encoding that as 0 would tell the peer our heading is perfect.
      final decoded = StatePacket.decode(
        StatePacket.encode(
          sample(positionSigma: double.infinity, headingSigma: double.infinity),
        ),
      );
      expect(decoded.positionSigma, closeTo(StatePacket.positionSigmaMaxM, 0.01));
      expect(decoded.headingSigma, closeTo(math.pi, 0.01));
    });

    test('battery is clamped to 0..1', () {
      expect(
        StatePacket.decode(StatePacket.encode(sample(batteryFraction: 5)))
            .batteryFraction,
        closeTo(1.0, 0.01),
      );
      expect(
        StatePacket.decode(StatePacket.encode(sample(batteryFraction: -3)))
            .batteryFraction,
        closeTo(0.0, 0.01),
      );
    });
  });

  group('rejection', () {
    test('rejects a packet from a different layout version', () {
      final bytes = StatePacket.encode(sample());
      bytes[0] = (bytes[0] & 0xF0) | ((StatePacket.version + 1) & 0x0F);
      expect(() => StatePacket.decode(bytes), throwsA(isA<PacketFormatException>()));
    });

    test('rejects a truncated packet', () {
      final bytes = StatePacket.encode(sample());
      expect(
        () => StatePacket.decode(Uint8List.sublistView(bytes, 0, bytes.length - 1)),
        throwsA(isA<PacketFormatException>()),
      );
    });

    test('rejects a packet promising pressure it does not carry', () {
      // A link that truncates the last two bytes would otherwise read the
      // barometer as 87000 Pa and invent ~1200 m of altitude difference.
      final full = StatePacket.encode(sample(pressurePa: 101325));
      final truncated = Uint8List.sublistView(full, 0, StatePacket.baseLength);
      expect(() => StatePacket.decode(truncated),
          throwsA(isA<PacketFormatException>()));
    });

    test('rejects an empty packet', () {
      expect(() => StatePacket.decode(Uint8List(0)),
          throwsA(isA<PacketFormatException>()));
    });
  });

  group('elapsedMicros', () {
    test('measures a normal gap', () {
      expect(StatePacket.elapsedMicros(1000000, 1500000), 500000);
    });

    test('stays positive across the 32-bit millisecond wrap', () {
      // Roughly 49.7 days of uptime. An unguarded subtraction gives a ~49-day
      // negative gap, which reads to the filter as the peer teleporting.
      const lastBeforeWrap = 0xFFFFFF00 * 1000;
      const afterWrap = 0x000000FF * 1000;
      final gap = StatePacket.elapsedMicros(lastBeforeWrap, afterWrap);
      expect(gap, greaterThan(0));
      expect(gap, 255000 + 256000);
    });
  });
}
