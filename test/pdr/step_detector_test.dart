import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/pdr/step_detector.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/types.dart';

/// Feeds a whole log through the detector and returns the steps found.
List<Step> _detect(List<Event> events, {StepDetector? detector}) {
  final d = detector ?? StepDetector();
  final steps = <Step>[];
  for (final e in events.whereType<ImuEvent>()) {
    final s = d.update(e);
    if (s != null) steps.add(s);
  }
  return steps;
}

/// Synthesises a steady walk directly, bypassing the log layer.
List<ImuEvent> _walk({
  required int steps,
  double cadenceHz = 1.8,
  double amplitude = 1.6,
  int rateHz = 100,
  double noise = 0.0,
  int seed = 1,
}) {
  final rng = math.Random(seed);
  final stepPeriodUs = (kMicrosPerSecond / cadenceHz).round();
  final periodUs = (kMicrosPerSecond / rateHz).round();
  final endUs = stepPeriodUs * steps;

  final out = <ImuEvent>[];
  for (var t = 0; t < endUs; t += periodUs) {
    final phase = (t % stepPeriodUs) / stepPeriodUs * 2 * math.pi;
    final vertical = kGravity +
        amplitude * math.sin(phase) +
        0.35 * amplitude * math.sin(2 * phase) +
        (noise == 0 ? 0 : (rng.nextDouble() - 0.5) * 2 * noise);
    out.add(ImuEvent(t, accel: Vec3(0, vertical, 0), gyro: Vec3.zero));
  }
  return out;
}

void main() {
  group('steady walking', () {
    test('finds close to the true number of steps', () {
      final steps = _detect(_walk(steps: 60));
      // A step or two lost while the adaptive window fills is expected and
      // harmless; systematically missing or doubling is not.
      expect(steps.length, closeTo(60, 3));
    });

    test('survives realistic sensor noise', () {
      final clean = _detect(_walk(steps: 60, noise: 0.0)).length;
      final noisy = _detect(_walk(steps: 60, noise: 0.4)).length;
      expect((noisy - clean).abs(), lessThanOrEqualTo(3));
    });

    test('works across carriage amplitudes', () {
      // A phone in a coat pocket sees a fraction of what one in a hand does.
      // The adaptive threshold is the reason a single tuning covers both.
      for (final amplitude in [0.7, 1.6, 4.0]) {
        final steps = _detect(_walk(steps: 40, amplitude: amplitude));
        expect(steps.length, closeTo(40, 4),
            reason: 'amplitude $amplitude m/s^2');
      }
    });

    test('works across walking cadences', () {
      for (final cadence in [1.2, 1.8, 2.4]) {
        final steps = _detect(_walk(steps: 40, cadenceHz: cadence));
        expect(steps.length, closeTo(40, 4), reason: 'cadence $cadence Hz');
      }
    });

    test('reports interval and cadence matching the input', () {
      final steps = _detect(_walk(steps: 40, cadenceHz: 1.8));
      final withInterval = steps.where((s) => s.interval != null).toList();
      expect(withInterval, isNotEmpty);

      final meanCadence =
          withInterval.map((s) => s.cadenceHz!).reduce((a, b) => a + b) /
              withInterval.length;
      expect(meanCadence, closeTo(1.8, 0.15));
    });

    test('amplitude tracks the vertical bounce', () {
      // Weinberg's step length is a function of amplitude, so a monotonic
      // relationship here is what makes longer strides read as longer steps.
      final small = _detect(_walk(steps: 30, amplitude: 1.0));
      final large = _detect(_walk(steps: 30, amplitude: 3.0));

      double meanAmp(List<Step> s) =>
          s.map((x) => x.amplitude).reduce((a, b) => a + b) / s.length;

      expect(meanAmp(large), greaterThan(meanAmp(small)));
    });
  });

  group('false positives', () {
    test('a phone lying still produces no steps', () {
      // The case that breaks a fixed threshold: with no motion the standard
      // deviation collapses, and an adaptive threshold alone would sit inside
      // the noise floor and fire constantly. minProminence is the guard.
      final rng = math.Random(3);
      final events = <ImuEvent>[];
      for (var t = 0; t < 30 * kMicrosPerSecond; t += 10000) {
        events.add(ImuEvent(t.round(),
            accel: Vec3(
              (rng.nextDouble() - 0.5) * 0.04,
              kGravity + (rng.nextDouble() - 0.5) * 0.04,
              (rng.nextDouble() - 0.5) * 0.04,
            ),
            gyro: Vec3.zero));
      }
      expect(_detect(events), isEmpty);
    });

    test('refractory period rejects double-counted heel strikes', () {
      // 8 Hz is twice any human cadence; every other peak must be suppressed.
      final steps = _detect(_walk(steps: 80, cadenceHz: 8.0));
      final duration = 80 / 8.0;
      final impliedCadence = steps.length / duration;
      expect(impliedCadence, lessThanOrEqualTo(4.1),
          reason: 'refractory caps detection at 4 steps/second');
    });
  });

  group('robustness', () {
    test('an out-of-order sample cannot corrupt filter state', () {
      final d = StepDetector();
      final events = _walk(steps: 40);
      final steps = <Step>[];
      for (var i = 0; i < events.length; i++) {
        final s = d.update(events[i]);
        if (s != null) steps.add(s);
        // Inject a stale sample periodically, as batched native delivery does.
        if (i % 97 == 0 && i > 0) {
          d.update(ImuEvent(events[i].t - 50000,
              accel: events[i].accel, gyro: Vec3.zero));
        }
      }
      expect(steps.length, closeTo(40, 4));
    });

    test('a long gap does not report a bogus cadence', () {
      final d = StepDetector();
      _detect(_walk(steps: 20), detector: d);

      // Resume 30 seconds later: the first step back must not claim a 30-second
      // interval, which would otherwise poison the classifier's regularity.
      final resumed = _walk(steps: 20)
          .map((e) => ImuEvent(e.t + (30 * kMicrosPerSecond).round(),
              accel: e.accel, gyro: e.gyro))
          .toList();

      final steps = _detect(resumed, detector: d);
      expect(steps.first.interval, isNull);
    });

    test('reset clears all state', () {
      final d = StepDetector();
      _detect(_walk(steps: 20), detector: d);
      expect(d.stepCount, greaterThan(0));

      d.reset();
      expect(d.stepCount, 0);
      expect(d.threshold, isNull);
      expect(d.filteredMagnitude, isNull);
    });
  });

  group('against the synthetic fixture', () {
    test('counts walking steps on a dance-free closed loop', () {
      final synthetic = SyntheticWalk.generate(
          SyntheticConfig.closedLoop(danceDuration: Duration.zero));
      final log = LogPlayer.parse(synthetic.lines);

      final steps = _detect(log.events);
      expect(steps.length, closeTo(synthetic.trueWalkingSteps, 5));
    });

    test('fires throughout the dance segment, as designed', () {
      // Documents the division of responsibility: the detector is supposed to
      // find these footfalls. Suppressing their displacement belongs to the
      // motion classifier, and conflating the two here would hide real steps
      // taken while walking through a crowded dancefloor.
      final withDance = SyntheticWalk.generate(SyntheticConfig.closedLoop(
          danceDuration: const Duration(minutes: 2)));
      final withoutDance = SyntheticWalk.generate(
          SyntheticConfig.closedLoop(danceDuration: Duration.zero));

      final danceSteps = _detect(LogPlayer.parse(withDance.lines).events).length;
      final walkSteps = _detect(LogPlayer.parse(withoutDance.lines).events).length;

      expect(danceSteps, greaterThan(walkSteps),
          reason: 'dancing generates footfalls that cover no ground');
    });
  });
}
