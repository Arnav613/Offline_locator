import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/pdr/motion_classifier.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/pdr/step_detector.dart';
import 'package:offline_location/core/types.dart';

Step _step(int index, {double intervalS = 0.55, double amplitude = 3.0}) => Step(
      t: (index * intervalS * kMicrosPerSecond).round(),
      peakAccel: kGravity + amplitude / 2,
      troughAccel: kGravity - amplitude / 2,
      interval: index == 0 ? null : Duration(microseconds: (intervalS * kMicrosPerSecond).round()),
    );

/// Drives the classifier with a run of steps at a given accel level.
MotionClassifier _run({
  required int steps,
  required double accelStd,
  double intervalS = 0.55,
  double? intervalJitter,
  double? heading,
  double? headingSpread,
  MotionClassifier? classifier,
  int seed = 5,
}) {
  final c = classifier ?? MotionClassifier();
  final rng = math.Random(seed);
  var t = 0.0;

  for (var i = 0; i < steps; i++) {
    final interval = intervalJitter == null
        ? intervalS
        : intervalS * (1 + (rng.nextDouble() - 0.5) * 2 * intervalJitter);
    t += interval;

    final h = headingSpread == null
        ? heading
        : (heading ?? 0) + (rng.nextDouble() - 0.5) * 2 * headingSpread;

    c.updateAccel(accelStd: accelStd, t: (t * kMicrosPerSecond).round());
    c.addStep(
      Step(
        t: (t * kMicrosPerSecond).round(),
        peakAccel: kGravity + 1.5,
        troughAccel: kGravity - 1.5,
        interval: i == 0 ? null : Duration(microseconds: (interval * kMicrosPerSecond).round()),
      ),
      heading: h,
    );
  }
  return c;
}

void main() {
  group('still', () {
    test('low acceleration reads as still whatever the detector claimed', () {
      final c = MotionClassifier();
      c.updateAccel(accelStd: 0.05, t: 0);
      expect(c.state, MotionState.still);
    });

    test('still takes priority over any step evidence', () {
      // If acceleration is this low, whatever the step detector thought it saw
      // was noise, and accepting it would let position wander while the phone
      // sits on a table.
      final c = _run(steps: 10, accelStd: 0.05, heading: 0);
      expect(c.state, MotionState.still);
    });
  });

  group('walking', () {
    test('steady cadence, steady heading, moderate acceleration', () {
      final c = _run(steps: 12, accelStd: 1.2, heading: 0.7);
      expect(c.state, MotionState.walking);
    });

    test('needs several steps before committing', () {
      // Reporting "walking" on one step would let displacement accumulate on no
      // evidence at all.
      final c = MotionClassifier();
      c.updateAccel(accelStd: 1.2, t: 0);
      c.addStep(_step(0), heading: 0);
      expect(c.state, isNot(MotionState.walking));
    });

    test('rounding a corner is believed', () {
      // Heading spread alone must not convict: turning a corner is ordinary
      // walking, and discarding those steps would lose real travel.
      final c = _run(steps: 14, accelStd: 1.2, heading: 0, headingSpread: 1.4);
      expect(c.state, MotionState.walking);
      expect(c.travelConfidence, greaterThan(0));
    });

    test('a single hesitant step is believed', () {
      final c = _run(steps: 14, accelStd: 1.2, heading: 0.2, intervalJitter: 0.45);
      expect(c.state, MotionState.walking);
    });

    test('real hand-carried walking is fully believed', () {
      // MEASURED 2026-08-01: walking on the A55 in-hand sits at accelStd p50
      // 2.19, p95 2.66, max 3.00. The whole of that range must survive intact —
      // the previous thresholds cut through its middle and discarded 62% of a
      // fifteen-minute walk.
      for (final accelStd in [2.19, 2.66, 3.00]) {
        final c = _run(steps: 14, accelStd: accelStd, heading: 0.3);
        expect(c.state, MotionState.walking,
            reason: 'accelStd $accelStd is ordinary walking, not motion in place');
        expect(c.travelConfidence, 1.0,
            reason: 'measured walking must not be discounted at all');
      }
    });
  });

  group('in place', () {
    test('sustained violent motion is decisive on its own', () {
      // Above the hard limit no second opinion is required, and it has to stay
      // that way: motion on the spot is the one activity the other two features
      // cannot see, since jumping holds a heading (spread p50 0.09, lower than
      // walking's 0.25) and keeps a metronomic beat.
      //
      // 11.0 rather than the old 5.2 because the limit moved from 5.0 to 10.6 on
      // 2026-08-02, when real jumping was finally recorded: it reads accelStd
      // p05 11.01, while walking never exceeds 10.17.
      final c = _run(steps: 14, accelStd: 11.0, heading: 0.0);
      expect(c.state, MotionState.inPlace);
      expect(c.travelConfidence, 0);
    });

    test('several moderate signals together convict', () {
      // accelStd 9.9 sits 0.875 of the way up the 5.0-to-10.6 ramp, headings
      // scattered over +-3.1 rad saturate the spread doubt, and the interval
      // jitter adds most of a third. Well past the two-doubt bar.
      final c = _run(
        steps: 14,
        accelStd: 9.9,
        heading: 0,
        headingSpread: 3.1,
        intervalJitter: 0.8,
      );
      expect(c.state, MotionState.inPlace);
      expect(c.travelConfidence, 0);
    });

    test('a cadence no human produces is decisive on its own', () {
      // Not evidence about the activity: it means the detector is mistiming
      // footfalls, and a mistimed footfall has no length worth trusting. On the
      // 2026-08-01 walk, letting these through as merely doubtful moved
      // closed-loop error from 20.1 m to 23.4 m.
      final c = _run(steps: 14, accelStd: 2.2, heading: 0.2, intervalS: 0.25);
      expect(c.features!.cadenceHz, greaterThan(3.0));
      expect(c.travelConfidence, 0);
      expect(c.state, MotionState.inPlace);
    });

    test('one moderate signal alone does not', () {
      final c = _run(steps: 14, accelStd: 4.2, heading: 0.3);
      expect(c.state, MotionState.walking);
      expect(c.travelConfidence, 1.0);
    });

    test('confidence falls off gradually rather than at a cliff', () {
      // The bug this replaces: displacement was gated on a boolean, so a step
      // either counted in full or vanished. Partial doubt must cost partial
      // distance.
      //
      // accelStd 7.8 is exactly half way up the 5.0-to-10.6 ramp. The heading
      // limit is set tight here so that any scatter at all saturates the second
      // doubt outright, making the total a clean 1.5 of the 2 needed rather than
      // something that depends on where the seeded headings happened to land.
      final partial = MotionClassifier(
          config: const MotionClassifierConfig(maxHeadingSpread: 0.01));
      _run(
        steps: 14,
        accelStd: 7.8,
        heading: 0,
        headingSpread: 1.0,
        classifier: partial,
      );
      expect(partial.features!.headingSpread, greaterThan(0.02));
      expect(partial.travelConfidence, closeTo(0.5, 1e-9));
      expect(partial.state, MotionState.walking,
          reason: 'partially believed is still travelling, just discounted');
    });

    test('doubt cannot latch', () {
      // The failure that cost 62% of the 2026-08-01 walk: one window grazed the
      // decisive threshold, the state latched, and because ordinary walking sits
      // permanently above the old exit threshold it could never release.
      final c = _run(steps: 14, accelStd: 11.0, headingSpread: 2.5);
      expect(c.state, MotionState.inPlace);

      _run(steps: 6, accelStd: 2.2, heading: 0.0, classifier: c);
      expect(c.state, MotionState.walking,
          reason: 'ordinary walking must recover immediately, with no hysteresis '
              'left to trap it');
      expect(c.travelConfidence, 1.0);
    });
  });

  group('stairs', () {
    test('a sustained pressure change outranks the gait features', () {
      final c = MotionClassifier();
      // ~12 Pa/m, so 5 Pa/s is roughly 0.4 m/s of climb.
      var pressure = 101325.0;
      for (var i = 0; i < 30; i++) {
        final t = (i * 0.2 * kMicrosPerSecond).round();
        pressure -= 1.0;
        c.updatePressure(pressurePa: pressure, t: t);
      }
      _run(steps: 12, accelStd: 1.2, heading: 0.1, classifier: c);
      expect(c.state, MotionState.stairs);
    });

    test('stairs still contribute displacement', () {
      // Climbing stairs genuinely moves you horizontally too. Suppressing it
      // would lose real travel every time someone uses the upstairs bar.
      expect(MotionState.stairs.contributesDisplacement, isTrue);
    });
  });

  group('features', () {
    test('cadence irregularity separates steady from erratic', () {
      final steady = _run(steps: 14, accelStd: 1.2, heading: 0);
      final erratic = _run(steps: 14, accelStd: 1.2, heading: 0, intervalJitter: 0.6);
      expect(steady.features!.cadenceIrregularity,
          lessThan(erratic.features!.cadenceIrregularity));
    });

    test('heading spread handles wraparound', () {
      // Headings either side of north are two degrees apart, not 358. A linear
      // standard deviation would report enormous spread for a straight walk.
      final c = MotionClassifier();
      var t = 0.0;
      for (var i = 0; i < 10; i++) {
        t += 0.55;
        final heading = i.isEven ? 0.02 : -0.02;
        c.updateAccel(accelStd: 1.2, t: (t * kMicrosPerSecond).round());
        c.addStep(
          Step(
            t: (t * kMicrosPerSecond).round(),
            peakAccel: kGravity + 1.5,
            troughAccel: kGravity - 1.5,
            interval: const Duration(milliseconds: 550),
          ),
          heading: heading,
        );
      }
      expect(c.features!.headingSpread, lessThan(0.1));
    });

    test('heading spread is null until enough headings are known', () {
      final c = _run(steps: 2, accelStd: 1.2, heading: 0);
      expect(c.features?.headingSpread, isNull);
    });

    test('reports cadence matching the input', () {
      final c = _run(steps: 14, accelStd: 1.2, intervalS: 0.5, heading: 0);
      expect(c.features!.cadenceHz, closeTo(2.0, 0.1));
    });
  });

  test('reset clears state', () {
    final c = _run(steps: 14, accelStd: 11.0, headingSpread: 2.5);
    expect(c.state, MotionState.inPlace);
    c.reset();
    expect(c.state, MotionState.unknown);
    expect(c.features, isNull);
    expect(c.travelConfidence, 0);
  });

  test('thresholds are configurable', () {
    // 5.2 is ordinary walking under the shipped constants — the pocket-carried
    // log of 2026-08-02 sits at p50 3.51 and p95 4.83 — so the default must
    // acquit it and a stricter config must convict the very same input.
    final byDefault = _run(steps: 14, accelStd: 5.2, heading: 0.2);
    expect(byDefault.state, MotionState.walking);

    final strict = MotionClassifier(
        config: const MotionClassifierConfig(
            accelStdHardLimit: 5.0, accelStdSoftLimit: 3.4));
    _run(steps: 14, accelStd: 5.2, heading: 0.2, classifier: strict);
    expect(strict.state, MotionState.inPlace,
        reason: 'these were the constants until 2026-08-02, and this is the '
            'walking they were discarding');
  });

  test('inPlace keeps wire value 3 so old builds still decode', () {
    // Byte 14 of the BLE state packet carries this. Renaming the concept must
    // not renumber it, or a phone on the previous build reads the wrong state.
    expect(MotionState.inPlace.wireValue, 3);
    expect(MotionState.fromWire(3), MotionState.inPlace);
    expect(MotionState.inPlace.contributesDisplacement, isFalse);
  });
}
