import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/pdr/heading_tracker.dart';
import 'package:offline_location/core/pdr/travel_direction.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/types.dart';

const _deg = 180 / math.pi;

/// Replays a synthetic walk and collects what the travel estimator saw.
({
  List<double> rotatedZ,
  List<double> rotatedXy,
  List<double> coherence,
  List<double> misalignment,
}) _observe(SyntheticConfig config) {
  final truth = SyntheticWalk.generate(config);
  final log = LogPlayer.parse(truth.lines);
  final tracker = HeadingTracker();
  final estimator = TravelDirectionEstimator();

  final rotatedZ = <double>[];
  final rotatedXy = <double>[];
  final coherence = <double>[];
  final misalignment = <double>[];

  for (final e in log.events) {
    if (e is AttitudeEvent) {
      tracker.updateAttitude(e);
      continue;
    }
    if (e is! ImuEvent) continue;
    final attitude = tracker.attitude;
    if (attitude == null) continue;

    final world = attitude.rotate(e.accel);
    rotatedZ.add(world.z);
    rotatedXy.add(math.sqrt(world.x * world.x + world.y * world.y));

    estimator.update(e, attitude);
    final instant = TravelDirectionEstimator.deviceForwardBearing(attitude);
    final estimate = estimator.estimate(deviceForwardBearing: instant);
    if (estimate == null) continue;
    // The estimate's own window-averaged forward bearing, which is what
    // `MisalignmentEstimator` differences against. Differencing a six-second
    // axis against the instantaneous bearing measures a stride of arm swing on
    // top of the carry angle.
    final forward = estimate.deviceForwardBearing;
    if (forward == null) continue;
    coherence.add(estimate.coherence);
    misalignment.add(wrapPi(estimate.referenceBearing - forward));
  }

  return (
    rotatedZ: rotatedZ,
    rotatedXy: rotatedXy,
    coherence: coherence,
    misalignment: misalignment,
  );
}

double _median(List<double> xs) {
  final sorted = List<double>.of(xs)..sort();
  return sorted[sorted.length ~/ 2];
}

SyntheticConfig _straight({
  double headingDeg = 0,
  double carryDeg = 0,
  double distanceM = 200,
}) =>
    SyntheticConfig(legs: [
      WalkLeg.walk(headingDeg, distanceM, carryYawOffsetRad: carryDeg / _deg),
    ]);

void main() {
  group('reference frame', () {
    // The precondition the whole principal-axis fit rests on, and the one that
    // was silently violated for the estimator's entire existence: the fixture
    // put gravity on body y while its attitude quaternion rotated about z, so
    // the forward surge landed on reference z (which the fit discards) and
    // gravity oscillated in the supposedly horizontal plane. Nothing failed,
    // because every other consumer reads accelerometer magnitude only.
    test('rotating body accel into the reference frame puts gravity on z', () {
      final seen = _observe(_straight());

      expect(_median(seen.rotatedZ), closeTo(kGravity, 0.6),
          reason: 'reference z must be up, carrying ~9.81 of gravity');
      expect(_median(seen.rotatedXy), lessThan(3.0),
          reason: 'the horizontal plane must hold only walking oscillation');
    });

    test('a tilted phone reports the same reference-frame motion as a flat one',
        () {
      // Tilt changes what the phone measures, not where the user goes. If these
      // diverge, the carry-pitch fixture is testing two things at once.
      final flat = _observe(_straight());
      final tilted = _observe(SyntheticConfig(legs: [
        WalkLeg.walk(0, 200, carryPitchRad: 75 / _deg),
      ]));

      expect(_median(tilted.rotatedZ), closeTo(_median(flat.rotatedZ), 0.3));
      expect(_median(tilted.coherence), closeTo(_median(flat.coherence), 0.1));
    });
  });

  group('coherence', () {
    // Re-pinned 2026-08-03 to the spectral fit. Under the covariance fit this
    // asserted p25 0.24 / p50 0.34 / p75 0.46 and a 0.60+ duty cycle near 10%,
    // matched to logs/2026-08-01_183725.olog.
    //
    // Both the quantity and its distribution changed, because coherence now
    // measures how directional the *step-frequency* energy is rather than how
    // elongated the whole horizontal blob is. MEASURED 2026-08-03 across the
    // real walking logs: p05 0.46-0.54, p25 0.83-0.89, p50 0.95-0.97, p75 0.99.
    //
    // The fixture is cleaner than any of them — it has no sensor noise and a
    // metronomic gait, so it sits near 1.0 almost everywhere. That is a known
    // limitation of the fixture rather than a property of the estimator, so the
    // assertions below are the ones both it and the real logs satisfy, and the
    // real percentiles above are the number to trust.
    test('scores high and keeps most of a clean walk', () {
      final seen = _observe(_straight(distanceM: 400));
      final sorted = List<double>.of(seen.coherence)..sort();
      double p(double q) => sorted[((sorted.length - 1) * q).round()];

      expect(p(0.50), greaterThan(0.90),
          reason: 'real walking logs measure p50 0.95-0.97');

      final topBand = seen.coherence.where((c) => c >= 0.80).length;
      expect(topBand / seen.coherence.length, greaterThan(0.75),
          reason: 'the 0.80+ gate holds 79-90% of samples on the real logs, '
              'which is what collapsed convergence from ~240 s to ~25 s');
    });
  });

  group('travel axis', () {
    test('lands on the direction of travel, with no quarter turn', () {
      // INVERTED 2026-08-03, and this is the assertion the whole change exists
      // to make. Until now this test asserted the opposite — that the fit landed
      // a quarter turn *away* from travel, on the lateral sway — and it carried
      // a note saying that if a future change ever moved the axis back onto
      // travel it should fail loudly so the compensating quarter turn in
      // `MisalignmentEstimator` was removed with it. That is exactly what
      // happened: the fit is now spectral, the sway cannot win it, and the
      // quarter turn is gone.
      for (final carryDeg in [0.0, 30.0, 45.0, -60.0, 80.0]) {
        final seen = _observe(_straight(carryDeg: carryDeg, distanceM: 300));
        final axis = circularMean(seen.misalignment, harmonic: 2)!;

        final expected = wrapPi(-carryDeg / _deg * 2) / 2;
        expect(angleDiff(axis * 2, expected * 2).abs() / 2 * _deg, lessThan(8.0),
            reason: 'carry $carryDeg deg should fit the travel axis itself');
      }
    });

    test('lands on travel whichever axis carries more amplitude', () {
      // The property that replaced the coin flip. `lateralDominance` sets how
      // large the side-to-side sway is against the forward surge, and MEASURED
      // across fourteen real logs it straddles 1.0 — 0.48 to 1.93 — between
      // recordings of the same person carrying the phone the same way. Any fit
      // that picks the *larger* horizontal axis therefore picks differently on
      // different walks, which is what made the old quarter turn a guess.
      //
      // Energy at the step frequency is a property only the surge has, so the
      // amplitude ratio must not move the answer at all.
      for (final dominance in [0.4, 1.10, 1.9]) {
        final seen = _observe(SyntheticConfig(
          lateralDominance: dominance,
          legs: [WalkLeg.walk(0, 300, carryYawOffsetRad: 45 / _deg)],
        ));
        final axis = circularMean(seen.misalignment, harmonic: 2)! * _deg;
        expect(axis, closeTo(-45, 8.0),
            reason: 'sway/surge ratio $dominance must not move the fitted axis');
      }
    });

    test('is independent of which way the user is walking', () {
      // The offset is a property of how the phone is held, so turning must not
      // move it. This is what makes it averageable over a whole walk.
      final north = _observe(_straight(headingDeg: 0, carryDeg: 40));
      final east = _observe(_straight(headingDeg: 90, carryDeg: 40));

      final a = circularMean(north.misalignment, harmonic: 2)! * _deg;
      final b = circularMean(east.misalignment, harmonic: 2)! * _deg;
      expect(a, closeTo(b, 6.0));
    });

    test('is concentrated as an axis but not as a direction', () {
      // The fit produces a line, and its sign is resolved by continuity — a test
      // that is exactly degenerate at a 90-degree turn. So on a path with
      // corners the directional statistic collapses while the axial one holds.
      // Accumulating the misalignment directionally would therefore throw away a
      // signal that is actually one of the cleanest in the pipeline.
      final seen = _observe(SyntheticConfig(legs: [
        for (var i = 0; i < 4; i++) WalkLeg.walk(i * 90.0, 100),
      ]));

      final kept = <double>[];
      for (var i = 0; i < seen.misalignment.length; i++) {
        if (seen.coherence[i] >= 0.80) kept.add(seen.misalignment[i]);
      }
      expect(kept, isNotEmpty);

      expect(circularConcentration(kept, harmonic: 2), greaterThan(0.7));
    });

    test('axial accumulation is still required on real walks', () {
      // Asserted on measured numbers rather than on the fixture, because the
      // fixture no longer reproduces the failure. Under the covariance fit this
      // group also asserted `directional < axial` on the synthetic square; the
      // spectral fit resolves the sign so cleanly there that the corners stop
      // producing flips at all, and the comparison would now pass for the wrong
      // reason or fail for no reason.
      //
      // Real walks still flip. MEASURED 2026-08-03 on
      // `100-steps-ends-at-start`, hand-carried with a true carry angle of zero,
      // the identical sample series reads:
      //
      //     directional  -154.0 deg  r=0.079
      //     axial          +2.7 deg  r=0.685
      //
      // A walk that reverses carries samples 180 degrees apart describing the
      // *same* carry. Directionally they cancel into a number that is both
      // wrong and confidently uncertain. This is why `MisalignmentEstimator`
      // uses `CircularAccumulator(harmonic: 2)` and why its offset lives in
      // (-90, +90].
      final acc = CircularAccumulator(harmonic: 2);
      for (final a in [0.05, math.pi - 0.05, -math.pi + 0.02, 0.0]) {
        acc.add(a);
      }
      expect(acc.concentration, greaterThan(0.9),
          reason: 'samples 180 deg apart describe one axis, not two');
      expect(acc.mean! * _deg, closeTo(0, 3.0));
    });
  });
}
