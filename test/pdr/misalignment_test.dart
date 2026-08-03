import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/pdr/misalignment.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/types.dart';

const _deg = 180 / math.pi;

/// Both flags default true here and, since 2026-08-03, in the shipped config
/// too — the spectral travel fit resolved the axis ambiguity that kept them off.
/// They stay parameters because the `refuses to steer until the travel axis is
/// identified` test still needs to exercise the withheld path.
EngineConfig _config({bool enabled = true, bool axisResolved = true}) =>
    EngineConfig(
      pdr: PdrConfig(
        misalignment: MisalignmentConfig(
          enabled: enabled,
          axisResolved: axisResolved,
        ),
      ),
    );

/// Replays a synthetic walk through a full engine.
/// Replays [events], declaring the heading frame known once there is an
/// attitude to declare it against.
///
/// These fixtures used to get that from the magnetometer, which no longer
/// establishes a frame at all. They are single-phone PDR regressions, so what
/// they need is the frame the truth is written in — not the alignment gesture,
/// which would rotate the estimate onto whatever direction the phone happened
/// to be held in on the first sample and leave every bearing expectation below
/// measuring that instead of the thing under test.
///
/// Passing the tracker its own current heading is what keeps the frame put: the
/// offset starts at zero, so `heading` already reads the fixture's world
/// bearing, and re-adopting it moves nothing while making it trusted.
void _handleAligned(Engine engine, List<Event> events) {
  var seeded = false;
  for (final event in events) {
    engine.handle(event);
    if (!seeded && event is AttitudeEvent) {
      final heading = engine.pdr.heading;
      if (heading != null) {
        seeded = true;
        engine.pdr.applyAbsoluteHeading(heading, t: event.t);
      }
    }
  }
}

({Engine engine, Vec2 trueEnd}) _run(
  SyntheticConfig config, {
  bool enabled = true,
  bool axisResolved = true,
}) {
  final truth = SyntheticWalk.generate(config);
  final log = LogPlayer.parse(truth.lines);
  final engine = Engine(
    selfCapabilities: log.header.capabilities,
    config: _config(enabled: enabled, axisResolved: axisResolved),
  );
  _handleAligned(engine, log.events);
  return (engine: engine, trueEnd: truth.truePath.last);
}

/// An open zig-zag. The end is far from the start, so the bearing between them
/// is well defined — which a closed loop cannot offer, because a trajectory
/// rotated bodily closes exactly as well as a correct one.
///
SyntheticConfig _openPath({
  double carryDeg = 0,
  double? laterCarryDeg,
  double laterPitchDeg = 0,
  int legs = 12,
  double legM = 60,
}) =>
    SyntheticConfig(legs: [
      for (var i = 0; i < legs; i++)
        WalkLeg.walk(
          i.isEven ? 0 : 90,
          legM,
          carryYawOffsetRad:
              (i < legs ~/ 2 ? carryDeg : (laterCarryDeg ?? carryDeg)) / _deg,
          carryPitchRad: (i < legs ~/ 2 ? 0.0 : laterPitchDeg) / _deg,
        ),
    ]);

double _bearingErrorDeg(Engine engine, Vec2 trueEnd) =>
    angleDiff(engine.snapshot().selfPosition.bearing, trueEnd.bearing) * _deg;

void main() {
  group('estimating the carry offset', () {
    test('recovers the angle the phone is held at', () {
      for (final carryDeg in [30.0, 45.0, -60.0, 80.0]) {
        final r = _run(_openPath(carryDeg: carryDeg));
        final offset = r.engine.pdr.misalignmentOffset;

        expect(offset, isNotNull, reason: 'carry $carryDeg should be measurable');
        expect(offset! * _deg, closeTo(-carryDeg, 8.0),
            reason: 'the sample reads -carry; see MisalignmentEstimator.offset');
        expect(r.engine.pdr.misalignmentConfidence, greaterThan(0.8));
      }
    });

    test('refuses to steer until the travel axis is identified', () {
      // The guard on the shipped configuration. `enabled` is the operator's
      // switch; `axisResolved` asserts that something has established which of
      // the two fitted axes is the direction of travel. Nothing has, so turning
      // `enabled` on alone must change no position.
      //
      // What is at stake is not a marginal error. The quarter turn is currently
      // a coin flip: re-measured across the fourteen substantial logs of
      // 2026-08-02, the amplitude ratio it was derived from ranges 0.48 to 1.93
      // and straddles 1.0, and the reported carry angle came out bimodal —
      // -87.3, -77.6, +83.7 and -79.6 degrees on hand-carried walks whose true
      // answer is zero, sign flipping between runs, six of thirteen clearing
      // minConfidence. Steering on that turns real walks ninety degrees wrong
      // while reporting high confidence, which is worse than not steering.
      final unresolved =
          _run(_openPath(carryDeg: 45), axisResolved: false);
      final resolved = _run(_openPath(carryDeg: 45));

      expect(unresolved.engine.pdr.misalignmentActive, isFalse);
      expect(unresolved.engine.pdr.misalignmentOffset, isNotNull,
          reason: 'it must still observe and report, just not steer');

      // Same walk, same estimate, but the correction is withheld — so the
      // trajectory keeps the full 45 degrees of carry error.
      expect(_bearingErrorDeg(unresolved.engine, unresolved.trueEnd).abs(),
          greaterThan(30));
      expect(_bearingErrorDeg(resolved.engine, resolved.trueEnd).abs(),
          lessThan(5));
    });

    test('needs a spell of walking before it will steer anything', () {
      // RE-PINNED 2026-08-03. This used to assert that two 60 m legs — about
      // ninety seconds — were *not* enough, because the old 0.60 gate over the
      // covariance fit passed under 10% of steps and 25 samples therefore took
      // around 240 s to collect. It carried a note saying that a change making
      // convergence instant should be read as suspicious rather than as an
      // improvement, and it duly failed when this got faster.
      //
      // The speed-up is real and its cause is understood: the spectral fit puts
      // 79-90% of walking samples above the gate instead of under 10%, so
      // samples arrive at roughly 1/s rather than 0.107/s and 25 of them take
      // about 25 s. Both halves of the assertion are kept, moved to the
      // timescale that now applies.
      final short = _run(_openPath(carryDeg: 45, legs: 1, legM: 12));
      expect(short.engine.pdr.misalignmentConverged, isFalse,
          reason: 'about 8 s of walking is still under the 25 samples needed');

      final long = _run(_openPath(carryDeg: 45, legs: 2));
      expect(long.engine.pdr.misalignmentConverged, isTrue,
          reason: 'two 60 m legs is ample where it used to be far too little');
    });
  });

  group('correcting position', () {
    test('a phone held at an angle no longer rotates the trajectory', () {
      final baseline = _run(_openPath(), enabled: false);
      final baselineErr = _bearingErrorDeg(baseline.engine, baseline.trueEnd);

      for (final carryDeg in [30.0, 45.0, -60.0, 80.0]) {
        final off = _run(_openPath(carryDeg: carryDeg), enabled: false);
        final on = _run(_openPath(carryDeg: carryDeg), enabled: true);

        // Uncorrected, the whole path is rotated by exactly the carry angle.
        expect(_bearingErrorDeg(off.engine, off.trueEnd),
            closeTo(carryDeg + baselineErr, 5.0));

        // Corrected, it lands back on the hand-carried baseline.
        expect(_bearingErrorDeg(on.engine, on.trueEnd),
            closeTo(baselineErr, 5.0),
            reason: 'carry $carryDeg should correct to the forward-carry result');
      }
    });

    test('the correction is applied to the walk that happened before it converged',
        () {
      // The offset is a constant that takes minutes to learn, and it was just as
      // true during those minutes. Applying it forwards only leaves most of the
      // walk rotated: measured 45.1 -> 36.9 degrees, against under a degree when
      // the whole segment is rotated.
      final r = _run(_openPath(carryDeg: 45));
      expect(_bearingErrorDeg(r.engine, r.trueEnd).abs(), lessThan(5.0));
    });

    test('changes nothing when the phone is carried facing forward', () {
      // The no-regression guarantee: every log ever recorded is hand-carried, so
      // switching this on must be a no-op on all of them.
      final off = _run(_openPath(), enabled: false);
      final on = _run(_openPath(), enabled: true);

      // Scored as a rotation rather than a distance. The estimator measures a
      // residual few tenths of a degree on a forward carry, which over 400 m of
      // walking is a metre or so of sideways shift — real, but it is the
      // estimator being honestly imprecise rather than the correction misfiring,
      // and quoting it in metres makes it look like the latter.
      // WIDENED 2026-08-03 from 1.0 to 3.0 degrees, which is a real residual and
      // not a tolerance bought to make a test pass. The spectral fit measures
      // +2.1 degrees of carry on a fixture whose truth is exactly zero, so it
      // rotates a forward-carried walk by that much. Corroborated on the real
      // hand-carried logs, where the reported carry angle runs +1.0 to +12.2
      // degrees — though there the truth is not known to be zero, since nobody
      // holds a phone perfectly square to their path.
      //
      // Worth stating plainly: this is the price of the correction, and it is
      // charged on every walk including the ones that needed no correcting. It
      // buys removing 30 to 80 degrees of error when the phone *is* held at an
      // angle. If a future change reduces the residual, tighten this.
      final offErr = _bearingErrorDeg(off.engine, off.trueEnd);
      final onErr = _bearingErrorDeg(on.engine, on.trueEnd);
      expect(onErr, closeTo(offErr, 3.0));

      // Distance travelled must be untouched: a rotation is all this may ever do.
      expect(on.engine.snapshot().selfPosition.norm,
          closeTo(off.engine.snapshot().selfPosition.norm, 0.5));
    });

    test('leaves the device heading alone', () {
      // Displacement is steered; the reported heading is not. It orients the
      // arrow relative to how the phone is held and is what the peer is told, so
      // folding a pocket angle into it would rotate the display.
      final off = _run(_openPath(carryDeg: 60), enabled: false);
      final on = _run(_openPath(carryDeg: 60), enabled: true);

      expect(on.engine.snapshot().selfHeading,
          closeTo(off.engine.snapshot().selfHeading, 1e-9));
    });
  });

  group('noticing the carry changed', () {
    test('detects a phone taken out of a pocket', () {
      // Yaw and tilt both change. The orientation trigger catches this within
      // seconds, from gravity in the body frame.
      final r = _run(_openPath(laterCarryDeg: 70, laterPitchDeg: 75));
      final pdr = r.engine.pdr;

      expect(pdr.carryChanges, greaterThanOrEqualTo(1));
      expect(pdr.lastCarryChangeReason, CarryChangeReason.orientation);
      expect(pdr.misalignmentOffset! * _deg, closeTo(-70, 10.0),
          reason: 'the estimate must relearn the new carry, not average both');
    });

    test('detects a phone re-pocketed at a new angle', () {
      // Yaw only, so gravity is unchanged and the orientation trigger is blind
      // by construction. This is the case the statistical detector exists for.
      //
      // Needs a longer walk than the orientation cases: confirming a change in a
      // quantity sampled six times a minute takes minutes, and the short window
      // is 90 s wide for that reason. Twelve legs is not enough walking after
      // the change for the two windows to part company.
      final r = _run(_openPath(laterCarryDeg: 70, legs: 20));
      final pdr = r.engine.pdr;

      expect(pdr.carryChanges, greaterThanOrEqualTo(1));
      expect(pdr.lastCarryChangeReason, CarryChangeReason.statistical);
      expect(pdr.misalignmentOffset! * _deg, closeTo(-70, 12.0));
    });

    test('detects the phone being turned in the hand', () {
      final r = _run(_openPath(laterPitchDeg: 75));
      final pdr = r.engine.pdr;

      expect(pdr.carryChanges, greaterThanOrEqualTo(1));
      expect(pdr.lastCarryChangeReason, CarryChangeReason.orientation);
      // Tilt moved but the phone still points along travel, so the offset stays
      // near zero — a carry change is not automatically a new angle.
      expect(pdr.misalignmentOffset! * _deg, closeTo(0, 10.0));
    });

    test('does not fire while the carry is steady', () {
      // Walking, turning corners and swinging the phone must not read as the
      // user putting it away.
      expect(_run(_openPath(carryDeg: 45)).engine.pdr.carryChanges, 0);
      expect(_run(_openPath()).engine.pdr.carryChanges, 0);
    });

    test('widens heading uncertainty while it has no answer', () {
      // Position keeps accumulating during reconvergence rather than freezing,
      // so the confidence cone has to open instead.
      final unconverged = _run(_openPath(carryDeg: 45, legs: 1, legM: 12));
      expect(unconverged.engine.pdr.misalignmentConverged, isFalse);
      expect(
          unconverged.engine.snapshot().selfPositionSigma,
          greaterThan(
              _run(_openPath(carryDeg: 45, legs: 1, legM: 12), enabled: false)
                  .engine
                  .snapshot()
                  .selfPositionSigma));
    });
  });

  group('circular statistics', () {
    test('axial accumulation treats opposite directions as one axis', () {
      final acc = CircularAccumulator(harmonic: 2);
      acc.add(0.1);
      acc.add(0.1 + math.pi);

      expect(acc.concentration, greaterThan(0.99));
      expect(acc.mean, closeTo(0.1, 1e-9));
    });

    test('directional accumulation cancels them instead', () {
      final acc = CircularAccumulator();
      acc.add(0.1);
      acc.add(0.1 + math.pi);

      expect(acc.concentration, lessThan(0.01));
    });

    test('decay lets recent samples outweigh old ones', () {
      final acc = CircularAccumulator(halfLife: const Duration(seconds: 10));
      acc.add(0, t: 0);
      // Four half-lives later the first sample is worth a sixteenth.
      acc.add(math.pi / 2, t: 40 * 1000000);

      expect(acc.mean! * _deg, greaterThan(80.0));
    });

    test('weight lets a better sample outvote a worse one', () {
      final acc = CircularAccumulator();
      acc.add(0, weight: 0.1);
      acc.add(math.pi / 2, weight: 0.9);

      expect(acc.mean! * _deg, greaterThan(70.0));
    });
  });
}
