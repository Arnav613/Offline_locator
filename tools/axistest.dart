// Measures whether the fore-aft and side-to-side gait axes can be told apart by
// their oscillation frequency, which is the one discriminator
// `MisalignmentConfig.axisResolved` lists as untried.
//
//   dart run tools/axistest.dart logs/**/*.olog
//
// The physics: the body is braked and re-accelerated once per *footfall*, so the
// fore-aft surge oscillates at the step frequency. It sways toward whichever leg
// is bearing weight, so the side-to-side motion completes one cycle per *stride*
// — two steps — at half that. Vertical bounce is also once per footfall, which
// is what makes it a usable reference for the step frequency itself.
//
// Why this test and not the two that failed: the ratio of energy at f to energy
// at f/2 along an axis is a property of what that axis *is*, not of how it is
// oriented relative to the phone. `lateralDominance` failed because it measured
// the carry angle it was being asked to resolve; `forwardSkew` failed because it
// did not separate the axes at all. This one is measured against a truth the
// recording already fixes: on a hand-carried log the phone's forward axis *is*
// the travel axis, so R_forward must come out above R_lateral.
//
// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:math' as math;

import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/pdr/heading_tracker.dart';
import 'package:offline_location/core/pdr/travel_direction.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/core/types.dart';

/// Window the spectrum is computed over.
///
/// Long compared with [TravelDirectionConfig.window] on purpose. Resolving f
/// from f/2 needs several cycles of the *slower* of the two: at a 1.75 Hz
/// cadence the sway runs at 0.88 Hz, so a 2 s window holds under two cycles and
/// the two frequencies are barely one resolution bin apart. 6 s holds five.
const _windowS = 6.0;
const _stepS = 1.0;

/// Where the step frequency is looked for, Hz. Wide enough for a slow amble and
/// a brisk walk, narrow enough to exclude the sway itself at the bottom and
/// sensor noise at the top.
const _fMin = 1.1;
const _fMax = 3.2;

Future<int> main(List<String> args) async {
  final paths = args.where((a) => !a.startsWith('--')).toList();
  if (paths.isEmpty) {
    stderr.writeln('usage: dart run tools/axistest.dart <log.olog> [<log.olog>...]');
    return 2;
  }

  print('=== Frequency axis discriminator ===');
  print('window ${_windowS}s every ${_stepS}s, step frequency sought in '
      '$_fMin-$_fMax Hz from vertical bounce.');
  print('');
  print('R = energy(f_step) / energy(f_step/2) along an axis.');
  print('Surge oscillates per footfall so R is high; sway oscillates per stride');
  print('so R is low. On a hand-carried log the phone forward axis IS the travel');
  print('axis, so "fwd wins" should approach 100%.');
  print('');
  print('log                                           n   R_fwd   R_lat   '
      'sep   wins   axisErr    r  | steady: travel  phone');
  print('-' * 122);

  final allSep = <double>[];
  final allErr = <double>[];
  var allWins = 0;
  var allN = 0;

  for (final path in paths) {
    final result = await _score(path);
    if (result == null) continue;
    final name = path.split(RegExp(r'[/\\]')).last;
    final short = name.length > 42 ? name.substring(0, 42) : name.padRight(42);
    print('$short ${result.n.toString().padLeft(4)}  '
        '${result.rFwd.toStringAsFixed(2).padLeft(6)}  '
        '${result.rLat.toStringAsFixed(2).padLeft(6)}  '
        '${result.separation.toStringAsFixed(2).padLeft(5)}  '
        '${(100 * result.winRate).toStringAsFixed(0).padLeft(4)}%  '
        '${result.spectralMean.toStringAsFixed(1).padLeft(7)}  '
        '${result.spectralR.toStringAsFixed(3)}  | inst '
        '${result.instantMean.toStringAsFixed(1).padLeft(6)} '
        '${result.instantR.toStringAsFixed(3)}  | steady '
        '${result.spectralSteady.toStringAsFixed(3)}  '
        '${result.forwardSteady.toStringAsFixed(3)}');
    allSep.addAll(result.separations);
    allErr.addAll(result.spectralErr);
    allWins += result.wins;
    allN += result.n;
  }

  if (allN == 0) {
    print('no usable windows');
    return 1;
  }

  allSep.sort();
  double q(double p) => allSep[(p * (allSep.length - 1)).round()];
  print('-' * 92);
  print('pooled  n=$allN  fwd wins ${(100 * allWins / allN).toStringAsFixed(1)}%');
  print('  separation log2(R_fwd/R_lat)  p05=${q(0.05).toStringAsFixed(2)} '
      'p25=${q(0.25).toStringAsFixed(2)} p50=${q(0.50).toStringAsFixed(2)} '
      'p75=${q(0.75).toStringAsFixed(2)} p95=${q(0.95).toStringAsFixed(2)}');
  print('');
  print('A usable discriminator needs the median separation clearly above 0 and');
  print('a win rate high enough that the axial average survives the minority.');

  // How much of a margin is needed before a window should be believed at all.
  for (final gate in [0.0, 0.5, 1.0, 1.5, 2.0]) {
    final kept = allSep.where((s) => s.abs() >= gate).toList();
    final right = kept.where((s) => s > 0).length;
    if (kept.isEmpty) continue;
    print('  |separation| >= ${gate.toStringAsFixed(1)}: keeps '
        '${(100 * kept.length / allN).toStringAsFixed(0)}% of windows, '
        '${(100 * right / kept.length).toStringAsFixed(1)}% correct');
  }
  return 0;
}

class _Score {
  final int n;
  final int wins;
  final double rFwd;
  final double rLat;
  final List<double> separations;
  final List<double> spectralErr;

  _Score(this.n, this.wins, this.rFwd, this.rLat, this.separations, this.spectralErr);

  double get winRate => n == 0 ? 0 : wins / n;
  double get separation => _median(separations);

  /// Axial concentration of the spectral axis about the phone forward axis, and
  /// its circular mean. Compare against the covariance fit's r=0.159-0.32 that
  /// `diagnose.dart` reports for the same recordings.
  double get spectralR => circularConcentration(spectralErr, harmonic: 2);
  double get spectralMean => (circularMean(spectralErr, harmonic: 2) ?? 0) * 180 / math.pi;

  /// Axial steadiness of each candidate bearing *on its own*, which is the test
  /// that decides whether displacement can be driven from it directly.
  ///
  /// Axial is the right measure here even for the back-and-forth logs: walking a
  /// line and walking back down it are the same *axis*, so a good estimator
  /// scores high on both those and on the straight-line walks. Where the two
  /// columns separate is a log where the phone was turned — the travel axis
  /// should hold while the phone's own axis does not.
  final List<double> spectralAbs = [];
  final List<double> forwardAbs = [];
  double get spectralSteady => circularConcentration(spectralAbs, harmonic: 2);
  double get forwardSteady => circularConcentration(forwardAbs, harmonic: 2);

  final List<double> instantErr = [];
  double get instantR => circularConcentration(instantErr, harmonic: 2);
  double get instantMean => (circularMean(instantErr, harmonic: 2) ?? 0) * 180 / math.pi;
}

Future<_Score?> _score(String path) async {
  final log = await readLogFile(path);
  final tracker = HeadingTracker();

  final buf = <_S>[];
  final separations = <double>[];
  final rFwd = <double>[];
  final rLat = <double>[];
  final spectralErr = <double>[];
  final spectralAbs = <double>[];
  final forwardAbs = <double>[];
  final instantErr = <double>[];
  var wins = 0;
  Micros? nextAt;

  for (final e in log.events) {
    if (e is AttitudeEvent) {
      tracker.updateAttitude(e);
      continue;
    }
    if (e is! ImuEvent) continue;
    final attitude = tracker.attitude;
    if (attitude == null) continue;

    // Reference frame is gravity-aligned, so z is vertical and x/y are already
    // horizontal — no gravity vector to subtract first.
    final world = attitude.rotate(e.accel);
    final forward = TravelDirectionEstimator.deviceForwardBearing(attitude);
    if (forward == null) continue;
    buf.add(_S(e.t, world.x, world.y, world.z, forward));

    final cutoff = e.t - (_windowS * 1e6).round();
    while (buf.isNotEmpty && buf.first.t < cutoff) {
      buf.removeAt(0);
    }

    nextAt ??= e.t;
    if (e.t < nextAt) continue;
    if (buf.length < 200) continue;
    if (buf.first.t > cutoff + (0.5 * 1e6).round()) continue;
    nextAt = e.t + (_stepS * 1e6).round();

    final w = _window(buf);
    if (w == null) continue;
    separations.add(w.separation);
    rFwd.add(w.rFwd);
    rLat.add(w.rLat);
    if (w.spectralErr != null) spectralErr.add(w.spectralErr!);
    if (w.instantErr != null) instantErr.add(w.instantErr!);
    if (w.spectral != null) {
      spectralAbs.add(w.spectral!);
      forwardAbs.add(w.forward);
    }
    if (w.separation > 0) wins++;
  }

  if (separations.isEmpty) return null;
  final score = _Score(
      separations.length, wins, _median(rFwd), _median(rLat), separations, spectralErr);
  score.spectralAbs.addAll(spectralAbs);
  score.forwardAbs.addAll(forwardAbs);
  score.instantErr.addAll(instantErr);
  return score;
}

class _W {
  final double rFwd;
  final double rLat;

  /// Spectral travel axis minus the phone's forward axis. On a hand-carried log
  /// the truth is zero, so the axial concentration of this across a walk is the
  /// headline number.
  final double? spectralErr;

  /// The two bearings themselves, for the steadiness comparison.
  final double? spectral;
  final double forward;

  /// Same, against the instantaneous rather than window-averaged forward.
  final double? instantErr;

  _W(this.rFwd, this.rLat, this.spectralErr, this.spectral, this.forward,
      this.instantErr);
  double get separation => _log2(rFwd / rLat);
}

_W? _window(List<_S> buf) {
  final t0 = buf.first.t;
  final ts = [for (final s in buf) (s.t - t0) / 1e6];
  final span = ts.last;
  if (span < _windowS * 0.7) return null;

  // Step frequency from the vertical bounce, which oscillates once per footfall
  // and is the largest signal in the window — a far more reliable clock than
  // either horizontal axis, and independent of both.
  final z = _demean([for (final s in buf) s.z]);
  final fStep = _peak(ts, z, _fMin, _fMax, span);
  if (fStep == null) return null;

  // Phone forward axis, circular-averaged over the window, and the axis 90
  // degrees from it. Both expressed in the reference frame.
  final fwd = circularMean([for (final s in buf) s.forward]);
  if (fwd == null) return null;
  final fx = math.sin(fwd), fy = math.cos(fwd);
  final lx = math.cos(fwd), ly = -math.sin(fwd);

  final along = _demean([for (final s in buf) s.x * fx + s.y * fy]);
  final across = _demean([for (final s in buf) s.x * lx + s.y * ly]);

  final rF = _ratio(ts, along, fStep, span);
  final rL = _ratio(ts, across, fStep, span);
  if (rF == null || rL == null) return null;

  final spectral = _spectralAxis(ts, buf, fStep, span);
  // Also against the *instantaneous* forward at the end of the window, which is
  // what `PdrEngine` actually pairs each sample with. If the two disagree, the
  // difference is arm swing in the reference bearing rather than anything about
  // the travel axis.
  return _W(rF, rL, spectral == null ? null : wrapPi(spectral - fwd), spectral, fwd,
      spectral == null ? null : wrapPi(spectral - buf.last.forward));
}

/// Bearing of the horizontal axis carrying the most energy *at the step
/// frequency*, which is the surge by construction.
///
/// This is the same eigen-problem the covariance fit solves, moved into the
/// frequency domain, and that one change is what removes the 90-degree
/// ambiguity rather than merely testing for it. Projecting onto a direction is
/// linear and the DFT is linear, so the power at `f` along unit direction `u` is
/// `u' M u` with `M` built from the complex coefficients of x and y at `f`
/// alone. Maximising it is an eigenvector, in closed form.
///
/// The covariance fit maximises *total* horizontal variance, which the sway can
/// and does win — that is precisely the coin flip `axisIsLateral` was. Energy at
/// the step frequency is a property only the surge has, so the maximiser cannot
/// land on the sway.
double? _spectralAxis(List<double> ts, List<_S> buf, double f, double span) {
  var xr = 0.0, xi = 0.0, yr = 0.0, yi = 0.0, wsum = 0.0;
  final mx = _mean([for (final s in buf) s.x]);
  final my = _mean([for (final s in buf) s.y]);
  for (var i = 0; i < buf.length; i++) {
    final w = 0.5 - 0.5 * math.cos(2 * math.pi * ts[i] / span);
    final a = 2 * math.pi * f * ts[i];
    final c = math.cos(a), s = math.sin(a);
    final dx = buf[i].x - mx, dy = buf[i].y - my;
    xr += w * dx * c;
    xi -= w * dx * s;
    yr += w * dy * c;
    yi -= w * dy * s;
    wsum += w;
  }
  if (wsum <= 0) return null;

  // M = [[xx, xy], [xy, yy]], real symmetric PSD.
  final xx = xr * xr + xi * xi;
  final yy = yr * yr + yi * yi;
  final xy = xr * yr + xi * yi;
  final trace = xx + yy;
  if (trace <= 1e-18) return null;

  final disc = math.sqrt(math.max(0.0, trace * trace / 4 - (xx * yy - xy * xy)));
  final major = trace / 2 + disc;
  var vx = xy, vy = major - xx;
  if (vx * vx + vy * vy < (major - yy) * (major - yy) + xy * xy) {
    vx = major - yy;
    vy = xy;
  }
  final vn = math.sqrt(vx * vx + vy * vy);
  if (vn < 1e-15) return null;
  return math.atan2(vx / vn, vy / vn);
}

double _mean(List<double> v) =>
    v.isEmpty ? 0 : v.reduce((a, b) => a + b) / v.length;

/// Energy at the step frequency over energy at the stride frequency.
double? _ratio(List<double> ts, List<double> v, double fStep, double span) {
  final step = _power(ts, v, fStep, span);
  final stride = _power(ts, v, fStep / 2, span);
  if (stride <= 1e-12 || step <= 1e-12) return null;
  return step / stride;
}

/// Power at one frequency, by direct evaluation of the DFT sum at exactly that
/// frequency rather than on a bin grid — the sample times are irregular and the
/// frequency of interest is not a bin centre.
///
/// Hann-weighted, because the two frequencies being compared are one octave
/// apart and the surge is much the stronger of the two: without a taper its
/// spectral leakage lands squarely on the stride frequency and would manufacture
/// exactly the sway signature the test is looking for.
double _power(List<double> ts, List<double> v, double f, double span) {
  var re = 0.0, im = 0.0, wsum = 0.0;
  for (var i = 0; i < v.length; i++) {
    final w = 0.5 - 0.5 * math.cos(2 * math.pi * ts[i] / span);
    final a = 2 * math.pi * f * ts[i];
    re += w * v[i] * math.cos(a);
    im -= w * v[i] * math.sin(a);
    wsum += w;
  }
  if (wsum <= 0) return 0;
  return (re * re + im * im) / (wsum * wsum);
}

/// Step frequency from the vertical bounce: the largest peak in the band, pulled
/// down to its fundamental if it turns out to be a harmonic.
///
/// The sub-harmonic check is not a refinement, it inverts the answer when it is
/// needed. Vertical bounce is once per footfall, but its second harmonic is
/// often the *taller* line — `diagnose.dart` reports a 2.90 Hz dominant on
/// `testing-1` against a detector reading 1.76 footfalls/s. Take 2.90 as the
/// step frequency and the test is then run at (2f, f) instead of (f, f/2), so
/// the sway is scored where the surge should be and the discriminator reads
/// backwards. That is exactly the r=0.004 that log first produced.
double? _peak(List<double> ts, List<double> v, double lo, double hi, double span) {
  double? best;
  var bestP = 0.0;
  for (var f = lo; f <= hi; f += 0.01) {
    final p = _power(ts, v, f, span);
    if (p > bestP) {
      bestP = p;
      best = f;
    }
  }
  if (best == null || bestP <= 1e-9) return null;

  // If half the peak still carries real energy, the peak was the harmonic.
  // Walking cannot be slower than [_fMin], so only descend while that holds.
  var f = best;
  while (f / 2 >= _fMin) {
    final sub = _power(ts, v, f / 2, span);
    if (sub < _subHarmonic * _power(ts, v, f, span)) break;
    f = f / 2;
  }
  return f;
}

/// Fraction of the peak's power the half-frequency must carry before the peak is
/// judged to be a harmonic of it. A true second harmonic of walking runs well
/// above this; an unrelated line at half the frequency does not exist in gait.
const _subHarmonic = 0.25;

List<double> _demean(List<double> v) {
  if (v.isEmpty) return v;
  final m = v.reduce((a, b) => a + b) / v.length;
  return [for (final x in v) x - m];
}

double _log2(double x) => x <= 0 ? 0 : math.log(x) / math.ln2;

double _median(List<double> v) {
  if (v.isEmpty) return double.nan;
  final s = List.of(v)..sort();
  return s[s.length ~/ 2];
}

class _S {
  final Micros t;
  final double x;
  final double y;
  final double z;
  final double forward;
  const _S(this.t, this.x, this.y, this.z, this.forward);
}
