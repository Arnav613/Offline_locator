import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/fusion/source_selection.dart';

/// A satellite pair: metres of separation error, no matter how long the night.
RangeCandidate _gpsRange(double m, {double sigma = 10.0}) =>
    RangeCandidate(EstimateSource.satellites, m, sigma);

/// Dead reckoning, whose sigma is the whole story — half a metre after a
/// meetup, tens of metres an hour later.
RangeCandidate _stepRange(double m, {required double sigma}) =>
    RangeCandidate(EstimateSource.steps, m, sigma);

void main() {
  group('choosing a distance', () {
    test('a fresh meetup beats a satellite fix', () {
      // The case a fixed ordering gets wrong. Seconds after a rendezvous the
      // filter is good to half a metre, which no consumer GNSS pair matches.
      final s = RelativeSolution.select(
        [_gpsRange(100), _stepRange(0.2, sigma: 0.5)],
        const [],
      );
      expect(s.rangeSource, EstimateSource.steps);
      expect(s.rangeM, 0.2);
    });

    test('and loses to it once the steps have drifted', () {
      // Same two sources, same code path, opposite winner — decided by the
      // numbers rather than by a rank, which is the point.
      final s = RelativeSolution.select(
        [_gpsRange(100), _stepRange(140, sigma: 45.0)],
        const [],
      );
      expect(s.rangeSource, EstimateSource.satellites);
    });

    test('a Bluetooth reading at touching distance beats everything', () {
      final s = RelativeSolution.select(
        [
          _gpsRange(30),
          RangeCandidate(EstimateSource.radio, 0.4, 0.5),
          _stepRange(12, sigma: 8.0),
        ],
        const [],
      );
      expect(s.rangeSource, EstimateSource.radio);
    });

    test('a Bluetooth reading at range disqualifies itself', () {
      // No threshold refuses this. The multipath term in the path-loss model
      // makes a far reading carry more uncertainty than distance, so it simply
      // loses — which is the behaviour a hard cutoff would have approximated
      // with a discontinuity.
      final s = RelativeSolution.select(
        [
          RangeCandidate(EstimateSource.radio, 15, 15.6),
          _stepRange(9, sigma: 4.0),
        ],
        const [],
      );
      expect(s.rangeSource, EstimateSource.steps);
    });

    test('nothing offered means nothing claimed', () {
      final s = RelativeSolution.select(const [], const []);
      expect(s.rangeM, isNull);
      expect(s.bearingRad, isNull);
      expect(s.vector, isNull);
      expect(s.isEmpty, isTrue);
      // Not zero. A zero sigma would read as perfect knowledge of a number
      // nobody stated.
      expect(s.rangeSigmaM, double.infinity);
      expect(s.bearingSigmaRad, math.pi);
    });

    test('a candidate that is not a number is ignored, not propagated', () {
      final s = RelativeSolution.select(
        [
          const RangeCandidate(EstimateSource.uwb, double.nan, 0.3),
          const RangeCandidate(EstimateSource.radio, 5, 0),
          _stepRange(9, sigma: 4.0),
        ],
        const [],
      );
      expect(s.rangeSource, EstimateSource.steps);
    });
  });

  group('choosing a direction', () {
    test('Bluetooth never offers one, so the bearing comes from elsewhere', () {
      // The headline case for choosing per quantity: the best distance in the
      // system has no direction in it at all, and used to be discarded for that.
      final s = RelativeSolution.select(
        [
          RangeCandidate(EstimateSource.radio, 0.4, 0.5),
          _stepRange(12, sigma: 8.0),
        ],
        const [BearingCandidate(EstimateSource.steps, 1.2, 0.3)],
      );
      expect(s.rangeSource, EstimateSource.radio);
      expect(s.bearingSource, EstimateSource.steps);
    });

    test('satellites can supply the distance while steps supply the arrow', () {
      // A pair standing still under a sky. The frame rotation is fitted from
      // walking, so there is no satellite bearing to be had — and the
      // separation was never in doubt.
      final s = RelativeSolution.select(
        [_gpsRange(42, sigma: 7)],
        const [BearingCandidate(EstimateSource.steps, 0.9, 0.4)],
      );
      expect(s.rangeSource, EstimateSource.satellites);
      expect(s.bearingSource, EstimateSource.steps);
      expect(s.rangeM, 42);
    });
  });

  group('composing the two', () {
    test('a distance with no direction is not a position', () {
      // Reachable, and it must not be papered over: placing a known distance at
      // an arbitrary bearing invents the one number the user acts on.
      final s = RelativeSolution.select([_gpsRange(42)], const []);
      expect(s.rangeM, 42);
      expect(s.vector, isNull);
    });

    test('a direction with no distance is not a position either', () {
      final s = RelativeSolution.select(
        const [],
        const [BearingCandidate(EstimateSource.steps, 0.5, 0.2)],
      );
      expect(s.bearingRad, 0.5);
      expect(s.vector, isNull);
    });

    test('the composed vector round-trips its two halves', () {
      // Bearings run clockwise from +y throughout the app; this is the one
      // place the convention is inverted, so it is worth pinning.
      const bearing = 2.1;
      final s = RelativeSolution.select(
        [_gpsRange(37)],
        const [BearingCandidate(EstimateSource.satellites, bearing, 0.1)],
      );
      final v = s.vector!;
      expect(v.norm, closeTo(37, 1e-9));
      expect(v.bearing, closeTo(bearing, 1e-9));
    });

    test('the composite can belong to neither source alone', () {
      // A Bluetooth distance at a satellite bearing. Neither source could have
      // produced this vector, and that is not a defect.
      final s = RelativeSolution.select(
        [
          RangeCandidate(EstimateSource.radio, 0.4, 0.5),
          _gpsRange(30, sigma: 9),
        ],
        const [BearingCandidate(EstimateSource.satellites, 1.0, 0.15)],
      );
      expect(s.rangeSource, EstimateSource.radio);
      expect(s.bearingSource, EstimateSource.satellites);
      expect(s.vector!.norm, closeTo(0.4, 1e-9));
    });
  });
}
