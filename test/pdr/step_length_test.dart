import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/pdr/step_detector.dart';
import 'package:offline_location/core/pdr/step_length.dart';
import 'package:offline_location/core/types.dart';

Step _step(double amplitude, {int index = 0}) => Step(
      t: index * 550000,
      peakAccel: kGravity + amplitude / 2,
      troughAccel: kGravity - amplitude / 2,
    );

List<Step> _steps(int count, double amplitude) =>
    List.generate(count, (i) => _step(amplitude, index: i));

void main() {
  group('estimation', () {
    test('longer strides bounce further and read as longer steps', () {
      final e = StepLengthEstimator();
      expect(e.estimate(_step(4.0)), greaterThan(e.estimate(_step(1.5))));
    });

    test('clamps implausible steps', () {
      // A knock against a table produces an enormous amplitude. Trusting it
      // would inject metres of travel from a single sample.
      final e = StepLengthEstimator();
      expect(e.estimate(_step(500.0)), lessThanOrEqualTo(e.config.maxStepM));
      expect(e.estimate(_step(0.0001)), greaterThanOrEqualTo(e.config.minStepM));
    });

    test('falls back to the default for a degenerate amplitude', () {
      final e = StepLengthEstimator();
      expect(e.estimate(_step(0.0)), e.config.defaultStepM);
    });

    test('produces plausible lengths for ordinary walking', () {
      final e = StepLengthEstimator();
      final length = e.estimate(_step(3.2));
      expect(length, greaterThan(0.4));
      expect(length, lessThan(0.9));
    });
  });

  group('uncertainty', () {
    test('is larger before calibration than after', () {
      // Before the outdoor walk the gain is a population average rather than
      // this user's, and the reported confidence should say so.
      final e = StepLengthEstimator();
      final before = e.sigmaFor(0.7);

      e.calibrate(knownDistanceM: 0.7 * 40, steps: _steps(40, 3.2));
      expect(e.sigmaFor(0.7), lessThan(before));
    });

    test('scales with step length', () {
      final e = StepLengthEstimator();
      expect(e.sigmaFor(1.0), greaterThan(e.sigmaFor(0.5)));
    });
  });

  group('calibration', () {
    test('solves a gain that reproduces the known distance', () {
      final e = StepLengthEstimator();
      final steps = _steps(40, 3.2);
      const trueDistance = 28.0;

      expect(e.calibrate(knownDistanceM: trueDistance, steps: steps), isTrue);
      expect(e.isCalibrated, isTrue);

      final total = steps.fold<double>(0, (sum, s) => sum + e.estimate(s));
      expect(total, closeTo(trueDistance, 0.5));
    });

    test('recovers a user whose stride differs from the default', () {
      final short = StepLengthEstimator();
      final tall = StepLengthEstimator();
      final steps = _steps(40, 3.2);

      short.calibrate(knownDistanceM: 0.55 * 40, steps: steps);
      tall.calibrate(knownDistanceM: 0.85 * 40, steps: steps);

      expect(short.estimate(_step(3.2)), closeTo(0.55, 0.02));
      expect(tall.estimate(_step(3.2)), closeTo(0.85, 0.02));
      expect(tall.k, greaterThan(short.k));
    });

    test('rejects an implausible result and keeps the previous gain', () {
      // The common failure: a poor GPS fix, or the user not actually walking the
      // calibration leg. Adopting the solved value would be worse than keeping
      // the population default.
      final e = StepLengthEstimator();
      final original = e.k;

      expect(e.calibrate(knownDistanceM: 200.0, steps: _steps(40, 3.2)), isFalse);
      expect(e.k, original);
      expect(e.isCalibrated, isFalse);
    });

    test('rejects empty or nonsensical input', () {
      final e = StepLengthEstimator();
      expect(e.calibrate(knownDistanceM: 20, steps: const []), isFalse);
      expect(e.calibrate(knownDistanceM: 0, steps: _steps(10, 3.2)), isFalse);
      expect(e.calibrate(knownDistanceM: -5, steps: _steps(10, 3.2)), isFalse);
    });

    test('restore brings back a gain from an earlier session', () {
      final e = StepLengthEstimator();
      e.restore(0.62);
      expect(e.k, 0.62);
      expect(e.isCalibrated, isTrue);
    });

    test('reset returns to the population default', () {
      final e = StepLengthEstimator();
      e.restore(0.62);
      e.reset();
      expect(e.k, const StepLengthConfig().weinbergK);
      expect(e.isCalibrated, isFalse);
    });
  });
}
