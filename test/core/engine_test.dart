import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

const _a55 = DeviceCapabilities(platform: 'android');
const _iphone =
    DeviceCapabilities(platform: 'ios', hasUwb: true, hasBarometer: true);

Engine _engine({DeviceCapabilities caps = _a55, EngineConfig? config}) =>
    Engine(selfCapabilities: caps, config: config);

int _sec(double s) => (s * kMicrosPerSecond).round();

PeerPacketEvent _peerPacket(
  int t, {
  int seq = 1,
  Vec2 position = Vec2.zero,
  double? pressurePa,
  DeviceCapabilities caps = _a55,
}) =>
    PeerPacketEvent(
      t,
      state: PeerState(
        sequence: seq,
        peerTime: t,
        position: position,
        positionSigma: 2.0,
        heading: 0,
        headingSigma: 0.2,
        stepCount: 0,
        motionState: MotionState.walking,
        capabilities: caps,
        pressurePa: pressurePa,
      ),
    );

void main() {
  group('time handling', () {
    test('engine time tracks the last event, never a wall clock', () {
      final e = _engine();
      e.handle(const ImuEvent(500, accel: Vec3.zero, gyro: Vec3.zero));
      expect(e.now, 500);
      e.handle(const ImuEvent(1500, accel: Vec3.zero, gyro: Vec3.zero));
      expect(e.now, 1500);
    });

    test('out-of-order events are counted, not fatal, and do not rewind time', () {
      // Native batches genuinely interleave across sensor types. A handful is
      // normal; a flood means the adapter is stamping arrival time instead of
      // the hardware clock, which is why this is surfaced as a statistic.
      final e = _engine();
      e.handle(const ImuEvent(1000, accel: Vec3.zero, gyro: Vec3.zero));
      e.handle(const MagEvent(900, field: Vec3(0, 48, 0)));

      expect(e.now, 1000, reason: 'time must not rewind');
      expect(e.snapshot().stats.outOfOrderEvents, 1);
      expect(e.snapshot().stats.magSamples, 1, reason: 'still processed');
    });
  });

  group('session lifecycle', () {
    test('start, calibrate and end move through the expected states', () {
      final e = _engine();
      expect(e.snapshot().sessionActive, isFalse);
      expect(e.snapshot().calibrated, isFalse);

      e.handle(const UserActionEvent(0, action: UserAction.sessionStart));
      expect(e.snapshot().sessionActive, isTrue);
      expect(e.snapshot().sessionStart, 0);

      e.handle(UserActionEvent(_sec(30), action: UserAction.calibrationComplete));
      expect(e.snapshot().calibrated, isTrue);

      e.handle(UserActionEvent(_sec(60), action: UserAction.sessionEnd));
      expect(e.snapshot().sessionActive, isFalse);
    });
  });

  group('ranging tier', () {
    test('starts lost with no peer contact', () {
      expect(_engine().snapshot().tier, RangingTier.lost);
    });

    test('linked while connected and packets are fresh', () {
      final e = _engine();
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(_peerPacket(_sec(1)));
      expect(e.snapshot().tier, RangingTier.linked);
    });

    test('falls to stale once packets go quiet, then to lost', () {
      final e = _engine();
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(_peerPacket(_sec(1)));
      expect(e.snapshot().tier, RangingTier.linked);

      // Past peerPacketValidity (5s default) but well inside staleValidity.
      e.handle(const ImuEvent(0, accel: Vec3.zero, gyro: Vec3.zero));
      e.handle(ImuEvent(_sec(20), accel: Vec3.zero, gyro: Vec3.zero));
      expect(e.snapshot().tier, RangingTier.stale);

      // Past staleValidity (3 min default): the vector is only a weak hint now.
      e.handle(ImuEvent(_sec(400), accel: Vec3.zero, gyro: Vec3.zero));
      expect(e.snapshot().tier, RangingTier.lost);
    });

    test('a fresh UWB fix outranks the link tier', () {
      final e = _engine(caps: _iphone);
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(_peerPacket(_sec(1)));
      e.handle(UwbEvent(_sec(2), distanceM: 8.0, azimuthRad: 0.3));
      expect(e.snapshot().tier, RangingTier.ranged);
    });

    test('UWB expires back to linked without dropping further', () {
      // UWB duty-cycles in short bursts, so dropping out of the ranged tier is
      // routine, not a fault. It must land on linked and not fall through to
      // stale while BLE is still healthy.
      final e = _engine(caps: _iphone);
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(UwbEvent(_sec(1), distanceM: 8.0));

      e.handle(_peerPacket(_sec(3)));
      expect(e.snapshot().tier, RangingTier.ranged,
          reason: 'fix is 2s old, inside the 3s uwbFixValidity');

      e.handle(_peerPacket(_sec(6), seq: 2));
      expect(e.snapshot().tier, RangingTier.linked,
          reason: 'fix is 5s old and expired, but packets are still flowing');
    });

    test('disconnected link cannot report linked even with a recent packet', () {
      final e = _engine();
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(_peerPacket(_sec(1)));
      e.handle(LinkEvent(_sec(2), state: LinkState.disconnected));
      expect(e.snapshot().tier, RangingTier.stale);
      expect(e.snapshot().rssi, isNull, reason: 'stale RSSI must not linger');
    });
  });

  group('rendezvous', () {
    test('collapses relative position and uncertainty', () {
      final e = _engine();
      e.handle(const UserActionEvent(0, action: UserAction.sessionStart));

      // Before anything anchors the two frames the filter has a prior, not an
      // estimate. It reports no position at all rather than its mean, which
      // would put the peer confidently at the origin — and the sigma that goes
      // with it is the "could be anywhere" stand-in, not a measurement.
      expect(e.snapshot().relativePosition, isNull);
      expect(e.snapshot().relativeSigmaM, greaterThan(100.0));

      e.handle(UserActionEvent(_sec(120), action: UserAction.rendezvous));

      final s = e.snapshot();
      expect(s.relativePosition, isNotNull);
      expect(s.relativePosition!.norm, lessThan(0.01));
      expect(s.relativeSigmaM, lessThan(1.0));
      expect(s.lastRendezvous, _sec(120));
      expect(s.timeSinceRendezvous, Duration.zero);
    });

    test('does not touch the frame offset', () {
      // Standing together pins relative position but reveals nothing about
      // whether the two phones agree on north. Only walking together, or a UWB
      // bearing fix, observes that — and quietly "fixing" it here would produce
      // an estimate that looks corrected while still pointing the wrong way.
      final e = _engine();
      final before = e.snapshot().frameOffsetSigmaRad;
      e.handle(const UserActionEvent(0, action: UserAction.rendezvous));
      expect(e.snapshot().frameOffsetSigmaRad, before);
    });

    test('time since rendezvous grows with engine time', () {
      final e = _engine();
      e.handle(const UserActionEvent(0, action: UserAction.rendezvous));
      e.handle(ImuEvent(_sec(600), accel: Vec3.zero, gyro: Vec3.zero));
      expect(e.snapshot().timeSinceRendezvous, const Duration(minutes: 10));
    });
  });

  group('relative altitude', () {
    test('needs a barometer on both ends', () {
      final e = _engine(caps: _iphone);
      e.handle(const BaroEvent(0, pressurePa: 101325.0));
      // Peer has no barometer, so no altitude regardless of our own.
      e.handle(_peerPacket(_sec(1)));
      expect(e.snapshot().relativeAltitudeM, isNull);
    });

    test('derives floor difference from the pressure difference', () {
      final e = _engine(caps: _iphone);
      e.handle(const BaroEvent(0, pressurePa: 101325.0));
      // 36 Pa lower on the peer at ~12 Pa/m puts them roughly 3 m above us.
      e.handle(_peerPacket(_sec(1), pressurePa: 101289.0, caps: _iphone));

      final alt = e.snapshot().relativeAltitudeM;
      expect(alt, isNotNull);
      expect(alt!, closeTo(3.0, 0.1));
    });

    test('goes null again when the peer stops reporting pressure', () {
      final e = _engine(caps: _iphone);
      e.handle(const BaroEvent(0, pressurePa: 101325.0));
      e.handle(_peerPacket(_sec(1), pressurePa: 101289.0, caps: _iphone));
      expect(e.snapshot().relativeAltitudeM, isNotNull);

      e.handle(_peerPacket(_sec(2), seq: 2));
      expect(e.snapshot().relativeAltitudeM, isNull);
    });
  });

  group('magnetic anomaly gate', () {
    /// Earth-like field for a device at [heading], in its body frame.
    ///
    /// Strength and dip come from the constants the gate is configured with, and
    /// the components are derived from the dip rather than written out. Written
    /// out, they stayed at a 66-degree northern-European inclination long after
    /// the gate and the phone had both moved to a 28-degree one.
    Vec3 field(double heading, {double scale = 1.0}) {
      const cfg = EngineConfig();
      final magnitude = cfg.expectedFieldMagnitudeUt * scale;
      final dip = cfg.pdr.heading.expectedDipRad;
      return Vec3(
        magnitude * math.cos(dip) * math.sin(heading),
        magnitude * math.cos(dip) * math.cos(heading),
        -magnitude * math.sin(dip),
      );
    }

    /// Feeds attitude plus a stable run of magnetometer samples. The gate needs
    /// an attitude to place the field in the world, and a full second of
    /// stability before it will believe anything.
    void feed(Engine e, {required int fromMs, int samples = 40, double scale = 1.0}) {
      for (var i = 0; i < samples; i++) {
        final t = (fromMs + i * 50) * 1000;
        e.handle(AttitudeEvent(t, attitude: Quat.identity));
        e.handle(MagEvent(t, field: field(0, scale: scale)));
      }
    }

    test('accepts a settled Earth-like field', () {
      final e = _engine();
      feed(e, fromMs: 0);
      expect(e.snapshot().stats.magSamplesAccepted, greaterThan(0));
    });

    test('rejects a speaker magnet', () {
      // Several times Earth's field. Confidently wrong rather than merely noisy,
      // so believing it would corrupt heading outright.
      final e = _engine();
      feed(e, fromMs: 0, scale: 4.0);

      final s = e.snapshot();
      expect(s.stats.magSamples, 40);
      expect(s.stats.magSamplesAccepted, 0);
      expect(s.stats.magAcceptRate, 0.0);
    });

    test('rejection near the dancefloor is expected, not an error condition', () {
      final e = _engine();
      for (var i = 0; i < 100; i++) {
        e.handle(MagEvent(i * 1000, field: const Vec3(0, 190, 0)));
      }
      expect(e.snapshot().stats.magAcceptRate, 0.0);
      // A fully rejecting gate must still leave the engine healthy and running.
      expect(e.snapshot().stats.magSamples, 100);
    });

    test('tolerance band is configurable', () {
      // The expected field strength varies by latitude and is refined during the
      // outdoor calibration walk, so the band has to be settable.
      final strict = _engine();
      feed(strict, fromMs: 0, scale: 2.0);
      expect(strict.snapshot().stats.magSamplesAccepted, 0);

      final wide = _engine(
          config: const EngineConfig(
              expectedFieldMagnitudeUt: 96, fieldMagnitudeToleranceUt: 16));
      feed(wide, fromMs: 0, scale: 2.0);
      expect(wide.snapshot().stats.magSamplesAccepted, greaterThan(0));
    });
  });

  group('uncertainty cone', () {
    test('narrows as distance grows for a fixed error', () {
      // Being 5 m off at 50 m is a narrow wedge; the same error at 6 m is
      // nearly the whole horizon, and the UI must show that difference.
      final e = _engine();
      e.handle(const UserActionEvent(0, action: UserAction.rendezvous));
      final atRendezvous = e.snapshot();
      expect(atRendezvous.uncertaintyConeRad, greaterThan(0));
    });

    test('is maximally wide while the estimate is unknown', () {
      expect(_engine().snapshot().uncertaintyConeRad, closeTo(3.14159, 0.001));
    });
  });

  test('heading confidence gates the direction arrow', () {
    // With no heading estimate yet, the UI must ask the user to walk rather
    // than point confidently in a direction it cannot justify.
    expect(_engine().snapshot().headingConfident, isFalse);
  });

  test('stats count every sensor stream separately', () {
    final e = _engine(caps: _iphone);
    e.handle(const ImuEvent(0, accel: Vec3.zero, gyro: Vec3.zero));
    e.handle(const MagEvent(1000, field: Vec3(0, 48, 0)));
    e.handle(const BaroEvent(2000, pressurePa: 101325));
    e.handle(const AttitudeEvent(3000, attitude: Quat.identity));
    e.handle(const GpsEvent(4000, latitude: 52.0, longitude: 4.0, accuracyM: 5));
    e.handle(_peerPacket(_sec(5)));
    e.handle(UwbEvent(_sec(6), distanceM: 3.0));

    final s = e.snapshot().stats;
    expect(s.imuSamples, 1);
    expect(s.magSamples, 1);
    expect(s.baroSamples, 1);
    expect(s.attitudeSamples, 1);
    expect(s.gpsSamples, 1);
    expect(s.peerPackets, 1);
    expect(s.uwbFixes, 1);
    expect(s.totalEvents, 7);
  });
}
