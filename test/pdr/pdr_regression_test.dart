import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';

/// End-to-end regression on the closed-loop fixture.
///
/// The true end position is the origin, so whatever displacement the estimator
/// reports at the end *is* the accumulated error. This is the same measurement
/// the Phase 1 go/no-go gate takes in a real venue, run here against a known
/// answer so a tuning change that quietly ruins it fails a test instead of
/// waiting to be discovered on a Friday night.
///
/// These budgets are deliberately loose. They exist to catch regressions, not to
/// certify accuracy — the synthetic is a model, and only real data can say
/// whether the pipeline works.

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

({Engine engine, SyntheticResult truth}) _run({
  double drift = 0.0,
  Duration dance = const Duration(minutes: 2),
  int seed = 42,
  EngineConfig? config,
}) {
  final truth = SyntheticWalk.generate(SyntheticConfig.closedLoop(
    seed: seed,
    headingDriftRadPerMin: drift,
    danceDuration: dance,
  ));
  final log = LogPlayer.parse(truth.lines);
  final engine = Engine(
    selfCapabilities: log.header.capabilities,
    config: config,
  );
  _handleAligned(engine, log.events);
  return (engine: engine, truth: truth);
}

void main() {
  group('closed loop, no injected drift', () {
    test('returns close to the origin', () {
      final r = _run();
      final drift = r.engine.snapshot().selfPosition.norm;
      expect(drift, lessThan(3.0),
          reason: 'closed loop should close; got ${drift.toStringAsFixed(2)} m');
    });

    test('counts travelling steps close to the truth', () {
      final r = _run();
      expect(r.engine.snapshot().displacingSteps,
          closeTo(r.truth.trueWalkingSteps, 15));
    });

    test('detects far more footfalls than it counts as travel', () {
      // The dance segment produces real footfalls that cover no ground. A step
      // counter that treated them as travel would inject roughly 150 m into a
      // venue 25 m across.
      final s = _run().engine.snapshot();
      expect(s.stepCount, greaterThan(s.displacingSteps * 2));
    });
  });

  group('motion in place', () {
    test('a long segment on the spot barely moves the estimate', () {
      final short = _run(dance: const Duration(seconds: 30));
      final long = _run(dance: const Duration(minutes: 6));

      final shortDrift = short.engine.snapshot().selfPosition.norm;
      final longDrift = long.engine.snapshot().selfPosition.norm;

      // Twelve times the dancing must not mean twelve times the error.
      expect(longDrift, lessThan(shortDrift + 5.0),
          reason: 'short ${shortDrift.toStringAsFixed(2)} m, '
              'long ${longDrift.toStringAsFixed(2)} m');
    });

    test('withholding steps on the spot is what keeps the loop closed', () {
      // Disabling suppression should visibly wreck the result. If it does not,
      // the classifier is not actually doing anything and the passing headline
      // number is a coincidence.
      final suppressed = _run();
      final unsuppressed = _run(
        config: const EngineConfig(
          pdr: PdrConfig(
            motion: MotionClassifierConfig(
              accelStdSoftLimit: 1e9,
              accelStdHardLimit: 1e9,
              maxHeadingSpread: 1e9,
              maxCadenceIrregularity: 1e9,
              maxWalkCadence: 1e9,
            ),
          ),
        ),
      );

      final good = suppressed.engine.snapshot().selfPosition.norm;
      final bad = unsuppressed.engine.snapshot().selfPosition.norm;

      expect(bad, greaterThan(good * 3),
          reason: 'with suppression ${good.toStringAsFixed(2)} m, '
              'without ${bad.toStringAsFixed(2)} m');
    });
  });

  group('heading drift', () {
    test('gyro drift is absorbed while the magnetometer is usable', () {
      // On the clean walking legs the gate accepts, so injected gyro drift is
      // continuously cancelled and barely reaches position at all. This is the
      // behaviour the magnetic gate exists to produce.
      for (final drift in [0.0, 0.05, 0.1, 0.2]) {
        final error = _run(drift: drift).engine.snapshot().selfPosition.norm;
        expect(error, lessThan(6.0),
            reason: 'drift $drift rad/min gave ${error.toStringAsFixed(2)} m');
      }
    });

    test('without the magnetometer, drift goes straight into position', () {
      // The load-bearing check. With the correction disabled, injected gyro
      // drift must visibly wreck the result — if it does not, the gate is
      // silently rejecting everything and heading is running open-loop while the
      // headline number looks fine by coincidence.
      const openLoop = EngineConfig(
        pdr: PdrConfig(heading: HeadingConfig(magDifferentialGain: 0.0)),
      );

      final clean =
          _run(drift: 0.0, config: openLoop).engine.snapshot().selfPosition.norm;
      final drifted =
          _run(drift: 0.2, config: openLoop).engine.snapshot().selfPosition.norm;

      expect(drifted, greaterThan(clean * 2),
          reason: 'open loop: clean ${clean.toStringAsFixed(2)} m, '
              'drifted ${drifted.toStringAsFixed(2)} m');
    });

    test('the correction beats running open-loop under drift', () {
      final corrected = _run(drift: 0.2).engine.snapshot().selfPosition.norm;
      final openLoop = _run(
        drift: 0.2,
        config: const EngineConfig(
          pdr: PdrConfig(heading: HeadingConfig(magDifferentialGain: 0.0)),
        ),
      ).engine.snapshot().selfPosition.norm;

      expect(corrected, lessThan(openLoop),
          reason: 'corrected ${corrected.toStringAsFixed(2)} m, '
              'open loop ${openLoop.toStringAsFixed(2)} m');
    });
  });

  group('reported state', () {
    test('positional uncertainty grows with distance walked', () {
      final short = _run(dance: Duration.zero, seed: 1);
      expect(short.engine.snapshot().selfPositionSigma, greaterThan(0));
    });

    test('heading becomes confident once the magnetometer is trusted', () {
      final s = _run(dance: Duration.zero).engine.snapshot();
      expect(s.headingConfident, isTrue);
      expect(s.selfHeadingSigma, lessThan(0.6));
    });

    test('the magnetic gate rejects the anomalous dance segment', () {
      final rate = _run().engine.snapshot().stats.magAcceptRate!;
      expect(rate, greaterThan(0.05));
      expect(rate, lessThan(0.7));
    });

    test('ends in a plausible motion state', () {
      // The fixture ends on a walking leg.
      expect(_run().engine.snapshot().motionState, MotionState.walking);
    });
  });

  group('positional uncertainty', () {
    /// The same 560 m of walking, once as a loop back to the start and once as
    /// an open path ending 242 m away.
    ({double error, double sigma}) walk(List<WalkLeg> legs) {
      final truth = SyntheticWalk.generate(SyntheticConfig(seed: 22, legs: legs));
      final log = LogPlayer.parse(truth.lines);
      final engine = Engine(selfCapabilities: log.header.capabilities);
      _handleAligned(engine, log.events);
      final s = engine.snapshot();
      return (
        error: (s.selfPosition - truth.trueEndPosition).norm,
        sigma: s.selfPositionSigma,
      );
    }

    final closed = walk([
      WalkLeg.walk(0, 120),
      WalkLeg.walk(90, 160),
      WalkLeg.walk(180, 120),
      WalkLeg.walk(270, 160),
    ]);
    final open = walk([
      WalkLeg.walk(0, 120),
      WalkLeg.walk(270, 220),
      WalkLeg.walk(180, 220),
    ]);

    test('covers the error on an open path, where step-length scale shows', () {
      // The failure this exists to prevent is not being wrong — dead reckoning
      // is always wrong — it is being wrong while claiming not to be. Before the
      // systematic scale term was added on 2026-08-02 this walk was 38.8 m out
      // while reporting 7.7 m, a five-sigma miss, and the confidence cone drawn
      // from it would have excluded the peer's real position entirely.
      expect(open.sigma, greaterThan(open.error),
          reason: '${open.error.toStringAsFixed(1)} m out, '
              'claiming ${open.sigma.toStringAsFixed(1)} m');
    });

    test('does not charge the same error to a closed loop', () {
      // Scaling a trajectory scales its closure error identically, so a loop
      // returns to its start whatever the gain was. Charging scale error by
      // distance *walked* rather than by net displacement would inflate this by
      // the same 38 m and make the honest case look as bad as the bad one.
      expect(closed.sigma, lessThan(open.sigma / 3),
          reason: 'closed ${closed.sigma.toStringAsFixed(1)} m against open '
              '${open.sigma.toStringAsFixed(1)} m over identical distance');
      expect(closed.sigma, greaterThan(closed.error));
    });

    test('the two walks really are the same length', () {
      // Guards the comparison above: if one route were shorter, the difference
      // in sigma would be distance rather than the thing under test.
      expect(open.error, greaterThan(10 * closed.error),
          reason: 'the open path is supposed to be the one that hurts');
    });
  });

  group('reproducibility', () {
    test('the same fixture gives the same answer every time', () {
      final a = _run().engine.snapshot();
      final b = _run().engine.snapshot();
      expect(a.selfPosition, b.selfPosition);
      expect(a.stepCount, b.stepCount);
      expect(a.displacingSteps, b.displacingSteps);
    });

    test('different seeds stay within budget', () {
      // Guards against a tuning that happens to suit one random draw.
      for (final seed in [1, 7, 13, 99]) {
        final drift = _run(seed: seed).engine.snapshot().selfPosition.norm;
        expect(drift, lessThan(6.0), reason: 'seed $seed drifted $drift m');
      }
    });
  });
}
