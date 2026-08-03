// Replays a recorded session through the estimation engine.
//
// This is the inner loop of the whole project. Tuning dead reckoning against a
// phone means a build, a deploy, a walk and a guess; tuning it against a recorded
// log means a few hundred milliseconds and an exact number.
//
//   dart run tools/replay.dart logs/session.olog
//   dart run tools/replay.dart logs/session.olog --csv build/trace.csv
//   dart run tools/replay.dart --synthetic --drift 2.0 --csv build/trace.csv
//
// Then plot with:  python tools/analyze.py build/trace.csv
//
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;

import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/engine_state.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/types.dart';

Future<int> main(List<String> args) async {
  if (args.contains('-h') || args.contains('--help')) {
    _usage();
    return 0;
  }

  final csvPath = _optionValue(args, '--csv');
  final sampleEvery = int.tryParse(_optionValue(args, '--every') ?? '') ?? 10;
  final useSynthetic = args.contains('--synthetic');

  ParsedLog log;
  SyntheticResult? synthetic;

  if (useSynthetic) {
    final drift = double.tryParse(_optionValue(args, '--drift') ?? '') ?? 0.0;
    final seed = int.tryParse(_optionValue(args, '--seed') ?? '') ?? 42;
    stderr.writeln('Generating synthetic closed loop '
        '(drift ${drift.toStringAsFixed(2)} rad/min, seed $seed)...');
    synthetic = SyntheticWalk.generate(
      SyntheticConfig.closedLoop(
        seed: seed,
        headingDriftRadPerMin: drift,
        gpsInterval:
            args.contains('--gps') ? const Duration(seconds: 1) : Duration.zero,
      ),
    );
    log = LogPlayer.parse(synthetic.lines);
  } else {
    final path = args.where((a) => !a.startsWith('--')).firstOrNull;
    if (path == null) {
      stderr.writeln('error: no log file given\n');
      _usage();
      return 2;
    }
    log = await readLogFile(path);
  }

  // `--no-carry` replays with the carry-angle correction withheld, which is how
  // a log is scored against the behaviour that shipped before 2026-08-03.
  // Note what this can and cannot show: closure is invariant under a bodily
  // rotation, so a closed-loop log will *not* reveal the correction working —
  // only that it has not broken anything. Bearing needs an open path.
  final engine = Engine(
    selfCapabilities: log.header.capabilities,
    config: args.contains('--no-carry')
        ? const EngineConfig(
            pdr: PdrConfig(misalignment: MisalignmentConfig(enabled: false)))
        : const EngineConfig(),
  );
  final result = LogPlayer.replayAnnotated(engine, log, sampleEvery: sampleEvery);
  final snapshots = result.snapshots;
  final finalState = engine.snapshot();

  _printSummary(log, finalState, result, synthetic);

  if (csvPath != null) {
    await _writeCsv(csvPath, snapshots);
    print('\nWrote ${snapshots.length} rows to $csvPath');
    print('Plot with: python tools/analyze.py $csvPath');
  }

  return 0;
}

void _printSummary(
  ParsedLog log,
  EngineState state,
  ReplayResult result,
  SyntheticResult? synthetic,
) {
  final span = log.span;
  print('');
  print('=== Log ===');
  print('  label       ${log.header.label}');
  print('  device      ${log.header.device}');
  print('  caps        ${log.header.capabilities}');
  print('  duration    ${_fmtDuration(span)}');
  print('  events      ${log.events.length}');
  print('  annotations ${log.annotations.length}');
  if (log.errors.isNotEmpty) {
    print('  parse errors ${log.errors.length}  (first: ${log.errors.first.$2})');
  }

  final s = state.stats;
  print('');
  print('=== Sensors ===');
  print('  imu         ${s.imuSamples}${_rate(s.imuSamples, span)}');
  print('  attitude    ${s.attitudeSamples}${_rate(s.attitudeSamples, span)}');
  print('  mag         ${s.magSamples}${_rate(s.magSamples, span)}');
  print('  baro        ${s.baroSamples}${_rate(s.baroSamples, span)}');
  print('  gps         ${s.gpsSamples}${_gpsNote(state)}');
  print('  peer        ${s.peerPackets}');
  print('  uwb         ${s.uwbFixes}');

  final acceptRate = s.magAcceptRate;
  if (acceptRate != null) {
    // A low rate is the expected reading in a magnetically hostile venue, not a
    // fault. It is the single best proxy for how much the heading estimate has
    // to lean on rendezvous resets instead of an absolute reference.
    print('  mag gate    ${(acceptRate * 100).toStringAsFixed(1)}% accepted '
        '(${s.magSamplesAccepted}/${s.magSamples})');
  }
  // A recording with a hole in it is missing that stretch of walking, and every
  // number below is computed as though it were not. Worth saying out loud
  // because the only other symptom is a slightly low average rate.
  if (s.largestImuGap > 500000) {
    print('  ! longest imu gap ${(s.largestImuGap / kMicrosPerSecond).toStringAsFixed(1)} s '
        '— the sensors stopped delivering for that stretch, so any distance '
        'or drift below excludes it');
  }
  if (s.outOfOrderEvents > 0) {
    print('  ! ${s.outOfOrderEvents} out-of-order events — check that the native '
        'adapter uses the hardware sensor clock, not arrival time');
  }

  print('');
  print('=== Final state ===');
  print('  tier        ${state.tier.name}');
  print('  steps       ${state.stepCount} detected, '
      '${state.displacingSteps} carried travel');
  if (state.stepCount > 0) {
    final suppressed = state.stepCount - state.displacingSteps;
    final pct = 100 * suppressed / state.stepCount;
    // Footfalls that covered no ground. In a real venue this is mostly dancing,
    // and it is the single biggest thing standing between a step counter and a
    // usable position estimate.
    print('  suppressed  $suppressed (${pct.toStringAsFixed(0)}%)');
  }
  print('  motion      ${state.motionState.name}');
  print('  self pos    ${state.selfPosition} '
      '(sigma ${state.selfPositionSigma.toStringAsFixed(1)} m)');
  print('  heading     ${(state.selfHeading * 180 / math.pi).toStringAsFixed(0)}deg '
      '${state.headingConfident ? "" : "(low confidence)"}');
  final carry = state.misalignmentOffset;
  if (carry == null) {
    print('  carry       not determined');
  } else {
    print('  carry       ${(carry * 180 / math.pi).toStringAsFixed(1)}deg off travel '
        '(r=${state.misalignmentConfidence.toStringAsFixed(2)}, '
        '${state.misalignmentActive ? "STEERING" : "observing only"})');
  }
  if (state.carryChanges > 0) {
    print('  carry moved ${state.carryChanges}x during the session');
  }
  _printRelative(state);
  _printGroundTruth(log, state, result, synthetic);
  _printGpsTruth(state);
}

/// The relative estimate, and — more usefully — why it is as good or bad as it
/// is.
///
/// The distance alone says almost nothing without the two numbers underneath
/// it. A tight sigma with a wide frame offset is an estimate that knows how far
/// away the peer is and not which way, which reads as confident on screen and is
/// not; and everything degrades from the last rendezvous rather than from the
/// start of the log, so time since one is the axis the error actually grows on.
void _printRelative(EngineState state) {
  if (state.stats.peerPackets == 0) return;

  print('');
  print('=== Relative estimate ===');
  final rel = state.relativePosition;
  if (rel == null) {
    // Not the same as "the peer is at the origin", which is what reporting the
    // filter's mean here would say.
    print('  peer        never anchored — no rendezvous in this log');
  } else {
    print('  peer        ${rel.norm.toStringAsFixed(1)} m at '
        '${(rel.bearing * 180 / math.pi).toStringAsFixed(0)}deg '
        '(sigma ${state.relativeSigmaM.toStringAsFixed(1)} m, '
        'cone ${(state.uncertaintyConeRad * 180 / math.pi).toStringAsFixed(0)}deg)');
  }
  print('  frame offset ${(state.frameOffsetRad * 180 / math.pi).toStringAsFixed(1)}deg '
      '+-${(state.frameOffsetSigmaRad * 180 / math.pi).toStringAsFixed(1)}'
      '${state.frameOffsetSigmaRad < 0.6 ? "" : "  (too wide to point with)"}');
  print('  corrections ${state.stats.rendezvousResets} rendezvous, '
      '${state.stats.walkTogetherFixes} walk-together');
  final since = state.timeSinceRendezvous;
  print('  last reset  ${since == null ? "never" : _fmtDuration(since)} ago');
  if (state.stats.peerDiscontinuities > 0) {
    // Each one is a stretch of the peer's walking the filter never saw, so the
    // estimate is worse than the sigma above believes.
    print('  ! ${state.stats.peerDiscontinuities} of ${state.stats.peerPackets} '
        'peer packets could not be turned into a hop');
  }
}

/// One line next to the fix count, so a log with a truth track in it says so
/// rather than looking like any other log with a number beside "gps".
String _gpsNote(EngineState state) {
  final c = state.gpsComparison;
  if (c == null) return state.stats.gpsSamples == 0 ? '' : '  (no usable fit)';
  return '  (${c.used} usable)';
}

/// The short version of `tools/gpscheck.dart`.
///
/// Kept deliberately brief here. GPS answers a different question from the rest
/// of this summary — not "how far off at the end" but "how wrong, where, and
/// which of the two ways" — and unpacking that properly needs its own tool.
void _printGpsTruth(EngineState state) {
  final c = state.gpsComparison;
  if (c == null) return;

  print('');
  print('=== GPS truth ===');
  print('  error       ${c.rigidFit.rmsM.toStringAsFixed(2)} m rms, '
      '${c.p95ErrorM.toStringAsFixed(2)} m p95  (${c.used} fixes)');
  print('  heading vs distance  '
      '${c.crossTrackRmsM.toStringAsFixed(2)} m across track, '
      '${c.alongTrackRmsM.toStringAsFixed(2)} m along');
  print('  step length ${c.stepLengthFactor.toStringAsFixed(3)}x '
      '(${c.truthDistanceM.toStringAsFixed(0)} m really walked)');
  final drift = c.headingDriftRadPerMin;
  if (drift != null) {
    print('  heading drift ${(drift * 180 / math.pi).toStringAsFixed(2)} deg/min');
  }
  print('  full breakdown: dart run tools/gpscheck.dart <log>');
}

/// Scores the run against ground truth, where the log carries any.
///
/// The closed-loop case is the important one: start and end are the same real
/// spot, so whatever displacement the estimator reports at the end *is* the
/// accumulated error. This is the Phase 1 go/no-go number.
void _printGroundTruth(
  ParsedLog log,
  EngineState state,
  ReplayResult result,
  SyntheticResult? synthetic,
) {
  final marks = result.labelled('ground_truth');
  if (marks.length < 2 && synthetic == null) return;

  print('');
  print('=== Ground truth ===');

  if (synthetic != null) {
    print('  true end    ${synthetic.trueEndPosition}');
    print('  true travelling steps  ${synthetic.trueWalkingSteps}');
    if (state.stepCount > 0) {
      // Compared against steps that carried travel, not total detected. Total
      // detected is *expected* to be far higher, because the dance segment
      // produces real footfalls that cover no ground.
      final err = state.displacingSteps - synthetic.trueWalkingSteps;
      print('  detected travelling    ${state.displacingSteps} '
          '(${err >= 0 ? "+" : ""}$err)');
    }
  }

  if (marks.length >= 2) {
    final first = marks.first;
    final last = marks.last;

    print('');
    for (final mark in marks) {
      final at = Duration(microseconds: mark.annotation.t - log.events.first.t);
      print('  mark @${_fmtDuration(at).padLeft(7)}  '
          'estimate ${mark.state.selfPosition}  '
          'steps ${mark.state.stepCount}');
    }

    final start = first.annotation.knownPosition;
    final end = last.annotation.knownPosition;
    if (start != null && end != null) {
      // Read between the two marks rather than off the end of the log: the walk
      // back to the coat check after the closing mark is not drift.
      final trueDisplacement = (end - start).norm;
      final estimated =
          (last.state.selfPosition - first.state.selfPosition).norm;
      final over = Duration(microseconds: last.annotation.t - first.annotation.t);

      print('');
      print('  true disp   ${trueDisplacement.toStringAsFixed(2)} m');
      print('  est disp    ${estimated.toStringAsFixed(2)} m');
      if (trueDisplacement < 1.0) {
        // Closed loop: same real spot at both ends, so the reported
        // displacement is the accumulated error outright. This is the number the
        // whole phase turns on — under ~10 m at 10 minutes and the product works.
        final error = (estimated - trueDisplacement).abs();
        print('  DRIFT       ${error.toStringAsFixed(2)} m '
            'over ${_fmtDuration(over)}');
        print('  (closed loop: BEARING cannot be read from it — see below)');
      } else {
        // Rotation, which DRIFT structurally cannot see.
        //
        // A trajectory rotated bodily — by a phone carried at an angle to the
        // direction of travel — closes a loop exactly as well as a correct one,
        // and a 180-degree reversal closes perfectly. So a closed-loop
        // recording, which is every recording taken so far, scores a carry-angle
        // error of ninety degrees as flawless. Only two marks genuinely far
        // apart can measure it, which is why the marks want to be at opposite
        // ends of the venue and not both at the door.
        final trueBearing = (end - start).bearing;
        final estBearing =
            (last.state.selfPosition - first.state.selfPosition).bearing;
        final err = angleDiff(estBearing, trueBearing) * 180 / math.pi;
        print('  true bearing ${(trueBearing * 180 / math.pi).toStringAsFixed(1)} deg');
        print('  est bearing  ${(estBearing * 180 / math.pi).toStringAsFixed(1)} deg');
        print('  BEARING ERR ${err.toStringAsFixed(1)} deg '
            'over ${_fmtDuration(over)}');
        print('  scale       ${(estimated / trueDisplacement).toStringAsFixed(3)}x');
      }
    }
  }

  if (state.stepCount == 0) {
    print('');
    print('  (Step detection lands in Phase 1 — these read zero until then.)');
  }
}

Future<void> _writeCsv(String path, List<EngineSnapshot> snapshots) async {
  final file = File(path);
  await file.parent.create(recursive: true);
  final buf = StringBuffer()
    ..writeln('t_s,self_x,self_y,self_heading_deg,heading_sigma_deg,steps,motion,'
        'travel_coherence,carry_offset_deg,carry_r,carry_active,carry_changes,'
        'rel_x,rel_y,rel_sigma_m,rel_alt_m,tier,rssi,'
        'frame_offset_deg,frame_sigma_deg,rendezvous_resets,walk_together_fixes,'
        'mag_accept_rate,gps_err_m,gps_scale,gps_drift_deg_min');

  for (final snap in snapshots) {
    final st = snap.state;
    final rel = st.relativePosition;
    buf.writeln([
      (st.now / kMicrosPerSecond).toStringAsFixed(3),
      st.selfPosition.x.toStringAsFixed(3),
      st.selfPosition.y.toStringAsFixed(3),
      (st.selfHeading * 180 / math.pi).toStringAsFixed(2),
      _finite(st.selfHeadingSigma * 180 / math.pi),
      st.stepCount,
      st.motionState.name,
      st.travelCoherence?.toStringAsFixed(3) ?? '',
      st.misalignmentOffset == null
          ? ''
          : (st.misalignmentOffset! * 180 / math.pi).toStringAsFixed(2),
      st.misalignmentConfidence.toStringAsFixed(3),
      st.misalignmentActive ? 1 : 0,
      st.carryChanges,
      rel == null ? '' : rel.x.toStringAsFixed(3),
      rel == null ? '' : rel.y.toStringAsFixed(3),
      _finite(st.relativeSigmaM),
      st.relativeAltitudeM?.toStringAsFixed(2) ?? '',
      st.tier.name,
      st.rssi ?? '',
      // The frame offset is worth plotting against time on its own: a constant
      // one is harmless, since neither phone's yaw origin meant anything to
      // begin with, but a *sloping* one is the two gyros walking apart, and
      // that is unbounded error. Its sigma alongside shows the sawtooth the
      // corrections cut into it.
      (st.frameOffsetRad * 180 / math.pi).toStringAsFixed(2),
      _finite(st.frameOffsetSigmaRad * 180 / math.pi),
      st.stats.rendezvousResets,
      st.stats.walkTogetherFixes,
      st.stats.magAcceptRate?.toStringAsFixed(4) ?? '',
      // The fit as it stood at this point in the walk, so the error curve can be
      // read against everything else in the row. It is re-solved from scratch as
      // fixes arrive, so early rows carry a fit made from very little.
      st.gpsComparison?.rigidFit.rmsM.toStringAsFixed(3) ?? '',
      st.gpsComparison?.similarityFit.scale.toStringAsFixed(4) ?? '',
      st.gpsComparison?.headingDriftRadPerMin == null
          ? ''
          : (st.gpsComparison!.headingDriftRadPerMin! * 180 / math.pi)
              .toStringAsFixed(3),
    ].join(','));
  }
  await file.writeAsString(buf.toString());
}

String _finite(double v) => v.isFinite ? v.toStringAsFixed(3) : '';

String _rate(int count, Duration span) {
  if (count == 0 || span.inMicroseconds == 0) return '';
  final hz = count / (span.inMicroseconds / kMicrosPerSecond);
  return '  (${hz.toStringAsFixed(1)} Hz)';
}

String _fmtDuration(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return m > 0 ? '${m}m ${s}s' : '${s}s';
}

String? _optionValue(List<String> args, String name) {
  final i = args.indexOf(name);
  if (i == -1 || i + 1 >= args.length) return null;
  return args[i + 1];
}

void _usage() {
  print('''
Replay a recorded session through the estimation engine.

Usage:
  dart run tools/replay.dart <log.olog> [options]
  dart run tools/replay.dart --synthetic [options]

Options:
  --synthetic       Generate a closed-loop walk instead of reading a file
  --gps             Add a 1 Hz truth track to the synthetic walk
  --drift <rad/min> Heading drift to inject into synthetic attitude (default 0)
  --seed <int>      Synthetic RNG seed (default 42)
  --csv <path>      Write a per-snapshot trace for tools/analyze.py
  --every <n>       Snapshot every n events (default 10)
  -h, --help        This message
''');
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
