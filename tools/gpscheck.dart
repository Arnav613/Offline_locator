// Scores a recorded session against the GPS track walked alongside it.
//
// replay.dart says how far the estimate drifted; diagnose.dart says which stage
// produced a bad number. This says *where along the walk* it went wrong, and
// which of the two possible things it was — because GPS gives a truth position
// once a second for the whole session rather than at the two moments somebody
// remembered to tap "mark".
//
//   dart run tools/gpscheck.dart logs/session.olog
//   dart run tools/gpscheck.dart logs/session.olog --csv build/gps.csv
//   python tools/analyze.py build/gps.csv
//
// Read the output top down. The headline error is what the estimator got wrong
// once the frame offset — which was never knowable and is not a fault — has been
// removed. The cross/along split says whether that was heading or step length.
// The window table says whether it was wrong all along or went wrong somewhere.
//
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;

import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/truth/gps_truth.dart';
import 'package:offline_location/core/types.dart';

Future<int> main(List<String> args) async {
  if (args.contains('-h') || args.contains('--help')) {
    _usage();
    return 0;
  }

  final ParsedLog log;
  if (args.contains('--synthetic')) {
    // A walk whose errors are known in advance, so the report can be checked
    // against an answer before it is trusted on a real recording. `--drift 0.035`
    // is 2 deg/min, and the heading-drift line below should read that back.
    final drift = double.tryParse(_optionValue(args, '--drift') ?? '') ?? 0.0;
    final seed = int.tryParse(_optionValue(args, '--seed') ?? '') ?? 42;
    stderr.writeln('Generating synthetic closed loop with a truth track '
        '(drift ${drift.toStringAsFixed(3)} rad/min = '
        '${(drift * 180 / math.pi).toStringAsFixed(2)} deg/min, seed $seed)...');
    // The default fixture is two minutes of dancing inside a three-minute walk,
    // which leaves too little motion for a drift slope. `--dance 0` gives a walk
    // -only loop, which is what to use when checking that the drift figure reads
    // back the rate stated above.
    final dance = int.tryParse(_optionValue(args, '--dance') ?? '') ?? 120;
    log = LogPlayer.parse(SyntheticWalk.generate(
      SyntheticConfig.closedLoop(
        seed: seed,
        headingDriftRadPerMin: drift,
        danceDuration: Duration(seconds: dance),
        gpsInterval: const Duration(seconds: 1),
      ),
    ).lines);
  } else {
    final path = args.where((a) => !a.startsWith('--')).firstOrNull;
    if (path == null) {
      stderr.writeln('error: no log file given\n');
      _usage();
      return 2;
    }
    log = await readLogFile(path);
  }
  final engine = Engine(selfCapabilities: log.header.capabilities);
  engine.handleAll(log.events);

  final truth = engine.gpsTruth;
  final comparison = truth.comparison;

  print('');
  print('=== Log ===');
  print('  label       ${log.header.label}');
  print('  device      ${log.header.device}');
  print('  duration    ${_fmtDuration(log.span)}');

  final fixes = log.events.whereType<GpsEvent>().length;
  if (fixes == 0) {
    print('');
    print('  No GPS events in this log.');
    print('');
    print('  Nothing to compare against. Either the walk predates the truth');
    print('  track, or the receiver never produced a fix — check that location');
    print('  permission was granted and that the GPS switch on the live screen');
    print('  was on.');
    return 1;
  }

  _clocks(log, engine);

  if (comparison == null) {
    print('');
    print('=== GPS truth ===');
    print('  $fixes fixes, but no comparison could be made.');
    print('  Needs at least two fixes inside the accuracy limit, and a walk with');
    print('  real extent — a stationary track admits every rotation equally, so');
    print('  no frame offset can be solved from it.');
    final usable = truth.usableCount;
    print('  usable fixes: $usable of $fixes');
    return 1;
  }

  final usable = truth.samples.where((s) => s.usable).toList();
  _summary(comparison, usable.last.t - usable.first.t);
  _windows(comparison);
  _worst(truth, comparison);

  final csvPath = _optionValue(args, '--csv');
  if (csvPath != null) {
    await _writeCsv(csvPath, truth, comparison, log.events.first.t);
    print('');
    print('Wrote ${comparison.fixes} rows to $csvPath');
    print('Plot with: python tools/analyze.py $csvPath');
  }

  return 0;
}

/// The check that has to pass before any number below means anything.
///
/// Both platforms hand out a wall-clock timestamp for a fix by default, and both
/// adapters convert it — but a conversion that silently regressed leaves fixes
/// stamped days from the walk, and every downstream number then compares the
/// estimate against a truth track it never overlapped. That failure is invisible
/// in the fit itself, which will happily report an enormous error, so it is
/// checked separately and first.
void _clocks(ParsedLog log, Engine engine) {
  final gps = log.events.whereType<GpsEvent>().toList();
  final imu = log.events.whereType<ImuEvent>().toList();
  if (gps.isEmpty || imu.isEmpty) return;

  final gpsFirst = gps.first.t / kMicrosPerSecond;
  final gpsLast = gps.last.t / kMicrosPerSecond;
  final imuFirst = imu.first.t / kMicrosPerSecond;
  final imuLast = imu.last.t / kMicrosPerSecond;

  // Fraction of the IMU's span the GPS track actually covers.
  final overlap = math.max(0.0, math.min(gpsLast, imuLast) - math.max(gpsFirst, imuFirst));
  final imuSpan = imuLast - imuFirst;

  print('');
  print('=== Clocks ===');
  print('  imu   ${imuFirst.toStringAsFixed(1)}s .. ${imuLast.toStringAsFixed(1)}s');
  print('  gps   ${gpsFirst.toStringAsFixed(1)}s .. ${gpsLast.toStringAsFixed(1)}s'
      '  (${gps.length} fixes, '
      '${(gps.length / math.max(1.0, gpsLast - gpsFirst)).toStringAsFixed(2)} Hz)');

  if (imuSpan <= 0) return;
  final pct = 100 * overlap / imuSpan;
  if (pct < 50) {
    print('  ! GPS covers only ${pct.toStringAsFixed(0)}% of the walk.');
    print('  ! If that is near zero, the fixes are not on the sensor clock and');
    print('  ! nothing below is meaningful — see SensorBatchKeys.gpsT.');
  } else {
    print('  overlap ${pct.toStringAsFixed(0)}% of the walk');
  }
}

/// [usedSpan] is the sensor-clock span the usable fixes cover, which is the
/// stretch every "how much of it" figure below is a fraction of.
void _summary(GpsComparison c, Micros usedSpan) {
  print('');
  print('=== Dead reckoning vs GPS ===');
  print('  fixes used  ${c.used} of ${c.fixes}  '
      '(median accuracy +-${c.medianAccuracyM.toStringAsFixed(1)} m)');
  print('  ground      ${c.truthDistanceM.toStringAsFixed(0)} m walked, '
      'estimator said ${c.estimateDistanceM.toStringAsFixed(0)} m');
  print('');

  // The headline. Rotation and translation removed, nothing else: the frame's
  // yaw origin was arbitrary by construction, so subtracting it is not
  // flattering the estimator, and everything left is genuinely its error.
  print('  ERROR       ${c.rigidFit.rmsM.toStringAsFixed(2)} m rms, '
      '${c.p95ErrorM.toStringAsFixed(2)} m p95, '
      '${c.rigidFit.maxM.toStringAsFixed(2)} m worst');
  final perMetre = c.errorPerMetre;
  if (perMetre != null) {
    print('              ${(perMetre * 100).toStringAsFixed(1)}% of distance walked');
  }
  print('');

  // Which of the two failures it was. They need completely different fixes and
  // a single rms cannot tell them apart. This test works on any route, which is
  // why it comes before the along/cross split rather than after it.
  print('  step length ${c.stepLengthFactor.toStringAsFixed(3)}x');
  if ((c.stepLengthFactor - 1).abs() > 0.05) {
    print('              multiply the estimator\'s step length by this');
  }
  print('  residual after correcting it: '
      '${c.similarityFit.rmsM.toStringAsFixed(2)} m rms');
  if (c.similarityFit.rmsM < c.rigidFit.rmsM * 0.6) {
    print('              -> most of the error is one miscalibrated constant');
  } else {
    print('              -> step length is not what is wrong here');
  }
  print('');

  // Read last, and only with the route in mind. On a closed loop — which is
  // nearly every recording taken so far — a short stride pulls the whole track
  // toward the centre of the loop, and on the legs that direction is sideways.
  // So a step-length fault reports as cross-track and is indistinguishable here
  // from a heading fault. The scale test above is what separates them.
  print('  across track ${c.crossTrackRmsM.toStringAsFixed(2)} m');
  print('  along track  ${c.alongTrackRmsM.toStringAsFixed(2)} m');
  print('  (on an out-and-back, across = heading and along = distance. On a');
  print('   closed loop a short stride also reads as across — use the scale');
  print('   above to tell them apart, not this ratio.)');
  print('');

  print('  frame offset ${_deg(c.rigidFit.rotationRad)} from the track fit '
      '(r ${c.rigidFit.coherence.toStringAsFixed(2)})');
  if (c.rigidFit.coherence < 0.8) {
    // A low r on the whole-session fit usually means a stretch where the
    // estimator moved and the walker did not. That inflates the error honestly
    // — phantom displacement is a real fault — but it drags the *rotation*
    // towards nothing, so the offset below is the number to believe.
    print('               low r: something in this walk does not match the truth');
    print('               in shape, so this rotation is a weak estimate');
  }
  final course = c.courseOffsetRad;
  if (course == null) {
    print('               no course-over-ground fixes to cross-check against');
  } else {
    // The same quantity from a completely independent measurement.
    print('               ${_deg(course)} from course over ground '
        '(r ${c.courseOffsetConcentration.toStringAsFixed(2)})');
    final gap = angleDiff(course, c.rigidFit.rotationRad);
    final drift = c.headingDriftRadPerMin;
    // Only claim a carry angle when there is nothing else the gap could be. A
    // track fit over a drifting walk returns some average of the offsets it saw,
    // so under drift the two numbers are measuring different things and their
    // difference is mostly the drift — not the way the phone was held.
    // The gap is only attributable to the carry when nothing else can explain
    // it: heading has to be known to be stable, and the fit it is being
    // differenced against has to be worth differencing. An unknown drift rate is
    // not the same as a zero one, and treating it as one is how a confident
    // wrong answer gets printed.
    final drifting = drift == null || (drift * 180 / math.pi).abs() > 0.5;
    if (drifting || c.rigidFit.coherence < 0.8) {
      print('               they differ by ${_deg(gap)}, but that gap cannot be');
      print('               attributed here — ${drift == null ? "the drift rate is unknown" : "heading is drifting"}'
          '${c.rigidFit.coherence < 0.8 ? " and the fit is weak" : ""}.');
      print('               Trust the course figure over the track fit: it is');
      print('               built from directions, so a stretch of phantom');
      print('               displacement cannot pull it.');
    } else {
      print('               they differ by ${_deg(gap)} — with heading stable,');
      print('               that difference is the carry angle: the phone');
      print('               pointing somewhere other than the way its owner walked.');
    }
  }

  final drift = c.headingDriftRadPerMin;
  print('');
  if (drift == null) {
    // "Not enough windows" on its own is not actionable, and the two things that
    // cause it need opposite advice. A recording can be long but mostly spent
    // standing still, or short but spent entirely walking — and telling someone
    // to walk more when they already walked the whole time is worse than saying
    // nothing.
    print('  heading drift  cannot be fitted: ${c.windows.length} '
        'window${c.windows.length == 1 ? "" : "s"} with enough motion to solve a '
        'rotation from, 3 needed');

    var moving = 0;
    for (final w in c.windows) {
      moving += w.end - w.start;
    }
    final span = usedSpan;
    final movingFraction = span > 0 ? moving / span : 0.0;

    if (span > 0 && movingFraction < 0.6) {
      print('                 only ${(100 * movingFraction).toStringAsFixed(0)}% '
          'of the recording was spent going anywhere — a stationary stretch');
      print('                 yields no rotation, so it yields no window');
      print('                 -> walk more of the route next time');
    } else {
      print('                 the walking is fine (${(100 * movingFraction).toStringAsFixed(0)}%); '
          'the recording is just short at ${_secs(span)}');
      // Fitting a rate through two points 40 s apart and quoting it per minute
      // is extrapolation, not measurement, and it would be quoted to two decimal
      // places like every other number here. Better to withhold it.
      print('                 -> a drift *rate* needs a few minutes of walking;');
      print('                    below that the slope is extrapolation');
    }
  } else {
    print('  HEADING DRIFT  ${_deg(drift)}/min');
    // Drift is unbounded; a constant offset is not. This converts the rate into
    // the number the design actually cares about: how long the estimate lasts.
    final degPerMin = (drift * 180 / math.pi).abs();
    if (degPerMin > 0.05) {
      final minutesTo30 = 30 / degPerMin;
      print('                 30 deg of heading error in '
          '${minutesTo30.toStringAsFixed(0)} min at this rate');
    } else {
      print('                 effectively stable over this recording');
    }
  }
}

/// Frame offset window by window: whether the estimate was wrong from the start
/// or went wrong somewhere in particular.
void _windows(GpsComparison c) {
  if (c.windows.isEmpty) return;
  print('');
  print('=== Frame offset over time ===');
  print('  A steadily marching offset is gyro drift. A step change is the moment');
  print('  something happened — a carry change, a magnetometer correction landing,');
  print('  or a stretch where the walker was not going anywhere.');
  print('');
  print('  ${"from".padLeft(8)} ${"to".padLeft(8)} ${"n".padLeft(4)} '
      '${"offset".padLeft(9)} ${"change".padLeft(8)} ${"rms".padLeft(7)}');

  final t0 = c.windows.first.start;
  double? previous;
  for (final w in c.windows) {
    final change = previous == null ? null : angleDiff(w.rotationRad, previous);
    previous = w.rotationRad;
    print('  ${_secs(w.start - t0).padLeft(8)} ${_secs(w.end - t0).padLeft(8)} '
        '${w.n.toString().padLeft(4)} '
        '${_deg(w.rotationRad).padLeft(9)} '
        '${(change == null ? "-" : _deg(change)).padLeft(8)} '
        '${"${w.rmsM.toStringAsFixed(1)}m".padLeft(7)}');
  }
}

/// Where the estimate was furthest from the truth, so the log can be opened at
/// the right moment rather than read from the top.
void _worst(GpsTruth truth, GpsComparison c) {
  final used = truth.samples.where((s) => s.usable).toList();
  if (used.isEmpty) return;

  final scored = <(double, GpsSample)>[];
  for (final s in used) {
    scored.add((c.rigidFit.residual(s.estimate, s.truth).norm, s));
  }
  scored.sort((a, b) => b.$1.compareTo(a.$1));

  final t0 = used.first.t;
  print('');
  print('=== Worst moments ===');
  for (final entry in scored.take(8)) {
    final s = entry.$2;
    print('  ${_secs(s.t - t0).padLeft(8)}  ${entry.$1.toStringAsFixed(1)} m off'
        '   (fix +-${s.accuracyM.toStringAsFixed(0)} m'
        '${s.speedMps == null ? "" : ", ${s.speedMps!.toStringAsFixed(1)} m/s"})');
  }
}

Future<void> _writeCsv(
  String path,
  GpsTruth truth,
  GpsComparison c,
  Micros logStart,
) async {
  final file = File(path);
  await file.parent.create(recursive: true);

  final buf = StringBuffer()
    ..writeln('t_s,gps_x,gps_y,pdr_x,pdr_y,err_m,'
        'gps_acc_m,gps_course_deg,pdr_heading_deg,gps_speed_mps,usable');

  // Both tracks are written in the *truth* frame: GPS as measured, and the
  // estimate mapped through the rigid fit. Plotting them in the estimator's
  // arbitrary frame instead would put north somewhere meaningless and make the
  // picture impossible to compare against a map.
  for (final s in truth.samples) {
    final mapped = c.rigidFit.apply(s.estimate);
    final err = s.usable ? (mapped - s.truth).norm : double.nan;
    buf.writeln([
      ((s.t - logStart) / kMicrosPerSecond).toStringAsFixed(3),
      s.usable ? s.truth.x.toStringAsFixed(3) : '',
      s.usable ? s.truth.y.toStringAsFixed(3) : '',
      mapped.x.toStringAsFixed(3),
      mapped.y.toStringAsFixed(3),
      err.isFinite ? err.toStringAsFixed(3) : '',
      s.accuracyM.isFinite ? s.accuracyM.toStringAsFixed(1) : '',
      s.courseRad == null ? '' : (s.courseRad! * 180 / math.pi).toStringAsFixed(1),
      (s.estimateHeading * 180 / math.pi).toStringAsFixed(1),
      s.speedMps?.toStringAsFixed(2) ?? '',
      s.usable ? 1 : 0,
    ].join(','));
  }

  await file.writeAsString(buf.toString());
}

String _deg(double radians) => '${(radians * 180 / math.pi).toStringAsFixed(1)} deg';

String _secs(Micros micros) => '${(micros / kMicrosPerSecond).toStringAsFixed(0)}s';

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
Score a recorded session against the GPS track walked alongside it.

Usage:
  dart run tools/gpscheck.dart <log.olog> [options]
  dart run tools/gpscheck.dart --synthetic --drift 0.035

Options:
  --synthetic       Score a generated walk whose errors are known in advance,
                    to check the report reads correctly before trusting it
  --drift <rad/min> Heading drift to inject into the synthetic walk
  --dance <seconds> Stationary stretch inside the synthetic loop (default 120).
                    Use 0 for a walk-only loop, which is what leaves enough
                    motion for the heading drift rate to be fitted.
  --seed <int>      Synthetic RNG seed (default 42)
  --csv <path>      Write both tracks, in the truth frame, for tools/analyze.py
  -h, --help        This message

GPS is recorded as a parallel measurement and never fed back into the estimate,
so a log walked under a sky is directly comparable to one walked indoors.
''');
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
