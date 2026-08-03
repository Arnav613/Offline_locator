import 'dart:collection';
import 'dart:math' as math;

import '../events.dart';
import '../types.dart';
import 'pdr_config.dart';

/// Which way the user is actually travelling, and how sure we are.
class TravelEstimate {
  /// Bearing of travel in the platform's *reference* frame, radians, using the
  /// project's `atan2(x, y)` convention. Feed it through
  /// `HeadingTracker.localFromReference` to get a local-frame heading.
  final double referenceBearing;

  /// How strongly one horizontal axis dominates, in [0, 1].
  ///
  /// 1 means all horizontal motion lies on a single line — someone crossing a
  /// room. 0 means it is spread evenly in every direction — someone moving on
  /// the spot. This is the same number that decides *whether* the user is
  /// travelling, so direction and travel-or-not come from one computation.
  final double coherence;

  /// Samples the estimate was computed from.
  final int samples;

  /// Skewness of the acceleration projected onto the *reported* axis.
  ///
  /// The physical signal behind the 180-degree choice: heel strike brakes the
  /// body more sharply than push-off accelerates it, so the distribution along
  /// the travel axis is lopsided and the sharp end points backwards. Negative
  /// means the reported axis points forward.
  ///
  /// **Acted on since 2026-08-03**, through a smoothed accumulation rather than
  /// per window — see [TravelDirectionConfig.resolveDirectionFromSkew] for the
  /// measured per-window reliability and why raw signs are unusable. Because the
  /// reported axis is flipped to agree with the verdict, this value is negative
  /// whenever [directionResolved] is true; its *magnitude* is the evidence.
  final double forwardSkew;

  /// Whether the 180-degree choice was made by the skew, rather than inherited
  /// from the seed.
  ///
  /// False early in a walk and wherever the smoothed skew sits inside the dead
  /// band. [MisalignmentEstimator] refuses samples while it is false, because a
  /// directional accumulation fed an unresolved axis is not merely noisy — every
  /// bad sample is a full half-turn out.
  final bool directionResolved;

  /// Step frequency the axis was fitted at, Hz. Recorded because a wrong one
  /// silently inverts the fit — see [TravelDirectionEstimator.stepFrequency].
  final double stepHz;

  /// The phone's own forward bearing, circular-averaged over **exactly the
  /// samples this axis was fitted from**. Null if the phone was edge-on for the
  /// whole window, where the bearing is undefined.
  ///
  /// Carried on the estimate rather than read off the current attitude because
  /// the difference between the two *is* the carry angle, and differencing a
  /// six-second average against a single instant does not measure it.
  ///
  /// MEASURED 2026-08-03, misalignment concentration on hand-carried logs where
  /// the truth is zero:
  ///
  ///     log                    vs window mean      vs instantaneous
  ///     test-1                 +1.1 deg r=0.451    -13.9 deg r=0.092
  ///     100-steps              +2.8 deg r=0.682     +7.5 deg r=0.326
  ///     walking-backwards      +9.4 deg r=0.574    +10.5 deg r=0.422
  ///
  /// A hand-carried phone swings through tens of degrees every stride, so the
  /// instantaneous bearing carries a full stride of arm swing that the averaged
  /// axis does not. It is noise injected purely by the mismatch, and on the
  /// longest hand-carried log it destroyed four fifths of the concentration.
  final double? deviceForwardBearing;

  const TravelEstimate({
    required this.referenceBearing,
    required this.coherence,
    required this.samples,
    required this.stepHz,
    this.forwardSkew = 0,
    this.deviceForwardBearing,
    this.directionResolved = false,
  });

  @override
  String toString() =>
      'TravelEstimate(${(referenceBearing * 180 / math.pi).toStringAsFixed(0)}deg, '
      'coherence=${coherence.toStringAsFixed(2)}, n=$samples)';
}

/// Estimates the axis of travel from horizontal acceleration, independently of
/// how the phone is being carried.
///
/// The rest of the PDR chain took the *device* heading as the direction of
/// travel, which silently assumes the phone points where the user walks. Held
/// sideways that is 90 degrees of error on every single step; in a pocket it is
/// an arbitrary constant offset that changes each time the phone is put away.
///
/// ## The fit is spectral, and that is the whole point
///
/// Walking drives the body on two horizontal axes at two *different*
/// frequencies. The fore-and-aft surge is braked and restored once per footfall,
/// so it oscillates at the step frequency. The side-to-side sway leans toward
/// whichever leg is bearing weight, so it completes one cycle per *stride* —
/// two steps — at half that.
///
/// So the travel axis is defined as **the horizontal direction carrying the most
/// energy at the step frequency**. Projection is linear and the DFT is linear,
/// so the power at frequency `f` along unit direction `u` is `u' M u`, where `M`
/// is built from the complex DFT coefficients of the two horizontal components
/// at `f` alone. Maximising a quadratic form is an eigenvector problem with the
/// same closed form the covariance fit used — it is the identical computation,
/// moved into the frequency domain.
///
/// ## Why this replaced the covariance fit, MEASURED 2026-08-03
///
/// Until now this fitted the principal axis of the horizontal acceleration
/// *covariance*: the most elongated direction, whatever drove it. That axis is
/// sometimes the surge and sometimes the sway, and nothing distinguished them —
/// the notorious `axisIsLateral` coin flip, which was ninety degrees wrong about
/// half the time and was why the correction was never allowed to steer.
///
/// Energy at the step frequency is a property only the surge has, so the
/// maximiser cannot land on the sway. Scored as the angle between the fitted
/// axis and the phone's forward axis over hand-carried logs, where the truth is
/// zero:
///
///     log                          covariance fit        spectral fit
///     normal-walk-back-to-start           —            +14.8 deg  r=0.768
///     100-steps-ends-at-start             —             +2.8 deg  r=0.682
///     100-steps (second run)              —             +6.2 deg  r=0.698
///     exactly-100-steps                   —             +9.5 deg  r=0.640
///     test-1 back-and-forth               —             +1.1 deg  r=0.451
///     20-steps-east                       —             +5.5 deg  r=0.322
///     10-steps-east-and-back              —             +0.6 deg  r=0.317
///     walking-backwards            -76.3 deg r=0.161    +9.4 deg  r=0.574
///     walking-backwards-test-2     -53.2 deg r=0.636    +8.7 deg  r=0.437
///
/// The covariance fit reported carry angles of -87.3, -77.6, +83.7, -79.6
/// degrees against a truth of zero, sign flipping between runs. The spectral fit
/// reports +0.6 to +14.8 with the sign stable. That is the difference between a
/// quantity that cannot be used and one that can.
///
/// Corroborated independently by the energy-ratio form of the same test — R =
/// power(f) / power(f/2) along an axis — which picks the phone's forward axis
/// over its lateral axis on 84-92% of windows of the clean hand-carried logs.
/// Both tests that were tried before this one failed; see
/// [MisalignmentConfig.axisResolved] for why, and do not try them again.
///
/// ## What it is still not
///
///  * **The axis is a line, so it is ambiguous by 180 degrees.** Since
///    2026-08-03 this is resolved from the *skew* along the axis — see
///    [TravelDirectionConfig.resolveDirectionFromSkew] — which is what let
///    [MisalignmentEstimator] stop accumulating axially and start reporting a
///    full-circle carry angle. Continuity with the previous estimate remains
///    underneath it as the frame the skew is accumulated in, and as the fallback
///    before enough evidence has arrived. The frequency argument says nothing
///    about sign: the surge oscillates at the step frequency whichever way the
///    walker is facing, so this is a genuinely separate signal and not a
///    refinement of the fit.
///  * **Not steady enough to drive a per-step bearing.** MEASURED 2026-08-03:
///    the axial concentration of the fitted axis *on its own* is 0.24-0.62
///    across the walking logs against 0.26-0.92 for the phone's forward axis —
///    that is, this axis is the *noisier* of the two window by window, and
///    driving displacement straight off it would be worse than the assumption it
///    replaces. It is consumed by [MisalignmentEstimator], which asks only how
///    far *off* the phone is and averages that over hundreds of steps.
///  * Fitting needs a window of motion, so the estimate lags a turn by roughly
///    half [TravelDirectionConfig.window].
class TravelDirectionEstimator {
  final TravelDirectionConfig config;

  TravelDirectionEstimator({TravelDirectionConfig? config})
      : config = config ?? const TravelDirectionConfig();

  final Queue<_Sample> _samples = Queue();

  /// Last accepted direction as a unit vector in the reference frame, used to
  /// resolve the sign of the next principal axis.
  ///
  /// Deliberately *not* flipped by the skew verdict. It is the frame the skew is
  /// accumulated in, and flipping it would flip the very quantity the verdict is
  /// read from — the sign would then chase itself and oscillate every window.
  Vec2? _lastUnit;

  /// Decaying, coherence-weighted mean of the along-axis skew, in [_lastUnit]'s
  /// frame. See [TravelDirectionConfig.resolveDirectionFromSkew].
  double _skewSum = 0;

  /// The same accumulation taken on |skew|, which is what turns the signed sum
  /// into an agreement rather than merely a magnitude. See [skewAgreement].
  double _skewAbsSum = 0;
  double _skewWeight = 0;
  Micros? _lastSkewDecay;

  /// Whether the continuity frame is currently judged to point backwards.
  bool _reversed = false;
  bool _directionResolved = false;

  Micros _now = 0;
  Micros? _cachedAt;
  TravelEstimate? _cached;

  /// Feeds one IMU sample together with the attitude in force at that moment.
  ///
  /// The reference frame is gravity-aligned, so rotating the raw accelerometer
  /// vector into it puts gravity on z and leaves x and y purely horizontal —
  /// there is no gravity vector to subtract first.
  void update(ImuEvent e, Quat? attitude) {
    if (attitude == null) return;
    final world = attitude.rotate(e.accel);
    if (e.t > _now) _now = e.t;
    // Vertical is kept as well as the two horizontals: it bounces once per
    // footfall, which makes it the step-frequency reference the horizontal fit
    // is evaluated at, and it is independent of both axes being compared.
    //
    // The phone's forward bearing is captured here, per sample, so it can be
    // averaged over the same window as the axis it will be differenced against.
    _samples.addLast(
        _Sample(e.t, world.x, world.y, world.z, deviceForwardBearing(attitude)));
    _trim();
    _cachedAt = null;
  }

  /// Step frequency the last fit used, Hz, or null if none has been made.
  ///
  /// Exposed because getting it wrong does not degrade the answer, it *inverts*
  /// it: fitting at twice the true cadence maximises energy on the axis with a
  /// strong second harmonic, which is the sway. See [_stepFrequency].
  double? get stepFrequency => _stepHz;
  double? _stepHz;

  void _trim() {
    final cutoff = _now - config.window.inMicroseconds;
    while (_samples.isNotEmpty && _samples.first.t < cutoff) {
      _samples.removeFirst();
    }
  }

  /// The current estimate, or null when the horizontal motion has no dominant
  /// axis — which is itself the signal that the user is not going anywhere.
  ///
  /// [deviceForwardBearing] is the reference-frame bearing of the phone's own
  /// forward axis, used only to seed the 180-degree choice on the very first
  /// estimate.
  TravelEstimate? estimate({double? deviceForwardBearing}) {
    if (_cachedAt == _now) return _cached;

    final result = _compute(deviceForwardBearing);
    _cachedAt = _now;
    _cached = result;
    return result;
  }

  TravelEstimate? _compute(double? deviceForwardBearing) {
    final n = _samples.length;
    if (n < config.minSamples) return null;

    // Elapsed seconds from the head of the buffer. Real timestamps rather than a
    // sample index because delivery jitters and drops samples, and a DFT
    // evaluated on an assumed uniform grid smears in proportion to that jitter.
    final t0 = _samples.first.t;
    final span = (_now - t0) / kMicrosPerSecond;
    if (span < config.window.inMicroseconds / kMicrosPerSecond * _minSpanFraction) {
      return null;
    }

    var sx = 0.0, sy = 0.0, sz = 0.0;
    for (final s in _samples) {
      sx += s.x;
      sy += s.y;
      sz += s.z;
    }
    final mx = sx / n, my = sy / n, mz = sz / n;

    // Means are removed rather than assumed zero because a small attitude error
    // leaves a slice of gravity leaking into the horizontal plane as a DC
    // offset, and at f=0 that offset would dominate everything.
    final fStep = _stepFrequency(t0, span, mz);
    if (fStep == null) return null;
    _stepHz = fStep;

    // Complex DFT of the two horizontal components at the step frequency.
    //
    // Hann-weighted. The surge is much the stronger of the two components and
    // the sway sits one octave below it, so an unwindowed transform leaks the
    // surge straight onto the sway's frequency — which is the one contamination
    // that could recreate the ambiguity this fit exists to remove.
    var xr = 0.0, xi = 0.0, yr = 0.0, yi = 0.0, wsum = 0.0;
    for (final s in _samples) {
      final ts = (s.t - t0) / kMicrosPerSecond;
      final w = 0.5 - 0.5 * math.cos(2 * math.pi * ts / span);
      final a = 2 * math.pi * fStep * ts;
      final c = math.cos(a), sn = math.sin(a);
      final dx = s.x - mx, dy = s.y - my;
      xr += w * dx * c;
      xi -= w * dx * sn;
      yr += w * dy * c;
      yi -= w * dy * sn;
      wsum += w;
    }
    if (wsum <= 0) return null;

    // M = [[xx, xy], [xy, yy]] — real, symmetric, positive semi-definite. Power
    // at the step frequency along unit direction u is u'Mu, so the direction of
    // travel is the eigenvector of the larger eigenvalue.
    final xx = (xr * xr + xi * xi) / (wsum * wsum);
    final yy = (yr * yr + yi * yi) / (wsum * wsum);
    final xy = (xr * yr + xi * yi) / (wsum * wsum);

    final trace = xx + yy;
    if (trace <= 1e-12) return null;
    final disc = math.sqrt(math.max(0.0, trace * trace / 4 - (xx * yy - xy * xy)));
    final major = trace / 2 + disc;
    final minor = trace / 2 - disc;

    // How strongly the step-frequency energy prefers one direction. Same
    // normalised eigenvalue gap the covariance fit reported, so it remains a
    // number in [0, 1] — but it now measures directionality of the *surge*
    // rather than elongation of the whole horizontal blob.
    final coherence =
        major <= 1e-15 ? 0.0 : ((major - minor) / (major + minor)).clamp(0.0, 1.0);
    if (coherence < config.minCoherence) return null;

    // Eigenvector for the major eigenvalue. Two algebraically equivalent forms;
    // pick whichever has the larger magnitude so a near-axis-aligned M does not
    // divide the answer out of existence.
    var vx = xy;
    var vy = major - xx;
    if (vx * vx + vy * vy < (major - yy) * (major - yy) + xy * xy) {
      vx = major - yy;
      vy = xy;
    }
    final vn = math.sqrt(vx * vx + vy * vy);
    if (vn < 1e-15) return null;
    vx /= vn;
    vy /= vn;

    // Resolve the 180-degree ambiguity. The spectral fit does not help here —
    // the surge oscillates at the step frequency whichever way the walker faces.
    final prior = _lastUnit;
    if (prior != null) {
      if (vx * prior.x + vy * prior.y < 0) {
        vx = -vx;
        vy = -vy;
      }
    } else if (deviceForwardBearing != null) {
      // Seed: assume the user is not walking backwards relative to the phone.
      final fx = math.sin(deviceForwardBearing);
      final fy = math.cos(deviceForwardBearing);
      if (vx * fx + vy * fy < 0) {
        vx = -vx;
        vy = -vy;
      }
    }
    _lastUnit = Vec2(vx, vy);

    // Which end of the line the walker is actually facing. Measured in the
    // continuity frame just fixed above, smoothed, and only then applied — so
    // the axis reported to the rest of the pipeline is a direction rather than a
    // line, and a U-turn is followed instead of being propagated through.
    final skew = _skewAlong(vx, vy, mx, my);
    _accumulateSkew(skew, coherence);
    final flip = _updateDirection() ? -1.0 : 1.0;

    return TravelEstimate(
      referenceBearing: math.atan2(vx * flip, vy * flip),
      coherence: coherence,
      samples: n,
      stepHz: fStep,
      forwardSkew: skew * flip,
      deviceForwardBearing: _windowForwardBearing(),
      directionResolved: _directionResolved,
    );
  }

  /// Folds one window's skew into the decaying weighted mean.
  ///
  /// Weighted by coherence for the same reason [MisalignmentEstimator] is: a
  /// window where the axis itself was marginal has a skew measured along a
  /// marginal axis, and it should not outvote a clean one merely by arriving.
  void _accumulateSkew(double skew, double weight) {
    if (!skew.isFinite || weight <= 0) return;
    final halfLife = config.skewHalfLife.inMicroseconds;
    final last = _lastSkewDecay;
    _lastSkewDecay = _now;
    if (last != null && halfLife > 0) {
      final dt = _now - last;
      if (dt > 0) {
        final factor = math.pow(0.5, dt / halfLife).toDouble();
        _skewSum *= factor;
        _skewAbsSum *= factor;
        _skewWeight *= factor;
      }
    }
    _skewSum += skew * weight;
    _skewAbsSum += skew.abs() * weight;
    _skewWeight += weight;
  }

  /// Smoothed skew, or null before anything has been accumulated. Negative means
  /// the continuity frame points the way the walker is going.
  double? get smoothedSkew => _skewWeight <= 0 ? null : _skewSum / _skewWeight;

  /// How consistently the recent windows agreed on a *sign*, in [0, 1].
  ///
  /// `|sum(w·s)| / sum(w·|s|)`: 1 when every window leaned the same way, 0 when
  /// they cancelled exactly. The same idea as `CircularAccumulator.concentration`
  /// and used for the same reason — a mean is only worth acting on once the
  /// samples behind it agree.
  ///
  /// This is the gate that matters, and a dead band on the mean is not a
  /// substitute for it. MEASURED 2026-08-03 on `testing-1`, a walk up and down
  /// the same stretch where the skew is 56% positive — near enough a coin flip:
  /// the mean drifts far enough from zero to clear any dead band worth having,
  /// so the axis resolves, is wrong about half the time, and feeds the carry
  /// angle samples half a turn out. Sweeping the dead band from 0.15 to 0.60
  /// left the reported carry at 38-60 degrees against a truth of zero at every
  /// value. Agreement separates that walk from the clean ones; magnitude does not.
  double get skewAgreement =>
      _skewAbsSum <= 0 ? 0 : (_skewSum.abs() / _skewAbsSum).clamp(0.0, 1.0);

  /// Re-reads the verdict, and returns whether the continuity frame is reversed.
  ///
  /// Three conditions, and the estimate stays unresolved — so the carry angle
  /// receives nothing at all — until every one holds. That is the safe direction
  /// to fail in: refusing costs a correction that would not have been applied
  /// before this existed, while a wrong answer here is half a turn.
  ///
  /// Hysteretic on the verdict itself: once resolved, the sign changes only
  /// outside the dead band, so a walk sitting near the crossing keeps the answer
  /// it last had rather than flapping every window.
  bool _updateDirection() {
    if (!config.resolveDirectionFromSkew) return false;
    final mean = smoothedSkew;
    if (mean == null || _skewWeight < config.minSkewWeight) return _reversed;
    if (skewAgreement < config.minSkewAgreement) {
      // Lost the thread — the walker has turned, or this gait carries no usable
      // asymmetry. Either way the previous verdict is no longer evidence.
      _directionResolved = false;
      return _reversed;
    }
    if (mean.abs() < config.skewCommitThreshold) return _reversed;
    _reversed = mean > 0;
    _directionResolved = true;
    return _reversed;
  }

  /// Whether the 180-degree choice is currently being made by the skew rather
  /// than inherited from the seed.
  bool get directionResolved => _directionResolved;

  /// Circular mean of the phone's forward bearing over the fitted window.
  ///
  /// Directional, not axial: unlike the travel axis this quantity has a genuine
  /// sign — the top of the phone points somewhere definite — and averaging it
  /// axially would fold a phone held one way onto one held backwards.
  double? _windowForwardBearing() {
    final acc = CircularAccumulator();
    for (final s in _samples) {
      final f = s.forward;
      if (f != null) acc.add(f);
    }
    return acc.mean;
  }

  /// Step frequency, from the vertical bounce, which rises and falls once per
  /// footfall and is the largest single line in the spectrum.
  ///
  /// Taken from the vertical rather than from the step detector's cadence on
  /// purpose: it is measured over exactly the window being fitted, it needs no
  /// plumbing, and it is independent of the two axes the fit is choosing
  /// between, so it cannot bias that choice.
  ///
  /// **The sub-harmonic descent is not a refinement — without it the fit
  /// inverts.** The second harmonic of the bounce is often the taller line;
  /// `diagnose.dart` reports a 2.90 Hz dominant on `testing-1` against a
  /// detector reading 1.76 footfalls/s. Fit at 2.90 and the maximiser is being
  /// asked for the axis with the most energy at *twice* the cadence, which the
  /// sway — oscillating at half the cadence, and so with a harmonic exactly
  /// there — can win. MEASURED 2026-08-03 on `10-steps-east-and-back`: adding
  /// this descent moved the reported carry angle from 25.9 to 0.6 degrees
  /// against a truth of zero, and its concentration from r=0.250 to r=0.317.
  double? _stepFrequency(Micros t0, double span, double mz) {
    // Coarse scan is enough: the fit only needs the right line, and the eventual
    // eigenvector moves negligibly for a fraction of a bin. Every fourth sample,
    // because locating a peak near 2 Hz does not need a 125 Hz record.
    final ts = <double>[];
    final vz = <double>[];
    var i = 0;
    for (final s in _samples) {
      if (i++ % _peakDecimation != 0) continue;
      ts.add((s.t - t0) / kMicrosPerSecond);
      vz.add(s.z - mz);
    }
    if (vz.length < 16) return null;

    double? best;
    var bestP = 0.0;
    for (var f = _fMinHz; f <= _fMaxHz; f += _fScanHz) {
      final p = _power(ts, vz, f, span);
      if (p > bestP) {
        bestP = p;
        best = f;
      }
    }
    if (best == null || bestP <= 1e-12) return null;

    var f = best;
    while (f / 2 >= _fMinHz) {
      final sub = _power(ts, vz, f / 2, span);
      if (sub < _subHarmonicFraction * _power(ts, vz, f, span)) break;
      f = f / 2;
    }
    return f;
  }

  /// Hann-weighted power of a signal at one frequency, by direct evaluation of
  /// the DFT sum at exactly that frequency rather than on a bin grid — the
  /// sample times are irregular and the frequency of interest is not a bin
  /// centre.
  static double _power(List<double> ts, List<double> v, double f, double span) {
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

  /// Third standardised moment of the samples projected onto the fitted axis.
  ///
  /// Zero for a symmetric oscillation. See [TravelEstimate.forwardSkew] for why
  /// this is recorded and why nothing uses it.
  double _skewAlong(double vx, double vy, double mx, double my) {
    var m2 = 0.0;
    var m3 = 0.0;
    for (final s in _samples) {
      final p = (s.x - mx) * vx + (s.y - my) * vy;
      m2 += p * p;
      m3 += p * p * p;
    }
    final n = _samples.length;
    if (n == 0) return 0;
    m2 /= n;
    m3 /= n;
    if (m2 <= 1e-12) return 0;
    return m3 / math.pow(m2, 1.5);
  }

  /// Reference-frame bearing of the phone's forward axis.
  ///
  /// Used only as the seed for the 180-degree choice. Body +y is the top edge of
  /// the phone; when that is close to vertical its horizontal projection is
  /// meaningless, so body +x is used instead, which sits 90 degrees clockwise
  /// from +y when seen from above.
  static double? deviceForwardBearing(Quat attitude) {
    final fy = attitude.rotate(const Vec3(0, 1, 0));
    if (fy.x * fy.x + fy.y * fy.y > 0.04) {
      return math.atan2(fy.x, fy.y);
    }
    final fx = attitude.rotate(const Vec3(1, 0, 0));
    if (fx.x * fx.x + fx.y * fx.y > 0.04) {
      return wrapPi(math.atan2(fx.x, fx.y) - math.pi / 2);
    }
    return null;
  }

  void reset() {
    _samples.clear();
    _lastUnit = null;
    _skewSum = 0;
    _skewAbsSum = 0;
    _skewWeight = 0;
    _lastSkewDecay = null;
    _reversed = false;
    _directionResolved = false;
    _now = 0;
    _cachedAt = null;
    _cached = null;
    _stepHz = null;
  }
}

class _Sample {
  final Micros t;
  final double x;
  final double y;
  final double z;

  /// Phone forward bearing at this instant, or null where the phone was too
  /// close to edge-on for its horizontal projection to mean anything.
  final double? forward;

  const _Sample(this.t, this.x, this.y, this.z, this.forward);
}

/// Band the step frequency is sought in, Hz.
///
/// MEASURED 2026-08-02 across sixteen logs: the detector reports 1.60-2.08 Hz
/// during sustained walking and the vertical spectrum agrees at 1.65-1.80 Hz.
/// The floor sits below the slowest of those with margin for a first step out of
/// a standing stop; the ceiling clears the fastest and stops the scan settling
/// on sensor noise.
const double _fMinHz = 1.1;
const double _fMaxHz = 3.2;

/// Scan resolution, Hz. A 6 s window resolves 0.17 Hz, so anything finer than
/// this is reading structure the transform does not have.
const double _fScanHz = 0.02;

/// Every Nth sample is used when locating the vertical peak. At 125 Hz this
/// still leaves 31 Hz of bandwidth against a 3.2 Hz search ceiling, and it is
/// the difference between a fit that is free on a phone and one that is not —
/// the scan is by far the most expensive thing in this file.
const int _peakDecimation = 4;

/// Fraction of the peak's power that half the peak frequency must carry before
/// the peak is judged to be a harmonic of it. A true second harmonic of the
/// walking bounce runs well above this; nothing else in gait sits at half the
/// step frequency, so there is no competing line to trip it.
const double _subHarmonicFraction = 0.25;

/// How much of [TravelDirectionConfig.window] must actually be present before a
/// fit is attempted. Separating the surge from a sway one octave below it needs
/// most of the window; a part-filled buffer resolves the two into one line.
const double _minSpanFraction = 0.7;
