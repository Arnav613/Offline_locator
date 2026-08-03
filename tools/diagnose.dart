// Instruments a recorded log stage by stage, so a bad number can be traced to
// the feature that produced it.
//
// replay.dart answers "how far off was it". This answers "why": it re-runs the
// same PDR stages while recording every step's classification features, every
// magnetometer sample's gate verdict, and the distance lost at each stage.
//
//   dart run tools/diagnose.dart logs/session.olog
//
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;

import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/pdr/heading_tracker.dart';
import 'package:offline_location/core/pdr/motion_classifier.dart';
import 'package:offline_location/core/pdr/pdr_config.dart';
import 'package:offline_location/core/pdr/step_detector.dart';
import 'package:offline_location/core/pdr/step_length.dart';
import 'package:offline_location/core/pdr/travel_direction.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/types.dart';

Future<int> main(List<String> args) async {
  final path = args.where((a) => !a.startsWith('--')).firstOrNull;
  if (path == null) {
    stderr.writeln('usage: dart run tools/diagnose.dart <log.olog>');
    return 2;
  }
  final log = await readLogFile(path);

  _timestamps(log.events);
  _magnetometer(log.events);
  _motion(log.events);
  _candidateFeatures(log.events);
  _travelDirection(log.events);
  _rectangularity(log.events);
  _cadenceSpectrum(log.events);
  return 0;
}

// --- Travel direction --------------------------------------------------------

/// Checks the assumptions behind [TravelDirectionEstimator] one at a time.
///
/// The estimator made the walk log dramatically worse, so each link in the chain
/// is verified separately rather than tuned: is the reference frame really
/// z-up, is the principal axis coherent at all, and — the decisive one — does
/// the angle between the travel axis and the phone's own forward axis hold
/// still? The phone was hand-carried for the whole recording, so that angle
/// should be close to constant. If it wanders, the axis is not tracking travel.
void _travelDirection(List<Event> events) {
  print('=== Travel direction assumptions ===');

  final tracker = HeadingTracker();
  final estimator = TravelDirectionEstimator();
  final verticalZ = <double>[];
  final horizMag = <double>[];
  final coherences = <double>[];
  final misalignment = <double>[];
  var flips = 0;
  double? prevAlpha;

  for (final e in events) {
    if (e is AttitudeEvent) {
      tracker.updateAttitude(e);
      continue;
    }
    if (e is! ImuEvent) continue;
    final att = tracker.attitude;
    if (att == null) continue;

    final world = att.rotate(e.accel);
    verticalZ.add(world.z);
    horizMag.add(math.sqrt(world.x * world.x + world.y * world.y));

    estimator.update(e, att);
    final instant = TravelDirectionEstimator.deviceForwardBearing(att);
    final est = estimator.estimate(deviceForwardBearing: instant);
    if (est == null) continue;
    // The estimate's own window-averaged forward bearing, which is what
    // `MisalignmentEstimator` differences against. Using the instantaneous one
    // here reported a carry angle of 72.8 deg on a hand-carried log whose truth
    // is zero, purely from the timescale mismatch.
    final fwd = est.deviceForwardBearing;
    if (fwd == null) continue;
    coherences.add(est.coherence);
    final alpha = wrapPi(est.referenceBearing - fwd);
    misalignment.add(alpha);
    if (prevAlpha != null && angleDiff(alpha, prevAlpha).abs() > math.pi / 2) {
      flips++;
    }
    prevAlpha = alpha;
  }

  if (verticalZ.isEmpty) {
    print('  no attitude samples');
    return;
  }
  // If the reference frame is gravity-aligned with z up, rotating the raw
  // accelerometer into it must put ~+9.81 on z and leave x,y small. Anything
  // else means "horizontal" is not horizontal and the whole fit is meaningless.
  _percentiles('  rotated accel z (expect ~+9.8)', verticalZ);
  _percentiles('  rotated accel |xy| (expect small)', horizMag);

  if (coherences.isEmpty) {
    print('  no travel estimates produced at all');
    print('');
    return;
  }
  _percentiles('  coherence         ', coherences);

  // Accumulated AXIALLY, because that is what `MisalignmentEstimator` does —
  // `CircularAccumulator(harmonic: 2)`. Reporting it directionally, as this did
  // until 2026-08-03, does not merely present the same number differently: the
  // fitted axis is a line whose sign is chosen by continuity, so a walk that
  // reverses carries samples 180 degrees apart that describe the *same* carry.
  // Directionally those cancel. Measured on `100-steps-ends-at-start`, a
  // hand-carried log whose true carry angle is zero, the same samples read
  // -154.0 deg at r=0.079 directionally and +2.8 deg at r=0.682 axially. The
  // first is an artefact of the report; the second is what the estimator sees.
  final meanAlpha = circularMean(misalignment, harmonic: 2) ?? 0;
  final r = circularConcentration(misalignment, harmonic: 2);
  final circStd = r <= 1e-9 ? math.pi : math.sqrt(-2 * math.log(r.clamp(1e-9, 1.0))) / 2;
  print('  misalignment (travel axis vs phone forward, axial):');
  print('    mean ${(meanAlpha * 180 / math.pi).toStringAsFixed(1)} deg, '
      'circular sd ${(circStd * 180 / math.pi).toStringAsFixed(1)} deg, '
      'concentration r=${r.toStringAsFixed(3)}');
  print('    180-degree flips between consecutive estimates: $flips '
      'of ${misalignment.length}');

  // Does demanding a more directional step-frequency fit buy a more stable
  // answer? If the method works at all, concentration must climb with coherence.
  print('  misalignment concentration by coherence band:');
  for (final band in [(0.15, 0.3), (0.3, 0.45), (0.45, 0.6), (0.6, 0.8), (0.8, 1.01)]) {
    final inBand = <double>[];
    for (var i = 0; i < misalignment.length; i++) {
      if (coherences[i] < band.$1 || coherences[i] >= band.$2) continue;
      inBand.add(misalignment[i]);
    }
    if (inBand.isEmpty) continue;
    final rb = circularConcentration(inBand, harmonic: 2);
    final mb = (circularMean(inBand, harmonic: 2) ?? 0) * 180 / math.pi;
    print('    coherence ${band.$1.toStringAsFixed(2)}-${band.$2.toStringAsFixed(2)}: '
        'n=${inBand.length.toString().padLeft(6)}  r=${rb.toStringAsFixed(3)}  '
        'mean=${mb.toStringAsFixed(1).padLeft(6)} deg');
  }
  print('');
}

/// Independent test that does not involve the phone's own axis at all.
///
/// The walk was six laps of a rectangular building, so the true direction of
/// travel spends nearly all its time on one of four bearings ninety degrees
/// apart. Multiplying a bearing by four collapses that four-fold symmetry onto a
/// single direction, so the circular concentration of `4 * bearing` measures how
/// rectangular a bearing series is. A real travel bearing should score high; a
/// noisy one should score near zero.
void _rectangularity(List<Event> events) {
  print('=== Rectangularity (six laps of an 85x50 m building) ===');
  final tracker = HeadingTracker();
  final estimator = TravelDirectionEstimator();
  final travel = <double>[];
  final device = <double>[];

  for (final e in events) {
    if (e is AttitudeEvent) {
      tracker.updateAttitude(e);
      continue;
    }
    if (e is! ImuEvent) continue;
    final att = tracker.attitude;
    if (att == null) continue;
    estimator.update(e, att);
    final fwd = TravelDirectionEstimator.deviceForwardBearing(att);
    if (fwd == null) continue;
    final est = estimator.estimate(deviceForwardBearing: fwd);
    if (est != null) travel.add(est.referenceBearing);
    device.add(fwd);
  }

  double fourFold(List<double> angles) {
    if (angles.isEmpty) return 0;
    var ss = 0.0, cc = 0.0;
    for (final a in angles) {
      ss += math.sin(4 * a);
      cc += math.cos(4 * a);
    }
    return math.sqrt(ss * ss + cc * cc) / angles.length;
  }

  // NOTE: this metric is invariant under a 90-degree rotation, since
  // 4*(a + pi/2) = 4a + 2pi. So it cannot be used to test whether the principal
  // axis is picking up lateral sway rather than forward surge — both score
  // identically by construction. It does mean a low score rules out *both*
  // axes at once, which is the useful half.
  print('  travel axis        n=${travel.length}  '
      '4-fold concentration=${fourFold(travel).toStringAsFixed(3)}');
  print('  phone forward axis n=${device.length}  '
      '4-fold concentration=${fourFold(device).toStringAsFixed(3)}');
  print('  higher = more rectangular. The true path was a rectangle, so whichever');
  print('  series scores higher is the one actually following the building.');
  print('');
}

/// Where the accelerometer's energy actually sits, in Hz.
///
/// Decides the 1565-versus-2000 step question without needing anyone to count.
/// The detector reports 1.76 footfalls per second. If the signal's fundamental
/// really is near 1.76 Hz then it is timing footfalls correctly and the wrist
/// tracker is over-counting; if the fundamental is nearer 2.26 Hz then footfalls
/// are being merged and a fifth of the walk is missing.
void _cadenceSpectrum(List<Event> events) {
  print('=== Where the accelerometer energy sits ===');
  final imu = events.whereType<ImuEvent>().toList();
  if (imu.length < 1000) {
    print('  not enough samples');
    return;
  }

  const windowSeconds = 8.0;
  final peaks = <double>[];
  final buf = <(double, double)>[]; // seconds, magnitude
  final t0 = imu.first.t;
  var nextEmit = 0.0;

  for (final e in imu) {
    final ts = (e.t - t0) / 1e6;
    buf.add((ts, e.accel.norm));
    while (buf.isNotEmpty && buf.first.$1 < ts - windowSeconds) {
      buf.removeAt(0);
    }
    if (ts < nextEmit || buf.length < 500) continue;
    nextEmit = ts + 4.0;

    final mean = buf.map((s) => s.$2).reduce((a, b) => a + b) / buf.length;
    var bestF = 0.0, bestP = 0.0;
    // 0.05 Hz resolution: fine enough to separate 1.76 from 2.26 decisively.
    for (var f = 0.8; f <= 4.0; f += 0.05) {
      var re = 0.0, im = 0.0;
      for (final s in buf) {
        final ang = 2 * math.pi * f * s.$1;
        re += (s.$2 - mean) * math.cos(ang);
        im += (s.$2 - mean) * math.sin(ang);
      }
      final power = re * re + im * im;
      if (power > bestP) {
        bestP = power;
        bestF = f;
      }
    }
    if (bestP > 0) peaks.add(bestF);
  }

  if (peaks.isEmpty) {
    print('  no windows');
    return;
  }
  _percentiles('  dominant frequency, Hz', peaks);
  final sorted = List.of(peaks)..sort();
  final median = sorted[sorted.length ~/ 2];
  print('  detector reported 1.76 footfalls/s over this walk.');
  print('  measured dominant frequency: ${median.toStringAsFixed(2)} Hz');
  if ((median - 1.76).abs() < (median - 2.26).abs()) {
    print('  -> matches the detector. The wrist tracker is over-counting.');
  } else {
    print('  -> matches ~2.26 Hz. The detector is merging footfalls.');
  }
  print('');
}

// --- Candidate classifier features -------------------------------------------

/// Scores alternative motion features against a log known to be entirely
/// walking.
///
/// The current classifier thresholds raw `accelStd`, which is an absolute
/// quantity: it depends on where the phone is carried, so a threshold set for a
/// pocket is wrong for a hand. A feature that is a *ratio* has no such scale, so
/// the test is how tightly it clusters over a recording that contains only one
/// activity. A feature that varies 2x across pure walking cannot separate
/// walking from anything; a feature that varies 10% has room to.
///
/// This measures the walking side only. Nothing here sets a threshold — that
/// needs a recording containing the other activity.
void _candidateFeatures(List<Event> events) {
  print('=== Candidate features, over a log that is 100% walking ===');

  const windowSeconds = 4.0;
  const hopSeconds = 1.0;

  final imu = events.whereType<ImuEvent>().toList();
  if (imu.length < 100) {
    print('  not enough IMU samples');
    return;
  }

  // Gravity by low-pass, so the split into vertical and horizontal does not
  // depend on the platform's fused attitude being present.
  var gravity = imu.first.accel;
  const gravityTau = 0.5;

  final buf = <(Micros, Vec3, Vec3, Vec3)>[]; // t, accel, gyro, gravity
  Micros? lastT;
  Micros nextEmit = imu.first.t;

  final accelStd = <double>[];
  final gyroStd = <double>[];
  final vertFrac = <double>[];
  final stepBandFrac = <double>[];
  final peakSharpness = <double>[];
  final gyroOverAccel = <double>[];

  for (final e in imu) {
    final dt = lastT == null ? 0.008 : (e.t - lastT) / 1e6;
    lastT = e.t;
    if (dt > 0 && dt < 1.0) {
      final a = 1 - math.exp(-dt / gravityTau);
      gravity = gravity + (e.accel - gravity) * a;
    }
    buf.add((e.t, e.accel, e.gyro, gravity));

    final cutoff = e.t - (windowSeconds * 1e6).round();
    while (buf.isNotEmpty && buf.first.$1 < cutoff) {
      buf.removeAt(0);
    }
    if (e.t < nextEmit || buf.length < 200) continue;
    nextEmit = e.t + (hopSeconds * 1e6).round();

    // Accelerometer magnitude: the signal the step detector and the current
    // classifier both work from.
    final mag = buf.map((s) => s.$2.norm).toList();
    final aStd = _std(mag);
    final gStd = _std(buf.map((s) => s.$3.norm).toList());
    accelStd.add(aStd);
    gyroStd.add(gStd);
    if (aStd > 1e-6) gyroOverAccel.add(gStd / aStd);

    // Vertical vs horizontal energy. A footfall drives the body up and down;
    // swinging a hand or waving an arm drives it sideways. The ratio is
    // dimensionless, so it does not care how hard the phone is being shaken.
    var vertVar = 0.0, horizVar = 0.0;
    for (final s in buf) {
      final g = s.$4;
      final gn = g.norm;
      if (gn < 1e-6) continue;
      final unit = g * (1 / gn);
      final along = s.$2.x * unit.x + s.$2.y * unit.y + s.$2.z * unit.z;
      final vertComponent = along - gn; // remove gravity itself
      final horiz = s.$2 - unit * along;
      vertVar += vertComponent * vertComponent;
      horizVar += horiz.norm * horiz.norm;
    }
    final totalVar = vertVar + horizVar;
    if (totalVar > 1e-9) vertFrac.add(vertVar / totalVar);

    // Spectral concentration. Walking is a narrowband periodic signal at the
    // step rate; unstructured motion spreads its energy out. Both numbers below
    // are fractions of the same total, so again there is no scale.
    final meanMag = mag.reduce((a, b) => a + b) / mag.length;
    final centred = mag.map((m) => m - meanMag).toList();
    final times = buf.map((s) => (s.$1 - buf.first.$1) / 1e6).toList();

    var bandEnergy = 0.0;
    var totalEnergy = 0.0;
    var peakEnergy = 0.0;
    for (var f = 0.4; f <= 12.0; f += 0.25) {
      var re = 0.0, im = 0.0;
      for (var i = 0; i < centred.length; i++) {
        final ang = 2 * math.pi * f * times[i];
        re += centred[i] * math.cos(ang);
        im += centred[i] * math.sin(ang);
      }
      final power = re * re + im * im;
      totalEnergy += power;
      if (f >= 1.2 && f <= 3.0) {
        bandEnergy += power;
        if (power > peakEnergy) peakEnergy = power;
      }
    }
    if (totalEnergy > 1e-9) {
      stepBandFrac.add(bandEnergy / totalEnergy);
      peakSharpness.add(peakEnergy / totalEnergy);
    }
  }

  print('  ${accelStd.length} windows of ${windowSeconds}s, every ${hopSeconds}s');
  print('  "spread" = p95/p05. Lower is better: it means the feature says the');
  print('  same thing regardless of pace and grip, so a threshold transfers.');
  print('');
  _scored('accelStd (current feature)', accelStd);
  _scored('gyroStd, rad/s', gyroStd);
  _scored('gyroStd / accelStd', gyroOverAccel);
  _scored('vertical energy fraction', vertFrac);
  _scored('step-band energy fraction', stepBandFrac);
  _scored('single-peak sharpness', peakSharpness);
  print('');
}

void _scored(String label, List<double> values) {
  if (values.isEmpty) return;
  final v = List.of(values)..sort();
  double p(double q) => v[(q * (v.length - 1)).round()];
  final spread = p(0.05) > 1e-9 ? p(0.95) / p(0.05) : double.infinity;
  print('  ${label.padRight(28)} p05=${p(0.05).toStringAsFixed(3)} '
      'p50=${p(0.50).toStringAsFixed(3)} p95=${p(0.95).toStringAsFixed(3)}  '
      'spread=${spread.isFinite ? "${spread.toStringAsFixed(1)}x" : "-"}');
}

double _std(List<double> v) {
  if (v.length < 2) return 0;
  final mean = v.reduce((a, b) => a + b) / v.length;
  var acc = 0.0;
  for (final x in v) {
    acc += (x - mean) * (x - mean);
  }
  return math.sqrt(acc / v.length);
}

// --- Timestamps --------------------------------------------------------------

/// The reported span is only meaningful if every stream covers the same window.
/// A single stray event at an implausible timestamp stretches the span and
/// silently divides every reported sample rate.
void _timestamps(List<Event> events) {
  print('=== Timestamp span by event kind ===');
  final byKind = <String, List<Micros>>{};
  for (final e in events) {
    byKind.putIfAbsent(e.kind, () => []).add(e.t);
  }
  for (final entry in byKind.entries) {
    final ts = entry.value..sort();
    final first = ts.first / 1e6;
    final last = ts.last / 1e6;
    // Median gap, not mean: robust to one huge outlier gap.
    final gaps = <double>[];
    for (var i = 1; i < ts.length; i++) {
      gaps.add((ts[i] - ts[i - 1]) / 1e6);
    }
    gaps.sort();
    final medianGap = gaps.isEmpty ? 0.0 : gaps[gaps.length ~/ 2];
    print('  ${entry.key.padRight(5)} n=${entry.value.length.toString().padLeft(7)}  '
        'first=${first.toStringAsFixed(1)}s  last=${last.toStringAsFixed(1)}s  '
        'span=${(last - first).toStringAsFixed(1)}s  '
        'medianGap=${(medianGap * 1000).toStringAsFixed(1)}ms  '
        'impliedHz=${medianGap > 0 ? (1 / medianGap).toStringAsFixed(1) : "-"}');
  }

  // Largest gaps anywhere in the merged stream: a recording that paused is a
  // different failure from one that ran continuously.
  final all = events.map((e) => e.t).toList()..sort();
  final gaps = <(double, double)>[];
  for (var i = 1; i < all.length; i++) {
    final g = (all[i] - all[i - 1]) / 1e6;
    if (g > 1.0) gaps.add((g, all[i - 1] / 1e6));
  }
  gaps.sort((a, b) => b.$1.compareTo(a.$1));
  if (gaps.isNotEmpty) {
    print('  gaps >1s: ${gaps.length}');
    for (final g in gaps.take(5)) {
      print('    ${g.$1.toStringAsFixed(1)}s gap starting at t=${g.$2.toStringAsFixed(1)}s');
    }
  } else {
    print('  no gaps >1s — recording ran continuously');
  }
  print('');
}

// --- Magnetometer ------------------------------------------------------------

/// What the field actually looked like, so the gate constants can be set from
/// measurement rather than from a table for the wrong continent.
void _magnetometer(List<Event> events) {
  print('=== Magnetometer ===');
  final tracker = HeadingTracker();
  final mags = <double>[];
  final dips = <double>[];
  final biasNorms = <double>[];
  final rawMags = <double>[];
  final biasX = <double>[], biasY = <double>[], biasZ = <double>[];
  var noAttitude = 0;

  for (final e in events) {
    if (e is AttitudeEvent) {
      tracker.updateAttitude(e);
    } else if (e is MagEvent) {
      final att = tracker.attitude;
      if (att == null) {
        noAttitude++;
        continue;
      }
      final f = HeadingTracker.correctedField(e);
      mags.add(f.norm);
      rawMags.add(e.field.norm);
      final b = e.bias;
      if (b != null) {
        biasNorms.add(b.norm);
        biasX.add(b.x);
        biasY.add(b.y);
        biasZ.add(b.z);
      }
      final world = att.rotate(f);
      final horiz = math.sqrt(world.x * world.x + world.y * world.y);
      if (horiz > 1e-6) dips.add(math.atan2(-world.z, horiz).abs() * 180 / math.pi);
    }
  }

  if (mags.isEmpty) {
    print('  no usable magnetometer samples');
    print('');
    return;
  }
  print('  samples ${mags.length}  (skipped $noAttitude before first attitude)');
  _percentiles('  |B| raw, uT      ', rawMags);
  _percentiles('  |B| corrected, uT', mags);
  _percentiles('  dip, deg          ', dips);
  if (biasNorms.isNotEmpty) {
    // A hard-iron offset is fixed in the body frame, so its components should be
    // near-constant. Components that wander mean the platform is still solving
    // for the bias and the "corrected" field inherits that error.
    _percentiles('  |bias|, uT        ', biasNorms);
    _percentiles('  bias.x, uT        ', biasX);
    _percentiles('  bias.y, uT        ', biasY);
    _percentiles('  bias.z, uT        ', biasZ);
  }

  // What each stage would reject on its own, at the current constants. Run
  // independently rather than in sequence, because a sample rejected on
  // magnitude never reaches the inclination test and its dip stays invisible.
  const cfg = HeadingConfig();
  const expectedField = 48.0;
  const fieldTolerance = 8.0;
  final magFail =
      mags.where((m) => (m - expectedField).abs() > fieldTolerance).length;
  final dipFail = dips
      .where((d) => (d * math.pi / 180 - cfg.expectedDipRad).abs() > cfg.dipToleranceRad)
      .length;
  final dipDeg = cfg.expectedDipRad * 180 / math.pi;
  final dipTolDeg = cfg.dipToleranceRad * 180 / math.pi;

  // Printed from the config rather than typed out. This line read
  // "dip=65.9+-20.1 deg" for a day after `expectedDipRad` was corrected to
  // 0.50 rad for Mumbai, so the tool was contradicting the engine it exists to
  // explain.
  print('  at current constants (|B|=$expectedField+-$fieldTolerance uT, '
      'dip=${dipDeg.toStringAsFixed(1)}+-${dipTolDeg.toStringAsFixed(1)} deg):');
  print('    magnitude rejects  $magFail/${mags.length} '
      '(${(100 * magFail / mags.length).toStringAsFixed(1)}%)');
  print('    inclination rejects $dipFail/${dips.length} '
      '(${(100 * dipFail / dips.length).toStringAsFixed(1)}%)');

  // Neither of the above runs if the hard-iron gate fires first, and on every
  // recording taken so far it does. Reported last but decided first, because a
  // magnitude or dip figure computed from a contaminated field describes the
  // magnet rather than the hemisphere.
  if (biasNorms.isNotEmpty) {
    final overBias =
        biasNorms.where((b) => b > cfg.maxHardIronUt).length;
    if (overBias > 0) {
      final median = (List.of(biasNorms)..sort())[biasNorms.length ~/ 2];
      print('');
      print('    DEVICE MAGNET: $overBias/${biasNorms.length} samples carry a '
          'hard-iron bias over ${cfg.maxHardIronUt.toStringAsFixed(0)} uT '
          '(median ${median.toStringAsFixed(0)} uT).');
      print('    These are rejected before either test above, so those two '
          'numbers are advisory only.');
      print('    Find the magnet — case, mount plate, popsocket, watch — and '
          'remove it. No constant recovers this.');
    }
  }
  print('');
}

// --- Motion classification ---------------------------------------------------

/// Re-runs detection and classification, recording which vote fired on every
/// step. `suppressed 62%` is only actionable once it is broken down by cause.
void _motion(List<Event> events) {
  print('=== Steps and motion classification ===');
  const config = PdrConfig();
  final detector = StepDetector(config: config.stepDetector);
  final classifier = MotionClassifier(config: config.motion);
  final heading = HeadingTracker();
  final stepLength = StepLengthEstimator(config: config.stepLength);

  var total = 0;
  var carried = 0;
  var lostNoHeading = 0;
  final byState = <MotionState, int>{};
  // Which thresholds were over the line on suppressed steps.
  var voteAccel = 0, voteIrreg = 0, voteSpread = 0, hardAccel = 0, cadenceOut = 0;
  var distanceCarried = 0.0;
  var distanceIfAllCounted = 0.0;

  final accelStdWalking = <double>[];
  final irregAll = <double>[];
  final spreadAll = <double>[];
  final confidences = <double>[];

  // Time spent in each state, integrated over IMU samples rather than steps.
  final timeInState = <MotionState, double>{};
  Micros? lastImuT;

  for (final e in events) {
    if (e is AttitudeEvent) {
      heading.updateAttitude(e);
      continue;
    }
    if (e is MagEvent) {
      heading.updateMagnetometer(e);
      continue;
    }
    if (e is! ImuEvent) continue;

    if (lastImuT != null) {
      final dt = (e.t - lastImuT) / 1e6;
      if (dt > 0 && dt < 1.0) {
        timeInState[classifier.state] = (timeInState[classifier.state] ?? 0) + dt;
      }
    }
    lastImuT = e.t;

    final step = detector.update(e);
    classifier.updateAccel(accelStd: detector.accelStdDev, t: e.t);
    if (step == null) continue;

    total++;
    final h = heading.heading;
    classifier.addStep(step, heading: h);
    final state = classifier.state;
    final f = classifier.features!;
    byState[state] = (byState[state] ?? 0) + 1;
    irregAll.add(f.cadenceIrregularity);
    if (f.headingSpread != null) spreadAll.add(f.headingSpread!);

    final len = stepLength.estimate(step);
    distanceIfAllCounted += len;

    final confidence = classifier.travelConfidence;
    confidences.add(confidence);

    if (!state.contributesDisplacement || confidence <= 0) {
      if (f.accelStd > config.motion.accelStdHardLimit) hardAccel++;
      if (f.accelStd > config.motion.accelStdSoftLimit) voteAccel++;
      if (f.cadenceIrregularity > config.motion.maxCadenceIrregularity) voteIrreg++;
      final s = f.headingSpread;
      if (s != null && s > config.motion.maxHeadingSpread) voteSpread++;
      if (f.cadenceHz < config.motion.minWalkCadence ||
          f.cadenceHz > config.motion.maxWalkCadence) {
        cadenceOut++;
      }
      continue;
    }
    if (h == null) {
      lostNoHeading++;
      continue;
    }
    accelStdWalking.add(f.accelStd);
    carried++;
    // Confidence scales the step, so partial belief shows up as partial distance.
    distanceCarried += len * confidence;
  }

  print('  steps detected     $total');
  print('  carried travel     $carried '
      '(${(100 * carried / math.max(1, total)).toStringAsFixed(0)}%)');
  print('  dropped: no heading  $lostNoHeading');
  print('  by classified state:');
  for (final entry in byState.entries) {
    print('    ${entry.key.name.padRight(8)} ${entry.value}');
  }
  print('  time in state (s):');
  for (final entry in timeInState.entries) {
    print('    ${entry.key.name.padRight(8)} ${entry.value.toStringAsFixed(1)}');
  }
  final suppressed = total - carried - lostNoHeading;
  if (suppressed > 0) {
    print('  of $suppressed suppressed steps, thresholds over the line:');
    print('    accelStd > ${config.motion.accelStdSoftLimit}        $voteAccel');
    print('    accelStd > ${config.motion.accelStdHardLimit} (decisive)  $hardAccel');
    print('    irregularity > ${config.motion.maxCadenceIrregularity}   $voteIrreg');
    print('    headingSpread > ${config.motion.maxHeadingSpread}  $voteSpread');
    print('    cadence outside ${config.motion.minWalkCadence}-'
        '${config.motion.maxWalkCadence} Hz  $cadenceOut');
  }
  print('  distance carried   ${distanceCarried.toStringAsFixed(1)} m');
  print('  distance if every step counted  '
      '${distanceIfAllCounted.toStringAsFixed(1)} m');
  print('');
  if (confidences.isNotEmpty) _percentiles('  travelConfidence   ', confidences);
  if (irregAll.isNotEmpty) _percentiles('  cadenceIrregularity', irregAll);
  if (spreadAll.isNotEmpty) _percentiles('  headingSpread, rad ', spreadAll);
  if (accelStdWalking.isNotEmpty) {
    _percentiles('  accelStd when walking', accelStdWalking);
  }
  print('');
}

// --- Helpers -----------------------------------------------------------------

void _percentiles(String label, List<double> values) {
  final v = List.of(values)..sort();
  double p(double q) => v[(q * (v.length - 1)).round()];
  print('$label  min=${v.first.toStringAsFixed(2)} '
      'p05=${p(0.05).toStringAsFixed(2)} '
      'p25=${p(0.25).toStringAsFixed(2)} '
      'p50=${p(0.50).toStringAsFixed(2)} '
      'p75=${p(0.75).toStringAsFixed(2)} '
      'p95=${p(0.95).toStringAsFixed(2)} '
      'max=${v.last.toStringAsFixed(2)}');
}

extension _FirstOrNull<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
