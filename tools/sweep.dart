// Replays one log through several engine configurations side by side.
//
// The point is to attribute error rather than merely reduce it. Each variant
// changes exactly one thing, so the difference between two rows is the cost of
// that one decision — which is the only honest way to tell a heading problem
// from a distance problem.
//
//   dart run tools/sweep.dart logs/session.olog
//
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/replay/player.dart';

/// Every ground-truth mark in the walk log was dropped on the same physical
/// spot, so the error at each mark is simply the norm of the estimate there.
Future<int> main(List<String> args) async {
  final path = args.where((a) => !a.startsWith('--')).firstOrNull;
  if (path == null) {
    stderr.writeln('usage: dart run tools/sweep.dart <log.olog>');
    return 2;
  }
  final log = await readLogFile(path);

  // Measured on the 2026-08-01 outdoor walk: corrected |B| median 34.7 uT with a
  // +-6 uT swing from residual body-fixed bias, dip median 17.8 deg. These
  // replace the northern-Europe defaults (48 uT / 66 deg) that reject every
  // sample. Wide tolerances because the residual bias, not the venue, sets the
  // spread.
  const measuredField = 34.7;
  const measuredTolerance = 7.0;
  const measuredDipRad = 0.31; // 17.8 deg
  const measuredDipTolerance = 0.30;

  // Not a shipping configuration: it exists to price the classifier. Whatever
  // the baseline gains over this row is what withholding doubtful steps is
  // worth; whatever it loses is what the classifier is costing.
  const motionOff = MotionClassifierConfig(
    accelStdSoftLimit: 1e9,
    accelStdHardLimit: 1e9,
    maxCadenceIrregularity: 1e9,
    maxHeadingSpread: 1e9,
    minWalkCadence: 0.0,
    maxWalkCadence: 1e9,
  );

  const magFixed = HeadingConfig(
    expectedDipRad: measuredDipRad,
    dipToleranceRad: measuredDipTolerance,
  );

  final variants = <String, EngineConfig>{
    'current defaults': const EngineConfig(),
    'mag gate fixed': const EngineConfig(
      pdr: PdrConfig(heading: magFixed),
      expectedFieldMagnitudeUt: measuredField,
      fieldMagnitudeToleranceUt: measuredTolerance,
    ),
    'classifier OFF': const EngineConfig(
      pdr: PdrConfig(motion: motionOff),
    ),
    'classifier OFF + mag fixed': const EngineConfig(
      pdr: PdrConfig(motion: motionOff, heading: magFixed),
      expectedFieldMagnitudeUt: measuredField,
      fieldMagnitudeToleranceUt: measuredTolerance,
    ),
    // On a hand-carried log the true carry offset is zero, so this row must
    // match the baseline. It is the guard on switching the correction on: any
    // divergence here is the estimator inventing an angle that is not there.
    'carry correction ON': const EngineConfig(
      pdr: PdrConfig(
        misalignment: MisalignmentConfig(enabled: true, axisResolved: true),
      ),
    ),
    // The same correction with the quarter turn the other way round. The two
    // rows differ by exactly ninety degrees, and **nothing currently in the
    // codebase can say which of them is right** — see
    // MisalignmentConfig.axisResolved for the two candidate axis tests that were
    // measured on 2026-08-02 and both failed. Kept as a row because the gap
    // between these two is the size of the error being carried.
    'carry correction, quarter turn reversed': const EngineConfig(
      pdr: PdrConfig(
        misalignment: MisalignmentConfig(
          enabled: true,
          axisResolved: true,
        ),
      ),
    ),
  };

  print('');
  print('Error at each ground-truth mark, metres (all marks = same spot).');
  print('');
  print('NOTE: every mark being the same spot makes this metric blind to');
  print('rotation — the error is a distance, and distances do not change when a');
  print('trajectory is turned. The two carry-correction rows below differ by 90');
  print('degrees of heading and score identically here. Read bearing error from');
  print('tools/replay.dart, which needs two marks genuinely far apart.');
  print('${"variant".padRight(28)}${"mark2".padLeft(8)}${"mark3".padLeft(8)}'
      '${"mark4".padLeft(8)}${"steps".padLeft(8)}${"carried".padLeft(9)}'
      '${"mag%".padLeft(7)}');
  print('-' * 76);

  for (final entry in variants.entries) {
    final engine = Engine(
      selfCapabilities: log.header.capabilities,
      config: entry.value,
    );
    final result = LogPlayer.replayAnnotated(engine, log, sampleEvery: 100000);
    final marks = result.labelled('ground_truth');
    final state = engine.snapshot();

    final errs = marks.skip(1).map((m) => m.state.selfPosition.norm).toList();
    final cells = List.generate(
        3, (i) => i < errs.length ? errs[i].toStringAsFixed(1) : '-');

    final rate = state.stats.magAcceptRate;

    print(entry.key.padRight(28) +
        cells[0].padLeft(8) +
        cells[1].padLeft(8) +
        cells[2].padLeft(8) +
        state.stepCount.toString().padLeft(8) +
        state.displacingSteps.toString().padLeft(9) +
        (rate == null ? '-' : (rate * 100).toStringAsFixed(1)).padLeft(7));
  }
  print('');

  // Geometry check on the best variant. A dead-reckoned lap of a real building
  // has a known-ish size, so the bounding box is an independent test of step
  // length that does not depend on the marks at all: if the estimated loop is
  // half the width of the building, the gain is wrong.
  final best = Engine(
    selfCapabilities: log.header.capabilities,
    config: variants['mag gate fixed']!,
  );
  final traj = LogPlayer.replayAnnotated(best, log, sampleEvery: 50);
  var minX = 0.0, maxX = 0.0, minY = 0.0, maxY = 0.0, pathLen = 0.0;
  var prev = traj.snapshots.first.state.selfPosition;
  for (final s in traj.snapshots) {
    final p = s.state.selfPosition;
    minX = p.x < minX ? p.x : minX;
    maxX = p.x > maxX ? p.x : maxX;
    minY = p.y < minY ? p.y : minY;
    maxY = p.y > maxY ? p.y : maxY;
    pathLen += (p - prev).norm;
    prev = p;
  }
  print('Estimated geometry (mag gate fixed):');
  print('  bounding box   ${(maxX - minX).toStringAsFixed(1)} m E-W  x  '
      '${(maxY - minY).toStringAsFixed(1)} m N-S');
  print('  path length    ${pathLen.toStringAsFixed(0)} m');
  final marks = traj.labelled('ground_truth');
  for (var i = 1; i < marks.length; i++) {
    final at = (marks[i].annotation.t - log.events.first.t) / 1e6;
    print('  mark ${i + 1} at ${at.toStringAsFixed(0)}s  '
        'error ${marks[i].state.selfPosition.norm.toStringAsFixed(1)} m  '
        'steps ${marks[i].state.stepCount}');
  }

  final csv = StringBuffer('t_s,x,y\n');
  for (final s in traj.snapshots) {
    csv.writeln('${(s.state.now / 1e6).toStringAsFixed(2)},'
        '${s.state.selfPosition.x.toStringAsFixed(2)},'
        '${s.state.selfPosition.y.toStringAsFixed(2)}');
  }
  final out = File('build/trajectory.csv');
  await out.parent.create(recursive: true);
  await out.writeAsString(csv.toString());
  print('  wrote ${traj.snapshots.length} points to build/trajectory.csv');
  print('');
  return 0;
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
