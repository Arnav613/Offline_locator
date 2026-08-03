// Calibrates step detection and step length against a walk with known geometry.
//
// The 2026-08-01 walk supplies three independent ground truths: the building's
// perimeter (85 x 50 m, so 270 m a lap), the walker's own step count from a
// wrist tracker (~2000), and four marks dropped on the same physical spot.
// Together they pin down step length without needing GPS.
//
//   dart run tools/calibrate.dart logs/session.olog
//
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;

import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/pdr/step_detector.dart';
import 'package:offline_location/core/pdr/step_length.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/replay/player.dart';

/// Reported by the walker: perimeter of the building and their wrist tracker's
/// step count for the session.
const kPerimeterM = 270.0;
const kReportedSteps = 2000;

Future<int> main(List<String> args) async {
  final path = args.where((a) => !a.startsWith('--')).firstOrNull;
  if (path == null) {
    stderr.writeln('usage: dart run tools/calibrate.dart <log.olog>');
    return 2;
  }
  final log = await readLogFile(path);
  final imu = log.events.whereType<ImuEvent>().toList();

  _consistency();
  _detectorSensitivity(imu);
  _intervals(imu);
  _stepLengthSpread(imu);
  _stepLength(log);
  _stepLengthFromGps(log);
  return 0;
}

/// Solves the gain against GPS, which is the only reference here that does not
/// depend on someone having counted or paced something.
///
/// The three truths at the top of this file all have a person in the loop — a
/// remembered building size, a wrist tracker, a spot recognised by eye — and
/// they disagree with each other by more than the quantity being solved for. A
/// GPS track does not know what it is being asked and cannot round its answer
/// toward the expected one.
///
/// Two figures, and the difference between them is the point:
///
///   * **from the fit** — `similarityFit.scale`, how much the whole trajectory
///     has to be stretched to land on the truth track. This is the one to act
///     on. It is solved simultaneously with the rotation, so a heading error
///     cannot leak into it.
///   * **from the odometers** — the ratio of the two path lengths. Cruder: it
///     cuts corners and it counts a walker who wandered back and forth as having
///     covered the ground twice. It is here as a sanity check, and the two
///     agreeing is what makes the first believable.
///
/// Prints, deliberately, rather than writing the gain anywhere. `GpsTruth` is a
/// sink — nothing it measures may reach the estimator behind the user's back, or
/// a session walked under a clear sky stops being comparable with one walked
/// indoors, and the reference would be scoring a run it had itself steered.
void _stepLengthFromGps(ParsedLog log) {
  final engine = Engine(selfCapabilities: log.header.capabilities);
  engine.handleAll(log.events);
  final c = engine.snapshot().gpsComparison;

  print('=== Step length from GPS ===');
  if (c == null) {
    print('  no usable truth track in this log — record one outdoors with GPS on');
    print('');
    return;
  }

  final current = const StepLengthConfig().weinbergK;
  final fromFit = current * c.stepLengthFactor;
  final odometerRatio =
      c.estimateDistanceM <= 0 ? null : c.truthDistanceM / c.estimateDistanceM;

  print('  fixes used  ${c.used} of ${c.fixes}'
      '  (median accuracy ${c.medianAccuracyM.toStringAsFixed(1)} m)');
  print('  fit scale   ${c.stepLengthFactor.toStringAsFixed(3)}x'
      '  ->  weinbergK ${fromFit.toStringAsFixed(3)}'
      '  (currently ${current.toStringAsFixed(3)})');
  if (odometerRatio != null) {
    print('  odometers   ${odometerRatio.toStringAsFixed(3)}x'
        '  (${c.truthDistanceM.toStringAsFixed(0)} m walked'
        ' vs ${c.estimateDistanceM.toStringAsFixed(0)} m estimated,'
        ' ${c.stepLengthStride.toStringAsFixed(0)} m stride)');
    final disagreement = (odometerRatio - c.stepLengthFactor).abs();
    if (disagreement > 0.1) {
      // Worth stopping on. The fit and the odometers measure the same thing two
      // different ways, and a gap this size means one of them is measuring
      // something else — usually a route that doubled back, which inflates the
      // odometer ratio without touching the fit.
      print('  ! the two disagree by ${(100 * disagreement).toStringAsFixed(0)}%'
          ' — trust the fit, and check whether the route doubled back');
    }
  }

  // Residual left after the gain is corrected. Whatever is here is not step
  // length and will not be fixed by changing it.
  print('  residual    ${c.similarityFit.rmsM.toStringAsFixed(2)} m rms after '
      'rescaling, against ${c.rigidFit.rmsM.toStringAsFixed(2)} m before');
  final drift = c.headingDriftRadPerMin;
  if (drift != null) {
    print('  heading     drifting ${(drift * 180 / math.pi).toStringAsFixed(2)}'
        ' deg/min — no gain fixes this');
  }
  print('');
}

/// How much the per-step length estimate actually varies within one walk.
///
/// Worth printing explicitly because the estimator is easy to mistake for a
/// constant: it is `k * amplitude^0.25`, so a harder footfall gives a longer
/// step. Only `k` is fixed. If this distribution turned out to be flat, the
/// amplitude term would be doing nothing and the criticism would be fair.
void _stepLengthSpread(List<ImuEvent> imu) {
  print('=== Per-step length, at the current uncalibrated gain ===');
  final detector = StepDetector();
  final estimator = StepLengthEstimator();
  final lengths = <double>[];
  var clampedLow = 0, clampedHigh = 0;

  const cfg = StepLengthConfig();
  for (final e in imu) {
    final step = detector.update(e);
    if (step == null) continue;
    final len = estimator.estimate(step);
    lengths.add(len);
    if (len <= cfg.minStepM + 1e-9) clampedLow++;
    if (len >= cfg.maxStepM - 1e-9) clampedHigh++;
  }
  if (lengths.isEmpty) {
    print('  no steps');
    return;
  }
  final sorted = List.of(lengths)..sort();
  double p(double q) => sorted[(q * (sorted.length - 1)).round()];
  print('  n=${lengths.length}  min=${sorted.first.toStringAsFixed(3)} '
      'p05=${p(0.05).toStringAsFixed(3)} p25=${p(0.25).toStringAsFixed(3)} '
      'p50=${p(0.50).toStringAsFixed(3)} p75=${p(0.75).toStringAsFixed(3)} '
      'p95=${p(0.95).toStringAsFixed(3)} max=${sorted.last.toStringAsFixed(3)} m');
  print('  longest step is ${(sorted.last / sorted.first).toStringAsFixed(1)}x '
      'the shortest');
  // Clamping is the failure mode that would turn this back into a constant.
  print('  hit the ${cfg.minStepM} m floor: $clampedLow    '
      'hit the ${cfg.maxStepM} m ceiling: $clampedHigh');
  print('');
}

/// Distribution of detected step intervals.
///
/// Relaxing the threshold barely changed the step count, which rules out
/// sensitivity as the cause of the shortfall. The remaining explanation is
/// merging: if two footfalls are being reported as one, the interval histogram
/// shows a second cluster at roughly twice the fundamental.
void _intervals(List<ImuEvent> imu) {
  print('=== Detected step intervals ===');
  final detector = StepDetector();
  final intervals = <double>[];
  for (final e in imu) {
    final step = detector.update(e);
    final iv = step?.interval;
    if (iv != null) intervals.add(iv.inMicroseconds / 1e6);
  }
  if (intervals.isEmpty) {
    print('  none');
    return;
  }
  final sorted = List.of(intervals)..sort();
  final median = sorted[sorted.length ~/ 2];
  print('  n=${intervals.length}  median=${median.toStringAsFixed(3)}s  '
      '=> ${(1 / median).toStringAsFixed(2)} steps/s');
  print('  histogram, 100 ms bins:');
  final bins = <int, int>{};
  for (final iv in intervals) {
    bins[(iv * 10).floor()] = (bins[(iv * 10).floor()] ?? 0) + 1;
  }
  final keys = bins.keys.toList()..sort();
  for (final b in keys) {
    if (b > 15) continue;
    final n = bins[b]!;
    final bar = '#' * (60 * n ~/ intervals.length).clamp(0, 60);
    print('    ${(b / 10).toStringAsFixed(1)}-${((b + 1) / 10).toStringAsFixed(1)}s '
        '${n.toString().padLeft(5)}  $bar');
  }
  // A refractory period longer than half the true stride merges footfalls.
  final underRefractory = intervals.where((i) => i < 0.30).length;
  print('  intervals under 300 ms: $underRefractory '
      '(refractory is currently 250 ms)');
  print('');
}

/// Cross-checks the three independent ground truths against each other before
/// any of them is used to tune. Two numbers that disagree mean one is wrong, and
/// tuning to the wrong one bakes in an error that no later measurement can see.
void _consistency() {
  print('=== Ground truth cross-check ===');
  print('  building        85 x 50 m  ->  ${kPerimeterM.toStringAsFixed(0)} m per lap');
  print('  reported steps  $kReportedSteps');
  print('');
  print('  laps   distance   implied step length');
  for (var laps = 3; laps <= 7; laps++) {
    final d = laps * kPerimeterM;
    final len = d / kReportedSteps;
    // A relaxed adult stride is 0.65-0.75 m. Outside that, the lap count is the
    // thing that is wrong, not the walker.
    final verdict = len >= 0.62 && len <= 0.78
        ? '  <-- plausible'
        : (len < 0.62 ? '  (too short for a walk)' : '  (too long for a walk)');
    print('  ${laps.toString().padLeft(4)}   ${d.toStringAsFixed(0).padLeft(7)} m'
        '   ${len.toStringAsFixed(3)} m$verdict');
  }
  print('');
}

/// How many steps the detector finds as its sensitivity is relaxed.
///
/// Detection happens before classification, so a step missed here can never be
/// recovered downstream — it is not suppressed distance, it is absent distance.
///
/// RESOLVED 2026-08-02, and recorded here because relaxing the thresholds is the
/// obvious first thing to try and it does not work. On the 2026-08-01 log the
/// detector finds 1565 steps against a reported 2000, a 22% shortfall — but the
/// full sweep below only moves it to 1652 at the most permissive setting
/// (thresholdK 0.25, minProminence 0.15). That is +5.5%, still -17% of target,
/// and the extra steps come with more sub-refractory intervals. The peaks the
/// detector is missing are not there to be found at any threshold.
///
/// So the 22% is not under-detection, and raising the Weinberg gain to absorb it
/// would be compensating for the wrong thing. The remaining candidates are that
/// the wrist tracker over-counted (they routinely do), or that the walk was not
/// six full perimeter laps — note the cross-check above rates five laps as the
/// only lap count implying an anatomically plausible stride. Settle it with a
/// measured distance, not with a threshold.
void _detectorSensitivity(List<ImuEvent> imu) {
  print('=== Step detector sensitivity ===');
  print('  target ~$kReportedSteps steps');
  print('');
  print('  ${"thresholdK".padLeft(11)}${"minProm".padLeft(9)}${"steps".padLeft(8)}'
      '${"vs target".padLeft(11)}');

  for (final k in [0.55, 0.45, 0.35, 0.30, 0.25]) {
    for (final prom in [0.35, 0.25, 0.15]) {
      final detector = StepDetector(
        config: StepDetectorConfig(thresholdK: k, minProminence: prom),
      );
      var steps = 0;
      for (final e in imu) {
        if (detector.update(e) != null) steps++;
      }
      final delta = 100 * (steps - kReportedSteps) / kReportedSteps;
      print('  ${k.toStringAsFixed(2).padLeft(11)}'
          '${prom.toStringAsFixed(2).padLeft(9)}'
          '${steps.toString().padLeft(8)}'
          '${"${delta >= 0 ? "+" : ""}${delta.toStringAsFixed(0)}%".padLeft(11)}');
    }
  }
  print('');
}

/// Solves the Weinberg gain so that the estimated distance matches the walk.
///
/// Reads only steps the classifier accepted as travel, because those are the
/// ones whose lengths are summed into position.
void _stepLength(ParsedLog log) {
  print('=== Step length ===');

  for (final k in [0.30, 0.45, 0.55, 0.60, 0.65, 0.70]) {
    for (final detectorK in [0.55]) {
      final engine = Engine(
        selfCapabilities: log.header.capabilities,
        config: EngineConfig(
          pdr: PdrConfig(
            stepDetector: StepDetectorConfig(thresholdK: detectorK),
            stepLength: StepLengthConfig(weinbergK: k),
          ),
        ),
      );
      final result = LogPlayer.replayAnnotated(engine, log, sampleEvery: 50);
      final state = engine.snapshot();
      var pathLen = 0.0;
      var prev = result.snapshots.first.state.selfPosition;
      for (final s in result.snapshots) {
        pathLen += (s.state.selfPosition - prev).norm;
        prev = s.state.selfPosition;
      }
      final marks = result.labelled('ground_truth');
      final errs = marks.skip(1).map((m) => m.state.selfPosition.norm).toList();
      final meanLen = state.displacingSteps == 0
          ? 0.0
          : pathLen / state.displacingSteps;
      print('  weinbergK=${k.toStringAsFixed(2)} detK=${detectorK.toStringAsFixed(2)}'
          '  steps=${state.stepCount.toString().padLeft(4)}'
          '  carried=${state.displacingSteps.toString().padLeft(4)}'
          '  meanStep=${meanLen.toStringAsFixed(3)}m'
          '  path=${pathLen.toStringAsFixed(0).padLeft(4)}m'
          '  laps=${(pathLen / kPerimeterM).toStringAsFixed(1)}'
          '  err=${errs.map((e) => e.toStringAsFixed(0)).join("/")}m');
    }
  }
  print('');
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
