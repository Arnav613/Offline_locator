@Tags(['real-log'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/pdr/heading_tracker.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/types.dart';

/// The Phase 1 go/no-go recording: 15m42s, six laps of an 85x50 m building with
/// the phone hand-carried, four ground-truth marks all dropped on the same spot.
///
/// This is the only real measurement the tuning rests on, so it is asserted
/// rather than merely remembered. Every constant that changed on 2026-08-01 —
/// the motion classifier's limits, the synthetic fixture's amplitude — was
/// changed because of numbers from this file, and a regression in any of them
/// shows up here first.
///
/// The log itself cannot be committed: it is 36 MB, and `logs/` and `*.olog` are
/// excluded from the repository. So this suite skips when the file is absent
/// rather than failing, and the synthetic regression suite carries the load on
/// machines that do not have it.
const _logPath = 'logs/2026-08-01_183725.olog';

void main() {
  final file = File(_logPath);
  if (!file.existsSync()) {
    // Announced, not silent. A skipped regression test that says nothing is
    // indistinguishable from a passing one.
    test('real walk regression', () {}, skip: 'no $_logPath on this machine — '
        'pull it with: adb pull /sdcard/Android/data/com.arnav.offline_location/'
        'files/logs $_logPath');
    return;
  }

  late ParsedLog log;
  late Engine engine;
  late ReplayResult result;

  setUpAll(() async {
    log = await readLogFile(_logPath);
    engine = Engine(selfCapabilities: log.header.capabilities);
    result = LogPlayer.replayAnnotated(engine, log, sampleEvery: 50);
  });

  /// Distance the estimator believes was walked, summed along the trajectory.
  double pathLength() {
    var total = 0.0;
    var prev = result.snapshots.first.state.selfPosition;
    for (final s in result.snapshots) {
      total += (s.state.selfPosition - prev).norm;
      prev = s.state.selfPosition;
    }
    return total;
  }

  test('the log is intact and on the hardware clock', () {
    expect(log.errors, isEmpty);
    expect(engine.snapshot().stats.outOfOrderEvents, 0,
        reason: 'out-of-order events mean the native adapter is stamping '
            'arrival time rather than the hardware sensor clock');
    // Span measured across the sensor streams rather than every event, because
    // this recording predates the fix for the link starting before the sensor
    // clock was readable: it still carries a LinkEvent stamped 0, which drags
    // `log.span` out to 12308 minutes and divides every reported rate by 778.
    // New recordings will not have it; asserting on the sensors is the check
    // that actually means "the hardware clock is sane" either way.
    final sensor = log.events.where((e) => e.kind != 'link' && e.kind != 'user');
    final sensorSpan = (sensor.last.t - sensor.first.t) / kMicrosPerSecond;
    expect(sensorSpan, inInclusiveRange(900, 1000));
    // 125 Hz over 15m42s.
    final imu = log.events.where((e) => e.kind == 'imu').length;
    expect(imu / sensorSpan, inInclusiveRange(100.0, 140.0),
        reason: 'IMU rate collapsed — check the native adapter and the span');
  });

  test('walking is not discarded as motion on the spot', () {
    final s = engine.snapshot();
    final suppressed = (s.stepCount - s.displacingSteps) / s.stepCount;

    // THE regression this file exists for. The shipped thresholds discarded 62%
    // of this walk: one window grazed the decisive acceleration limit, the
    // classifier latched, and because hand-carried walking sits permanently
    // above the old exit threshold it could never release. This recording
    // contains no motion on the spot at all beyond roughly a minute spent
    // standing still, so almost every step must survive.
    expect(suppressed, lessThan(0.10),
        reason: 'suppressed ${(suppressed * 100).toStringAsFixed(0)}% of '
            '${s.stepCount} steps; it was 62% before 2026-08-01');
    expect(s.stepCount, inInclusiveRange(1500, 1650));
  });

  test('closed-loop error stays within budget and does not grow', () {
    // All four marks were dropped on the same physical spot, so the error at
    // each one is simply the distance of the estimate from the origin.
    final marks = result.labelled('ground_truth');
    expect(marks.length, 4);

    final errors = marks.skip(1).map((m) => m.state.selfPosition.norm).toList();
    final formatted = errors.map((e) => '${e.toStringAsFixed(1)} m').join(', ');
    final path = pathLength();

    // Budgeted as a *fraction of distance walked*, not as a number of metres.
    //
    // Absolute metres are the wrong unit here and it is an easy trap: raising
    // the step-length gain from 0.45 to 0.57 moved these errors from
    // 25.1/22.3/26.9 to 31.8/28.3/34.0, which reads like a regression and is
    // not one. The path grew in the same proportion, so the accuracy per metre
    // walked never changed.
    //
    // MEASURED 2026-08-02, `dart run tools/calibrate.dart` over this same log,
    // which sweeps the gain end to end. Error as a fraction of path length:
    //
    //     gain  0.30   0.45   0.55   0.65
    //     err%  2.67   2.62   2.66   2.61
    //
    // It is flat, and it is flat for a structural reason: scaling the whole
    // trajectory scales its closure error by exactly the same factor. So a
    // closed loop carries NO information about step length, and no amount of
    // tuning against this recording can settle the gain — only a walk over an
    // independently measured distance can. Treat the 0.57 in StepLengthConfig
    // as provisional accordingly.
    //
    // A ceiling in metres would have to be renegotiated every time the scale
    // factor moved, and would silently reward under-reporting distance.
    for (final e in errors) {
      expect(e / path, lessThan(0.035),
          reason: 'marks at $formatted over ${path.toStringAsFixed(0)} m walked '
              '= ${(errors.last / path * 100).toStringAsFixed(1)}% of distance');
    }

    // The finding that decides whether the product is viable: error tracks
    // distance walked, not elapsed time. If this ever starts climbing across the
    // three marks, drift has become unbounded and the whole rendezvous-reset
    // premise needs revisiting.
    expect(errors.last, lessThan(errors.first * 1.5),
        reason: 'error must not compound across 6, 11 and 16 minutes: $formatted');
  });

  test('the magnetometer is refused outright, and the magnet is named as why', () {
    // Not a pass — a documented failure, now with its cause attributed.
    //
    // A smartwatch on the hand holding the phone put a 613 uT offset on the body
    // z axis: fourteen times Earth's field, constant to +-3 uT across the whole
    // recording because hand and wrist held a fixed geometry. The platform's
    // hard-iron estimator learned it and subtracted it, and what remains is the
    // difference of two much larger numbers — plausible in magnitude, and
    // pointing nowhere in particular.
    //
    // Three states are easy to confuse here, so all three are written down:
    //   - old 48 uT northern-European centre: every sample failed on magnitude
    //   - 45 uT centre, no magnet stage:      roughly 7% passed, feeding a
    //                                         wrong north (closed-loop 33.7 m)
    //   - with the deviceMagnet stage:        all 23737 refused before either
    //                                         magnitude or dip is consulted
    //
    // Asserted as exactly zero rather than "under 15%". A ceiling passes whether
    // the magnet stage is working or deleted, and deleting it puts that 7% of
    // wrong-north samples straight back with no test turning red.
    final rate = engine.snapshot().stats.magAcceptRate;
    expect(rate, isNotNull);
    expect(rate, 0.0,
        reason: 'a magnet rides with the phone for this entire recording, so '
            'nothing it says may be believed — check the deviceMagnet stage');
    expect(engine.pdr.lastMagGate, MagGateResult.deviceMagnet,
        reason: 'the refusal must be attributed to the magnet; falling through '
            'to badMagnitude or badInclination instead would mean the field '
            'constants have moved and are now doing the rejecting');
  });

  test('closed-loop error cannot tell right north from wrong north', () {
    // Worth stating as a test because it is a trap in every number above.
    //
    // Re-centring the gate on the *contaminated* 34.7 uT actually improves
    // closed-loop error, 33.7 m to 28.4 m, because any stable magnetic reference
    // bounds gyro drift whether or not it points at true north. A loop that
    // starts and ends in the same place closes just as well when the whole map
    // is rotated.
    //
    // Those two figures were measured before the deviceMagnet stage existed and
    // are kept as the record of that experiment; they are not today's numbers.
    // The gate is now fully closed, so the current baseline is 34.0 m.
    //
    // So this recording can never justify a magnetic constant, and no amount of
    // it passing should be read as the compass working. Only a stationary
    // reading against a known local field can do that.
    final s = engine.snapshot();
    expect(s.headingConfident, isFalse,
        reason: 'heading must not claim confidence on a field this corrupted');
  });

  test('the estimate ends in a plausible state', () {
    final s = engine.snapshot();
    expect(s.motionState, isNot(MotionState.unknown));
    expect(s.selfPositionSigma, greaterThan(0));
    expect(s.selfPositionSigma.isFinite, isTrue);
  });
}
