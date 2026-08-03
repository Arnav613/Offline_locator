import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

/// Round-trips every event through JSON.
///
/// The log format is a wire format: committed fixture logs are only replayable
/// while encode and decode stay in step. A silent break here would not fail
/// loudly, it would quietly invalidate every recorded session, so each event
/// type is checked explicitly rather than by sampling.
void main() {
  T roundTrip<T extends Event>(T event) {
    final decoded = Event.fromJson(
        jsonDecode(jsonEncode(event.toJson())) as Map<String, dynamic>);
    expect(decoded, isA<T>());
    expect(decoded.t, event.t);
    expect(decoded.kind, event.kind);
    return decoded as T;
  }

  test('ImuEvent round-trips', () {
    final e = roundTrip(const ImuEvent(
      1000,
      accel: Vec3(0.1, 9.8, -0.3),
      gyro: Vec3(0.01, -0.02, 0.03),
    ));
    expect(e.accel, const Vec3(0.1, 9.8, -0.3));
    expect(e.gyro, const Vec3(0.01, -0.02, 0.03));
  });

  test('MagEvent round-trips, with and without bias', () {
    final withBias = roundTrip(const MagEvent(
      2000,
      field: Vec3(20, -30, 40),
      bias: Vec3(1, 2, 3),
    ));
    expect(withBias.bias, const Vec3(1, 2, 3));
    expect(withBias.magnitude, closeTo(53.85, 0.01));

    expect(roundTrip(const MagEvent(2001, field: Vec3(1, 2, 3))).bias, isNull);
  });

  test('BaroEvent round-trips', () {
    expect(roundTrip(const BaroEvent(3000, pressurePa: 101325.0)).pressurePa,
        closeTo(101325.0, 1e-9));
  });

  test('AttitudeEvent round-trips', () {
    final e = roundTrip(const AttitudeEvent(
      4000,
      attitude: Quat(0.7071, 0, 0, 0.7071),
      accuracyRad: 0.05,
    ));
    expect(e.attitude.w, closeTo(0.7071, 1e-9));
    expect(e.accuracyRad, closeTo(0.05, 1e-9));
  });

  test('GpsEvent round-trips, course optional when stationary', () {
    final moving = roundTrip(const GpsEvent(
      5000,
      latitude: 52.37,
      longitude: 4.89,
      accuracyM: 4.5,
      courseRad: 1.2,
      speedMps: 1.4,
    ));
    expect(moving.courseRad, closeTo(1.2, 1e-9));

    final still = roundTrip(const GpsEvent(
      5001,
      latitude: 52.37,
      longitude: 4.89,
      accuracyM: 4.5,
    ));
    expect(still.courseRad, isNull);
    expect(still.speedMps, isNull);
  });

  test('LinkEvent round-trips state and rssi', () {
    final e = roundTrip(const LinkEvent(6000, state: LinkState.connected, rssi: -52));
    expect(e.state, LinkState.connected);
    expect(e.rssi, -52);
    expect(roundTrip(const LinkEvent(6001, state: LinkState.scanning)).rssi, isNull);
  });

  test('UwbEvent round-trips, bearing optional', () {
    final full = roundTrip(const UwbEvent(
      7000,
      distanceM: 12.5,
      azimuthRad: 0.4,
      elevationRad: -0.1,
    ));
    expect(full.distanceM, closeTo(12.5, 1e-9));
    expect(full.azimuthRad, closeTo(0.4, 1e-9));

    // Direction needs the devices roughly facing each other, so range-only fixes
    // are the common case and must survive the round trip.
    final rangeOnly = roundTrip(const UwbEvent(7001, distanceM: 3.0));
    expect(rangeOnly.azimuthRad, isNull);
    expect(rangeOnly.elevationRad, isNull);
  });

  test('UserActionEvent round-trips every action', () {
    for (final action in UserAction.values) {
      expect(roundTrip(UserActionEvent(8000, action: action)).action, action);
    }
  });

  test('PeerPacketEvent round-trips full peer state', () {
    final e = roundTrip(PeerPacketEvent(
      9000,
      state: const PeerState(
        sequence: 17,
        peerTime: 8500,
        position: Vec2(12.5, -3.25),
        positionSigma: 4.2,
        heading: 1.1,
        headingSigma: 0.3,
        stepCount: 240,
        motionState: MotionState.walking,
        capabilities: DeviceCapabilities(platform: 'ios', hasUwb: true, hasBarometer: true),
        pressurePa: 100900.0,
        batteryFraction: 0.62,
      ),
    ));
    expect(e.state.sequence, 17);
    expect(e.state.position, const Vec2(12.5, -3.25));
    expect(e.state.motionState, MotionState.walking);
    expect(e.state.capabilities.hasUwb, isTrue);
    expect(e.state.pressurePa, closeTo(100900.0, 1e-9));
  });

  test('peer state without a barometer keeps pressure null', () {
    // The Samsung A55 and much of mid-range Android have no barometer. Null must
    // survive rather than becoming a plausible-looking zero.
    final e = roundTrip(PeerPacketEvent(
      9001,
      state: const PeerState(
        sequence: 1,
        peerTime: 0,
        position: Vec2.zero,
        positionSigma: 1,
        heading: 0,
        headingSigma: 1,
        stepCount: 0,
        motionState: MotionState.still,
        capabilities: DeviceCapabilities(platform: 'android'),
      ),
    ));
    expect(e.state.pressurePa, isNull);
  });

  test('unknown event kind is rejected loudly', () {
    expect(
      () => Event.fromJson({'t': 1, 'e': 'not_a_real_kind'}),
      throwsA(isA<FormatException>()),
    );
  });

  group('MotionState', () {
    test('only walking and stairs contribute displacement', () {
      // The guard against a step detector firing through forty minutes of
      // dancing and inventing hundreds of metres of travel.
      expect(MotionState.walking.contributesDisplacement, isTrue);
      expect(MotionState.stairs.contributesDisplacement, isTrue);
      expect(MotionState.inPlace.contributesDisplacement, isFalse);
      expect(MotionState.still.contributesDisplacement, isFalse);
      expect(MotionState.unknown.contributesDisplacement, isFalse);
    });

    test('wire values round-trip and unknown codes degrade safely', () {
      for (final s in MotionState.values) {
        expect(MotionState.fromWire(s.wireValue), s);
      }
      expect(MotionState.fromWire(99), MotionState.unknown);
    });
  });

  group('DeviceCapabilities', () {
    const iosUwb = DeviceCapabilities(platform: 'ios', hasUwb: true, hasBarometer: true);
    const androidUwb = DeviceCapabilities(platform: 'android', hasUwb: true);
    const a55 = DeviceCapabilities(platform: 'android');

    test('UWB needs both sides capable and on the same platform', () {
      expect(iosUwb.canRangeWith(iosUwb), isTrue);
      expect(androidUwb.canRangeWith(androidUwb), isTrue);

      // No practical iOS-to-Android UWB interop exists, so a mixed pair must
      // never select the ranged tier however capable both devices are.
      expect(iosUwb.canRangeWith(androidUwb), isFalse);
      expect(androidUwb.canRangeWith(iosUwb), isFalse);

      expect(iosUwb.canRangeWith(a55), isFalse);
      expect(a55.canRangeWith(a55), isFalse);
    });

    test('altitude comparison needs a barometer on both ends', () {
      expect(iosUwb.canCompareAltitudeWith(iosUwb), isTrue);
      expect(iosUwb.canCompareAltitudeWith(a55), isFalse);
      expect(a55.canCompareAltitudeWith(a55), isFalse);
    });

    test('round-trips through JSON', () {
      final decoded = DeviceCapabilities.fromJson(
          jsonDecode(jsonEncode(iosUwb.toJson())) as Map<String, dynamic>);
      expect(decoded.platform, 'ios');
      expect(decoded.hasUwb, isTrue);
      expect(decoded.hasBarometer, isTrue);
    });
  });
}
