import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/truth/geo.dart';
import 'package:offline_location/core/truth/gps_truth.dart';
import 'package:offline_location/core/truth/track_fit.dart';
import 'package:offline_location/core/types.dart';

/// Mumbai, where the walks are actually being recorded. Latitude matters here:
/// a degree of longitude is 105 km at 19 N and 111 km at the equator, and a
/// projection that ignores that would report a 6% east-west scale error as
/// dead-reckoning error.
const double kLat = 19.0760;
const double kLon = 72.8777;

void main() {
  group('LocalTangentPlane', () {
    test('projects the origin to zero', () {
      final plane = LocalTangentPlane.at(kLat, kLon);
      final p = plane.project(kLat, kLon);
      expect(p.x, closeTo(0, 1e-9));
      expect(p.y, closeTo(0, 1e-9));
    });

    test('a degree of latitude is about 110.8 km at this latitude', () {
      final plane = LocalTangentPlane.at(kLat, kLon);
      expect(plane.project(kLat + 1, kLon).y, closeTo(110700, 300));
    });

    test('longitude shrinks with the cosine of latitude', () {
      final plane = LocalTangentPlane.at(kLat, kLon);
      // 111.32 km at the equator times cos(19.076 deg).
      final expected = 111320 * math.cos(kLat * math.pi / 180);
      expect(plane.project(kLat, kLon + 1).x, closeTo(expected, 300));
    });

    test('north and east have the right signs', () {
      final plane = LocalTangentPlane.at(kLat, kLon);
      expect(plane.project(kLat + 0.001, kLon).y, greaterThan(0));
      expect(plane.project(kLat, kLon + 0.001).x, greaterThan(0));
    });

    test('round-trips through unproject', () {
      final plane = LocalTangentPlane.at(kLat, kLon);
      final (lat, lon) = plane.unproject(const Vec2(150, -220));
      final back = plane.project(lat, lon);
      expect(back.x, closeTo(150, 1e-6));
      expect(back.y, closeTo(-220, 1e-6));
    });

    test('a 100 m displacement measures 100 m', () {
      final plane = LocalTangentPlane.at(kLat, kLon);
      // 100 m north, converted to degrees and back.
      final (lat, lon) = plane.unproject(const Vec2(0, 100));
      expect(plane.project(lat, lon).norm, closeTo(100, 1e-6));
    });
  });

  group('TrackFit', () {
    /// An L-shaped walk, which has extent on both axes and so determines a
    /// rotation. A straight line would not: every rotation about the line is
    /// equally good, and the fit would be free to report anything.
    List<Vec2> lShape() => const [
          Vec2(0, 0),
          Vec2(0, 10),
          Vec2(0, 20),
          Vec2(10, 20),
          Vec2(20, 20),
        ];

    test('recovers a pure rotation', () {
      final truth = lShape();
      const theta = 0.4;
      final estimate = [for (final p in truth) p.rotated(-theta)];

      final fit = TrackFit.solve(estimate, truth, fitScale: false)!;
      expect(fit.rotationRad, closeTo(theta, 1e-9));
      expect(fit.scale, 1.0);
      expect(fit.rmsM, closeTo(0, 1e-9));
    });

    test('recovers a rotation, a scale and a translation together', () {
      final truth = lShape();
      const theta = -0.9;
      const scale = 1.08;
      const shift = Vec2(37, -12);
      final estimate = [
        for (final p in truth) ((p - shift) * (1 / scale)).rotated(-theta)
      ];

      final fit = TrackFit.solve(estimate, truth)!;
      expect(fit.rotationRad, closeTo(theta, 1e-9));
      expect(fit.scale, closeTo(scale, 1e-9));
      expect(fit.rmsM, closeTo(0, 1e-9));
    });

    test('a short step length shows up as scale above 1', () {
      final truth = lShape();
      // The estimator believed every stride was 10% shorter than it was, so its
      // track is 10% small and the truth is 1/0.9 times bigger.
      final estimate = [for (final p in truth) p * 0.9];

      final fit = TrackFit.solve(estimate, truth)!;
      expect(fit.scale, closeTo(1 / 0.9, 1e-9));
      expect(fit.rotationRad, closeTo(0, 1e-9));
    });

    test('apply and unapply are inverses', () {
      final truth = lShape();
      final estimate = [for (final p in truth) (p * 0.8).rotated(0.3)];
      final fit = TrackFit.solve(estimate, truth)!;

      for (final p in estimate) {
        final round = fit.unapply(fit.apply(p));
        expect(round.x, closeTo(p.x, 1e-9));
        expect(round.y, closeTo(p.y, 1e-9));
      }
    });

    test('rotationRad has the bearing sign the comparison assumes', () {
      // The convention the whole comparison rests on: subtracting rotationRad
      // from a bearing in the estimator's frame gives a true bearing. Getting
      // this backwards would negate the reported frame offset and the drift rate
      // with it, and every other test here would still pass.
      final truth = lShape();
      const theta = 0.35;
      final estimate = [for (final p in truth) p.rotated(-theta)];
      final fit = TrackFit.solve(estimate, truth, fitScale: false)!;

      final leg = truth[3] - truth[2]; // due east in the true frame
      final estimatedLeg = estimate[3] - estimate[2];
      expect(
        angleDiff(estimatedLeg.bearing - fit.rotationRad, leg.bearing),
        closeTo(0, 1e-9),
      );
    });

    test('refuses a track that never moved', () {
      // A phone on a table admits every rotation equally. Reporting one of them
      // as measured is worse than reporting nothing.
      final still = [for (var i = 0; i < 20; i++) const Vec2(0, 0)];
      final truth = [for (var i = 0; i < 20; i++) Vec2(i * 0.01, 0)];
      expect(TrackFit.solve(still, truth), isNull);
      expect(TrackFit.solve(truth, still), isNull);
    });

    test('scores a genuine match as coherent and noise as incoherent', () {
      final truth = lShape();
      final matching = [for (final p in truth) (p * 0.9).rotated(0.3)];
      expect(TrackFit.solve(matching, truth)!.coherence, closeTo(1.0, 1e-9));

      // Two independent scatters of the same size. Arithmetically a rotation
      // exists; physically it means nothing.
      final rng = math.Random(7);
      Vec2 blob() => Vec2(rng.nextDouble() * 10 - 5, rng.nextDouble() * 10 - 5);
      final noiseA = [for (var i = 0; i < 60; i++) blob()];
      final noiseB = [for (var i = 0; i < 60; i++) blob()];
      expect(TrackFit.solve(noiseA, noiseB)!.coherence, lessThan(0.4));
    });

    test('minCoherence rejects a fit the data does not determine', () {
      final rng = math.Random(11);
      Vec2 blob() => Vec2(rng.nextDouble() * 10 - 5, rng.nextDouble() * 10 - 5);
      final noiseA = [for (var i = 0; i < 60; i++) blob()];
      final noiseB = [for (var i = 0; i < 60; i++) blob()];
      expect(TrackFit.solve(noiseA, noiseB, minCoherence: 0.5), isNull);
      // And it must not reject a real one.
      final truth = lShape();
      final matching = [for (final p in truth) p.rotated(0.3)];
      expect(TrackFit.solve(matching, truth, minCoherence: 0.5), isNotNull);
    });

    test('refuses fewer than two pairs', () {
      expect(TrackFit.solve([Vec2.zero], [Vec2.zero]), isNull);
      expect(TrackFit.solve([], []), isNull);
    });

    test('reports the residual it could not fit', () {
      final truth = [
        const Vec2(0, 0),
        const Vec2(0, 20),
        const Vec2(20, 20),
        const Vec2(20, 0),
      ];
      // One corner pulled 4 m out of place.
      final estimate = [
        const Vec2(0, 0),
        const Vec2(0, 20),
        const Vec2(24, 20),
        const Vec2(20, 0),
      ];
      final fit = TrackFit.solve(estimate, truth, fitScale: false)!;
      expect(fit.rmsM, greaterThan(0.5));
      expect(fit.maxM, greaterThan(fit.rmsM));
    });
  });

  group('GpsTruth', () {
    /// Walks [legs] in the true frame and hands the estimator a version of it
    /// turned by [frameOffset], shrunk by [stepScale], and turned a further
    /// [driftPerMin] radians per minute to imitate a gyro walking away.
    ///
    /// The heading error is applied to each *increment* rather than to the
    /// finished track, because that is what a drifting gyro actually does: every
    /// step is laid down at the heading believed at the time, so the path
    /// spirals. Rotating the completed track instead would swing it bodily about
    /// a distant origin, which is a different shape and would let this test pass
    /// against an estimator that measured drift wrongly.
    ///
    /// A vector rotated counter-clockwise has its *bearing* reduced, so the
    /// increments are rotated by the negative of the heading error to make the
    /// estimator's bearings read high by it.
    GpsTruth walk({
      double frameOffset = 0.0,
      double stepScale = 1.0,
      double driftPerMin = 0.0,
      double accuracyM = 4.0,
      double speedMps = 1.4,
      int samplesPerLeg = 43,
      List<Vec2>? legs,
    }) {
      final plane = LocalTangentPlane.at(kLat, kLon);
      final truth = GpsTruth(windowSpan: const Duration(seconds: 30));

      // A closed 60 m square by default: four legs, one metre and a bit per
      // second, one fix per second.
      final route = legs ??
          const [Vec2(0, 1), Vec2(1, 0), Vec2(0, -1), Vec2(-1, 0)];

      var position = Vec2.zero;
      var estimate = Vec2.zero;
      var t = 0;
      for (final leg in route) {
        for (var i = 0; i < samplesPerLeg; i++) {
          t += Duration.microsecondsPerSecond;
          final minutes = t / kMicrosPerSecond / 60.0;
          final headingError = frameOffset + driftPerMin * minutes;

          final increment = leg * speedMps;
          position = position + increment;
          estimate = estimate + (increment * stepScale).rotated(-headingError);

          final (lat, lon) = plane.unproject(position);
          truth.add(
            GpsEvent(
              t,
              latitude: lat,
              longitude: lon,
              accuracyM: accuracyM,
              courseRad: leg.bearing,
              speedMps: speedMps,
            ),
            estimate: estimate,
            // The device heading in the estimator's own frame reads high by the
            // heading error, for the same reason the increments do.
            estimateHeading: wrapPi(leg.bearing + headingError),
          );
        }
      }
      return truth;
    }

    test('a perfect estimator scores near zero', () {
      final c = walk().comparison!;
      expect(c.used, greaterThan(100));
      // Sub-millimetre; the residue is the lat/lon round trip on tens of metres.
      expect(c.rigidFit.rmsM, closeTo(0, 1e-4));
      expect(c.similarityFit.scale, closeTo(1.0, 1e-6));
      expect(c.currentErrorM, closeTo(0, 1e-4));
    });

    test('recovers a constant frame offset without calling it an error', () {
      // The yaw origin is arbitrary by construction, so a bodily rotation is not
      // a mistake and must not be scored as one.
      final c = walk(frameOffset: 0.7).comparison!;
      expect(c.rigidFit.rotationRad, closeTo(0.7, 1e-6));
      expect(c.rigidFit.rmsM, closeTo(0, 1e-4));
      expect(c.headingDriftRadPerMin!, closeTo(0, 1e-6));
    });

    test('reads the frame offset the same way from course over ground', () {
      // A completely independent path to the same quantity: positions versus
      // directions. They must agree, or one of the two sign conventions is wrong.
      final c = walk(frameOffset: 0.7).comparison!;
      expect(c.courseOffsetRad!, closeTo(c.rigidFit.rotationRad, 1e-6));
      expect(c.courseOffsetConcentration, closeTo(1.0, 1e-6));
    });

    test('a short step length appears as scale, and correcting it clears it', () {
      final c = walk(stepScale: 0.92).comparison!;
      expect(c.similarityFit.scale, closeTo(1 / 0.92, 1e-6));
      // The discriminating test, and the one that works on any route: letting a
      // single constant move collapses the residual to nothing.
      expect(c.similarityFit.rmsM, lessThan(0.01));
      expect(c.rigidFit.rmsM, greaterThan(1.0));
      expect(c.estimateDistanceM, lessThan(c.truthDistanceM));
    });

    test('on a straight walk a step-length error is along-track', () {
      // The along/cross split reads cleanly only when the route has one
      // direction. See the next test for why a loop is different.
      final c = walk(
        stepScale: 0.9,
        legs: const [Vec2(0, 1)],
        samplesPerLeg: 120,
      ).comparison!;
      expect(c.alongTrackRmsM, greaterThan(c.crossTrackRmsM * 5));
    });

    test('on a closed loop a step-length error reads as cross-track', () {
      // Not a defect — a fact about loops, and the reason the summary leads with
      // the scale test rather than this ratio. Shrinking a square pulls every
      // point towards the centre, and on the legs "towards the centre" is
      // sideways to the way the walker was going. An estimator whose stride was
      // short therefore looks, by this split alone, like one whose heading was
      // wrong.
      final c = walk(stepScale: 0.9).comparison!;
      expect(c.crossTrackRmsM, greaterThan(c.alongTrackRmsM));
      // What still tells them apart, on any route:
      expect(c.similarityFit.rmsM, lessThan(c.rigidFit.rmsM * 0.05));
      expect(c.headingDriftRadPerMin!.abs(), lessThan(0.005));
    });

    test('measures the heading drift rate', () {
      // 2 deg/min, which is roughly what an uncorrected consumer gyro does.
      const rate = 2 * math.pi / 180;
      final c = walk(driftPerMin: rate).comparison!;
      expect(c.headingDriftRadPerMin, isNotNull);
      expect(c.headingDriftRadPerMin!, closeTo(rate, rate * 0.15));
      // Drift is a rotation, so it has to land across the track, not along it.
      expect(c.crossTrackRmsM, greaterThan(c.alongTrackRmsM));
    });

    test('drift and a constant offset are told apart', () {
      final steady = walk(frameOffset: 1.2).comparison!;
      final drifting = walk(frameOffset: 1.2, driftPerMin: 0.02).comparison!;

      expect(steady.headingDriftRadPerMin!.abs(), lessThan(1e-6));
      expect(drifting.headingDriftRadPerMin!, closeTo(0.02, 0.005));
      // Both start from the same offset; only one of them is an error. Compared
      // against each other rather than a fixed threshold, because the absolute
      // figure depends on how long the walk was — which is the point: drift is
      // unbounded and a constant offset is not.
      expect(steady.rigidFit.rmsM, lessThan(0.01));
      expect(drifting.rigidFit.rmsM, greaterThan(steady.rigidFit.rmsM * 20));
    });

    /// A square loop with [stillSeconds] of standing in one place in the middle,
    /// and [noiseM] of independent scatter on every fix. This is the shape of a
    /// real test walk: out, a stretch on a dancefloor, back.
    GpsTruth walkWithPause({
      required int stillSeconds,
      double noiseM = 3.0,
      double driftPerMin = 0.0,
      int seed = 3,
    }) {
      final rng = math.Random(seed);
      final plane = LocalTangentPlane.at(kLat, kLon);
      final truth = GpsTruth(windowSpan: const Duration(seconds: 30));
      // Box-Muller, so the scatter is Gaussian like a real receiver's rather
      // than uniform, which has no tails and is easier to filter than reality.
      double gauss() =>
          math.sqrt(-2 * math.log(1 - rng.nextDouble())) *
          math.cos(2 * math.pi * rng.nextDouble());

      var position = Vec2.zero;
      var estimate = Vec2.zero;
      var t = 0;

      void emit({required bool moving, required Vec2 increment, required double bearing}) {
        t += Duration.microsecondsPerSecond;
        final headingError = driftPerMin * (t / kMicrosPerSecond / 60.0);
        position = position + increment;
        estimate = estimate + increment.rotated(-headingError);
        final (lat, lon) = plane.unproject(
          Vec2(position.x + gauss() * noiseM, position.y + gauss() * noiseM),
        );
        truth.add(
          GpsEvent(
            t,
            latitude: lat,
            longitude: lon,
            accuracyM: noiseM,
            courseRad: moving ? bearing : null,
            speedMps: moving ? 1.4 : 0.0,
          ),
          estimate: estimate,
          estimateHeading: wrapPi(bearing + headingError),
        );
      }

      const legs = [Vec2(0, 1), Vec2(1, 0)];
      for (final leg in legs) {
        for (var i = 0; i < 45; i++) {
          emit(moving: true, increment: leg * 1.4, bearing: leg.bearing);
        }
      }
      // The dancefloor: footfalls, no ground covered, and a receiver still
      // reporting a fix every second.
      for (var i = 0; i < stillSeconds; i++) {
        emit(moving: false, increment: Vec2.zero, bearing: 0);
      }
      for (final leg in const [Vec2(0, -1), Vec2(-1, 0)]) {
        for (var i = 0; i < 45; i++) {
          emit(moving: true, increment: leg * 1.4, bearing: leg.bearing);
        }
      }
      return truth;
    }

    test('a stationary stretch does not invent a frame offset', () {
      // The bug this guards: two minutes standing still gives a GNSS cloud
      // several metres wide, which clears any spread threshold while containing
      // no shape. Solving a rotation from it yields a uniformly random angle,
      // and a single such window is enough to drag the drift slope anywhere.
      final c = walkWithPause(stillSeconds: 120).comparison!;

      // No window may sit entirely inside the stationary stretch. Those run from
      // t=90s to t=210s.
      for (final w in c.windows) {
        final insidePause = w.start >= 90 * Duration.microsecondsPerSecond &&
            w.end <= 210 * Duration.microsecondsPerSecond;
        expect(insidePause, isFalse,
            reason: 'window ${w.start} .. ${w.end} was solved from noise');
      }
    });

    test('a short walk is subdivided so a drift rate can still be fitted', () {
      // Three minutes at the 60 s ceiling gives three windows, and losing one to
      // a stationary stretch leaves two — one short of a slope. The drift rate
      // is the most diagnostic number here, and a short walk is exactly what a
      // tester does first, so the window shrinks to keep it available.
      final c = walkWithPause(stillSeconds: 60, driftPerMin: 0.02).comparison!;
      expect(c.windows.length, greaterThanOrEqualTo(3));
      expect(c.headingDriftRadPerMin, isNotNull);
    });

    test('a long session still uses the full window, not a shrunken one', () {
      // The subdivision is a floor-raiser for short walks, not a change of
      // behaviour: a session long enough for the ceiling keeps it, so drift
      // within a single window stays small next to drift across the session.
      // The helper builds its GpsTruth with a 30 s ceiling.
      final c = walk(samplesPerLeg: 200).comparison!;
      final longest = c.windows
          .map((w) => w.end - w.start)
          .reduce((a, b) => a > b ? a : b);
      expect(longest, greaterThan(25 * Duration.microsecondsPerSecond));
      expect(longest, lessThan(30 * Duration.microsecondsPerSecond));
    });

    test('a stationary stretch does not corrupt the drift rate', () {
      const rate = 2 * math.pi / 180;
      final c = walkWithPause(stillSeconds: 120, driftPerMin: rate).comparison!;
      expect(c.headingDriftRadPerMin, isNotNull);
      // Noisy fixes and a two-minute hole, so the tolerance is wide — but the
      // sign and the order of magnitude have to survive, and before the
      // coherence gate this came out negative and three times too large.
      expect(c.headingDriftRadPerMin!, greaterThan(0));
      expect(c.headingDriftRadPerMin!, closeTo(rate, rate * 0.6));
    });

    test('receiver scatter does not inflate the distance walked', () {
      // Four 63 m legs is 252 m of real ground. Summed fix to fix, 3 m of
      // scatter on 300 fixes adds roughly 1.2 km of walking that never happened.
      final c = walkWithPause(stillSeconds: 120, noiseM: 3.0).comparison!;
      expect(c.truthDistanceM, greaterThan(180));
      expect(c.truthDistanceM, lessThan(330));
      // The estimator covered the same ground, so the ratio must be near 1 even
      // though both tracks are measured through the noise.
      expect(c.stepLengthFactor, closeTo(1.0, 0.15));
    });

    test('poor fixes are recorded but kept out of the scoring', () {
      final truth = GpsTruth(maxAccuracyM: 15.0);
      final plane = LocalTangentPlane.at(kLat, kLon);
      for (var i = 0; i < 30; i++) {
        final position = Vec2(i.toDouble(), i.toDouble());
        final (lat, lon) = plane.unproject(position);
        truth.add(
          GpsEvent(
            i * 1000000,
            latitude: lat,
            longitude: lon,
            // Every third fix is the sort a phone reports before it has settled.
            accuracyM: i % 3 == 0 ? 45.0 : 5.0,
          ),
          estimate: position,
          estimateHeading: 0,
        );
      }
      final c = truth.comparison!;
      expect(c.fixes, 30);
      expect(c.used, 20);
    });

    test('says nothing at all until there is something to say', () {
      final truth = GpsTruth();
      expect(truth.comparison, isNull);
      expect(truth.truthInEstimateFrame, isEmpty);

      // One fix is a position, not a track.
      truth.add(
        const GpsEvent(0, latitude: kLat, longitude: kLon, accuracyM: 5),
        estimate: Vec2.zero,
        estimateHeading: 0,
      );
      expect(truth.comparison, isNull);
    });

    test('a walk that never went anywhere yields no fit', () {
      // Standing still under a clear sky: GNSS noise scatters a few metres and a
      // fit made from it would be pure noise reported as a frame offset.
      final truth = GpsTruth();
      for (var i = 0; i < 60; i++) {
        truth.add(
          GpsEvent(i * 1000000, latitude: kLat, longitude: kLon, accuracyM: 5),
          estimate: Vec2.zero,
          estimateHeading: 0,
        );
      }
      expect(truth.comparison, isNull);
    });

    test('the origin is taken from the first usable fix, not the first fix', () {
      final truth = GpsTruth(maxAccuracyM: 10);
      // A 60 m fix a long way off, of the kind a cold receiver produces.
      truth.add(
        const GpsEvent(0, latitude: kLat + 0.01, longitude: kLon, accuracyM: 60),
        estimate: Vec2.zero,
        estimateHeading: 0,
      );
      truth.add(
        const GpsEvent(1000000, latitude: kLat, longitude: kLon, accuracyM: 4),
        estimate: Vec2.zero,
        estimateHeading: 0,
      );
      expect(truth.plane!.originLatDeg, kLat);
      expect(truth.samples.first.usable, isFalse);
    });

    test('the overlay lands on the estimate when the estimate is right', () {
      final truth = walk(frameOffset: 0.5);
      final overlay = truth.truthInEstimateFrame;
      final used = truth.samples.where((s) => s.usable).toList();

      expect(overlay, hasLength(used.length));
      for (var i = 0; i < overlay.length; i++) {
        // Sub-millimetre. The residue is the lat/lon round trip and the rotation
        // arithmetic, on coordinates of tens of metres.
        expect((overlay[i] - used[i].estimate).norm, lessThan(1e-3));
      }
    });

    test('a NaN course never reaches the circular mean', () {
      // The adapters send NaN for "the receiver did not say". One reaching an
      // accumulator would poison every angle in it, silently and with no error.
      final c = walk().comparison!;
      expect(c.courseOffsetRad!.isNaN, isFalse);
      expect(c.courseOffsetConcentration.isNaN, isFalse);
    });
  });
}
