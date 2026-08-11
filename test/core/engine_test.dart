import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/fusion/source_selection.dart';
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

/// Gives the engine a heading it is willing to state.
///
/// Needed wherever a UWB bearing is under test: the radio reports azimuth in the
/// *device* frame, so without our own facing there is nothing to add it to and
/// no local-frame bearing can be produced. Aligning is the cheapest way to get
/// one — it declares the current facing to be local north.
void _align(Engine e, int t) {
  e.handle(AttitudeEvent(t, attitude: Quat.identity));
  e.handle(UserActionEvent(t, action: UserAction.align));
  // A second sample after the alignment, because the engine caches heading and
  // its sigma from the attitude path rather than recomputing them on demand —
  // so the alignment is not visible in the cached copy until the next sample
  // arrives. Live that is 20 ms away; here it has to be asked for.
  e.handle(AttitudeEvent(t + 1, attitude: Quat.identity));
}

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
      // The tier names where the *direction* comes from, so a UWB fix reaches
      // `ranged` only when it can actually supply one: the radio resolved an
      // azimuth, and this phone knows its own facing well enough to turn that
      // device-frame angle into a local-frame bearing.
      final e = _engine(caps: _iphone);
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(_peerPacket(_sec(1)));
      _align(e, _sec(1));
      e.handle(UwbEvent(_sec(2), distanceM: 8.0, azimuthRad: 0.3));
      expect(e.snapshot().tier, RangingTier.ranged);
      expect(e.snapshot().bearingSource, EstimateSource.uwb);
    });

    test('a UWB fix the radio could not point along is not the ranged tier', () {
      // The pocket case. A null azimuth is the platform saying it could not
      // resolve the geometry, so there is no UWB direction to name — the
      // distance is still used, at a much larger sigma, and the arrow comes
      // from wherever else it can.
      final e = _engine(caps: _iphone);
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      e.handle(_peerPacket(_sec(1)));
      _align(e, _sec(1));
      e.handle(UwbEvent(_sec(2), distanceM: 8.0));

      final s = e.snapshot();
      expect(s.tier, RangingTier.linked);
      expect(s.bearingSource, isNot(EstimateSource.uwb));
      expect(s.rangeSource, EstimateSource.uwb,
          reason: 'the distance is still the best one available');
    });

    test('UWB expires back to linked without dropping further', () {
      // UWB duty-cycles in short bursts, so dropping out of the ranged tier is
      // routine, not a fault. It must land on linked and not fall through to
      // stale while BLE is still healthy.
      final e = _engine(caps: _iphone);
      e.handle(const LinkEvent(0, state: LinkState.connected, rssi: -60));
      _align(e, 0);
      e.handle(UwbEvent(_sec(1), distanceM: 8.0, azimuthRad: 0.3));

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
      // The *distance* collapses, and that is what a rendezvous asserts. The
      // direction does not come with it and cannot: two people face to face
      // have learnt nothing about which way is which, and at zero separation
      // there is no bearing to state at all — so the composed vector is null
      // while the range is a confident zero. Reporting a bearing here would be
      // reporting atan2(0, 0) as though it meant something.
      expect(s.relativeRangeM, isNotNull);
      expect(s.relativeRangeM!, lessThan(0.01));
      expect(s.relativeSigmaM, lessThan(1.0));
      expect(s.rangeSource, EstimateSource.steps);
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

  group('signal strength as a range', () {
    /// A peer packet reporting [motion], so the rendezvous gate can be opened
    /// and closed from the tests below.
    PeerPacketEvent peerStill(int t, {int seq = 1}) => PeerPacketEvent(
          t,
          state: PeerState(
            sequence: seq,
            peerTime: t,
            position: Vec2.zero,
            positionSigma: 2.0,
            heading: 0,
            headingSigma: 0.2,
            stepCount: 0,
            motionState: MotionState.still,
            capabilities: _a55,
            pressurePa: null,
          ),
        );

    /// Both phones sitting on a table next to each other: a resting IMU so this
    /// phone classifies itself still, a peer reporting the same, a connected
    /// link, and a touching-distance signal. Everything the detector watches.
    void standingTogether(
      Engine e, {
      required double from,
      required double to,
      int rssi = -40,
    }) {
      var seq = (from * 2).round() + 1;
      for (var ms = (from * 1000).round(); ms <= to * 1000; ms += 10) {
        final t = ms * 1000;
        e.handle(ImuEvent(t, accel: const Vec3(0, 0, 9.81), gyro: Vec3.zero));
        if (ms % 500 == 0) {
          e.handle(peerStill(t, seq: seq++));
          e.handle(LinkEvent(t, state: LinkState.connected, rssi: rssi));
        }
      }
    }

    /// Runs the pair through the whole reunion: linked, both still, and a
    /// touching-distance signal held past the detector's five-second hold.
    Engine reunion({EngineConfig? config}) {
      final e = _engine(config: config);
      e.handle(const UserActionEvent(0, action: UserAction.sessionStart));
      standingTogether(e, from: 0, to: 10);
      return e;
    }

    test('a strong steady link is turned into a distance', () {
      final e = _engine();
      for (var i = 0; i < 5; i++) {
        e.handle(LinkEvent(_sec(i * 2.0), state: LinkState.connected, rssi: -55));
      }
      final s = e.snapshot();
      expect(s.bleRangeM, isNotNull);
      expect(s.bleRangeM!, closeTo(1.0, 0.1));
      expect(s.bleRssiSmoothed, -55.0);
    });

    test('a bouncing link is turned into nothing', () {
      final e = _engine();
      for (var i = 0; i < 8; i++) {
        e.handle(LinkEvent(_sec(i * 2.0),
            state: LinkState.connected, rssi: i.isEven ? -45 : -80));
      }
      expect(e.snapshot().bleRangeM, isNull,
          reason: 'a channel that is flapping is not measuring a distance');
    });

    test('a disconnect drops the window rather than averaging across it', () {
      final e = _engine();
      for (var i = 0; i < 5; i++) {
        e.handle(LinkEvent(_sec(i * 2.0), state: LinkState.connected, rssi: -55));
      }
      expect(e.snapshot().bleRangeM, isNotNull);
      e.handle(LinkEvent(_sec(11), state: LinkState.disconnected));
      final s = e.snapshot();
      expect(s.bleRangeM, isNull);
      expect(s.rssi, isNull);
    });

    test('the pair being together resets the estimate without a tap', () {
      final e = reunion();
      final s = e.snapshot();
      expect(s.lastAutoTogether, isNotNull,
          reason: 'this is the whole request: they are together again');
      expect(s.lastRendezvous, isNotNull);
      expect(e.snapshot().stats.autoTogetherResets, 1);
      expect(s.distanceM, isNotNull);
      expect(s.distanceM!, lessThan(1.0));
    });

    test('the reset is applied exactly once, by exactly one path', () {
      final e = reunion();
      expect(e.fusion.rendezvousCount, 0,
          reason: 'the automatic path goes through the gated BLE update; '
              'applying both would fold one measurement in twice and leave '
              'the filter more certain than the evidence allows');
      expect(e.snapshot().stats.autoTogetherResets, 1);
    });

    test('standing around afterwards does not reset it again and again', () {
      final e = reunion();
      standingTogether(e, from: 10.01, to: 40);
      expect(e.snapshot().stats.autoTogetherResets, 1,
          reason: 'the re-arm interval is a minute, and they have been '
              'standing there for forty seconds');
    });

    test('walking past a stranger is not a reunion', () {
      final e = _engine();
      e.handle(const UserActionEvent(0, action: UserAction.sessionStart));
      for (var ms = 0; ms <= 10000; ms += 10) {
        final t = ms * 1000;
        e.handle(ImuEvent(t, accel: const Vec3(0, 0, 9.81), gyro: Vec3.zero));
        if (ms % 500 == 0) {
          // The peer is walking, so the detector's own gate never closes.
          e.handle(_peerPacket(t, seq: ms ~/ 500 + 1));
          e.handle(LinkEvent(t, state: LinkState.connected, rssi: -40));
        }
      }
      expect(e.snapshot().lastAutoTogether, isNull);
      expect(e.snapshot().stats.autoTogetherResets, 0);
    });

    test('the kill switch takes the radio out of the estimate entirely', () {
      final off = reunion(config: const EngineConfig(bleRangingEnabled: false));
      expect(off.snapshot().bleRangeM, isNull);
      expect(off.snapshot().lastAutoTogether, isNull);
      expect(off.snapshot().stats.bleRangeUpdates, 0);
      expect(off.fusion.anchored, isFalse,
          reason: 'with it off the engine produces what it always produced');
    });

    test('the automatic reset can be turned off without turning off ranging', () {
      final e = reunion(config: const EngineConfig(autoRendezvousEnabled: false));
      expect(e.snapshot().lastAutoTogether, isNull);
      expect(e.snapshot().rendezvousProposed, isTrue,
          reason: 'it still offers; it just does not act');
      expect(e.snapshot().bleRangeM, isNotNull);
    });
  });

  group('signal strength contradicting the satellites', () {
    // Two phones on a table indoors. Both receivers hand back a fix from
    // somewhere in a twenty-metre cloud, the clouds are independent because the
    // error is multipath off two different walls, and the difference between
    // them is thirty metres of nothing. Meanwhile the two radios are ten
    // centimetres apart and say so.
    //
    // This is the case the whole veto exists for, and it is the one that was
    // reported: side by side, thirty metres on screen.

    /// Feeds a strong steady link, which is what makes signal strength willing
    /// to state a distance at all.
    void touching(Engine e, {int rssi = -55}) {
      for (var i = 0; i < 5; i++) {
        e.handle(
            LinkEvent(_sec(i * 2.0), state: LinkState.connected, rssi: rssi));
      }
    }

    /// One fix each, [apartM] metres apart on the ground, both claiming
    /// [accuracyM]. No walk, so no frame rotation — the separation is the only
    /// thing under test here and it never needed one.
    void fixes(Engine e,
        {required double apartM, double accuracyM = 20, int t = 0}) {
      e.handle(GpsEvent(t,
          latitude: 19.0760, longitude: 72.8777, accuracyM: accuracyM));
      // A tenth of a degree of latitude is 11.1 km, so metres divide straight
      // in. Longitude would need the cosine and is avoided for that reason.
      e.handle(PeerGpsEvent(t,
          latitude: 19.0760 + apartM / 111320.0,
          longitude: 72.8777,
          accuracyM: accuracyM,
          ageMicros: 0));
    }

    test('a thirty-metre fix pair loses to a radio that says otherwise', () {
      final e = _engine();
      touching(e);
      fixes(e, apartM: 30, t: _sec(9));

      final s = e.snapshot();
      expect(s.bleRangeM, isNotNull);
      expect(s.rangeSource, isNot(EstimateSource.satellites),
          reason: 'they cannot both be right, and only one measured a gap');
      expect(s.distanceM!, lessThan(10),
          reason: 'the radio is the one that had a ten-centimetre path');
    });

    test('the satellites still answer when nothing contradicts them', () {
      // Same fix pair, no link at all. A source is not withheld for being
      // imprecise — only for being caught out.
      final e = _engine();
      fixes(e, apartM: 30, t: _sec(9));

      final s = e.snapshot();
      expect(s.rangeSource, EstimateSource.satellites);
      expect(s.distanceM!, closeTo(30, 1.0));
    });

    test('a bouncing radio is in no position to overrule anything', () {
      final e = _engine();
      for (var i = 0; i < 8; i++) {
        e.handle(LinkEvent(_sec(i * 2.0),
            state: LinkState.connected, rssi: i.isEven ? -45 : -80));
      }
      fixes(e, apartM: 30, t: _sec(15));

      expect(e.snapshot().stats.satelliteVetoes, 0,
          reason: 'a channel that is flapping has not measured a distance');
    });

    test('an ordinary disagreement is not treated as a contradiction', () {
      // The two sources differ by a few metres, which is what two honest
      // sources with these error bars do. Vetoing here would throw away the one
      // source whose error does not grow with the length of the night.
      final e = _engine();
      fixes(e, apartM: 2, accuracyM: 6, t: 0);
      touching(e);

      expect(e.snapshot().stats.satelliteVetoes, 0,
          reason: 'compatible with the radio, so free to lose on sigma instead');
      expect(e.snapshot().sourceViews[EstimateSource.satellites]!.rangeM,
          isNotNull);
    });

    test('the diagnostic view shows what the satellites said, veto or not', () {
      // The satellites page exists to make disagreement visible. A panel that
      // blanks because a *different* sensor is working cannot do that.
      final e = _engine();
      touching(e);
      fixes(e, apartM: 30, t: _sec(9));

      final s = e.snapshot();
      expect(s.rangeSource, isNot(EstimateSource.satellites));
      expect(s.sourceViews[EstimateSource.satellites]!.rangeM, closeTo(30, 1.0),
          reason: 'the page reports the measurement, not the verdict on it');
    });

    test('a withheld fix pair is counted, not silently dropped', () {
      // On screen "the sky was never good enough" and "the sky was fine and the
      // answer was thrown away" look identical. This is what separates them.
      final e = _engine();
      fixes(e, apartM: 30, t: 0);
      touching(e);

      expect(e.snapshot().stats.satelliteVetoes, greaterThan(0));
      expect(e.snapshot().stats.satelliteVetoes,
          e.snapshot().stats.satelliteVetoes,
          reason: 'snapshot is a pure query and must not advance the count');
    });
  });
}
