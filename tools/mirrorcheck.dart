// Asks one question of a recorded walk: is the estimated track a *rotation* of
// the GPS truth, or a *reflection* of it?
//
// A rigid fit can absorb any rotation, so a correct estimator and one whose
// frame is mirrored east-for-west both close a loop, and both report a plausible
// frame offset. The two are told apart by fitting twice — once as recorded, once
// with the estimate's east axis negated — and seeing which residual is smaller.
//
//   dart run tools/mirrorcheck.dart logs/**/*.olog
//
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;

import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/truth/track_fit.dart';
import 'package:offline_location/core/types.dart';

Future<int> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('usage: dart run tools/mirrorcheck.dart <log.olog>...');
    return 2;
  }

  for (final path in args) {
    final log = await readLogFile(path);
    final engine = Engine(selfCapabilities: log.header.capabilities);
    LogPlayer.replayAnnotated(engine, log, sampleEvery: 1000000);

    final used =
        engine.gpsTruth.samples.where((s) => s.usable).toList(growable: false);
    print('');
    print('=== ${path.split(RegExp(r'[\\/]')).last}');
    if (used.length < 2) {
      print('  no usable GPS — nothing to fit');
      continue;
    }

    final truths = [for (final s in used) s.truth];
    final asIs = [for (final s in used) s.estimate];
    final mirrored = [for (final s in used) Vec2(-s.estimate.x, s.estimate.y)];

    final a = TrackFit.solve(asIs, truths, fitScale: false, minSpreadM: 2.0);
    final b = TrackFit.solve(mirrored, truths, fitScale: false, minSpreadM: 2.0);
    if (a == null || b == null) {
      print('  track too small to fit (${used.length} fixes)');
      continue;
    }

    print('  fixes        ${used.length}');
    print('  as recorded  rms ${a.rmsM.toStringAsFixed(2)} m   '
        'r ${a.coherence.toStringAsFixed(3)}   '
        'rot ${_deg(a.rotationRad)}');
    print('  mirrored     rms ${b.rmsM.toStringAsFixed(2)} m   '
        'r ${b.coherence.toStringAsFixed(3)}   '
        'rot ${_deg(b.rotationRad)}');

    // Coherence is the discriminator, not rms: rms also carries step-length
    // error, which is the same either way.
    final verdict = b.coherence > a.coherence + 0.05
        ? 'MIRRORED — the estimate is a reflection of the truth'
        : a.coherence > b.coherence + 0.05
            ? 'ok — the estimate is a rotation of the truth'
            : 'undecided — this track has too little shape to tell';
    print('  verdict      $verdict');

    // Same question asked of directions instead of positions. A reflection about
    // the north axis maps a bearing b to -b, so heading + course is constant
    // under a mirror where heading - course is constant without one.
    final rotational = CircularAccumulator();
    final reflective = CircularAccumulator();
    for (final s in used) {
      final c = s.courseRad;
      final v = s.speedMps;
      if (c == null || v == null || v < 0.7) continue;
      rotational.add(angleDiff(s.estimateHeading, c));
      reflective.add(wrapPi(s.estimateHeading + c));
    }
    if (rotational.count >= 5) {
      print('  heading-course  r ${rotational.concentration.toStringAsFixed(3)} '
          '(rotation)  vs  r ${reflective.concentration.toStringAsFixed(3)} '
          '(reflection)   over ${rotational.count} moving fixes');
    }
  }
  return 0;
}

String _deg(double rad) => '${(rad * 180 / math.pi).toStringAsFixed(1)} deg';
