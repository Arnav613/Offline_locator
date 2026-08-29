import 'dart:math' as math;

import 'pdr_config.dart';
import 'step_detector.dart';

/// Estimates how far each detected step actually carried the user.
///
/// Uses Weinberg's relation, `L = k * (a_max - a_min)^(1/4)`: a longer stride
/// bounces the body further, and the fourth root of the vertical acceleration
/// swing tracks that well enough for our purposes. It is not precise, but the
/// error is a few percent and largely random, so it partly cancels over a walk —
/// unlike heading error, which compounds.
///
/// `k` absorbs leg length and gait and is therefore person-specific. It is
/// calibrated against GPS during the outdoor walk, before the venue is entered
/// and while distance can still be measured independently.
class StepLengthEstimator {
  final StepLengthConfig config;

  double _k;
  bool _calibrated = false;

  StepLengthEstimator({StepLengthConfig? config})
      : config = config ?? const StepLengthConfig(),
        _k = (config ?? const StepLengthConfig()).weinbergK;

  double get k => _k;
  bool get isCalibrated => _calibrated;

  /// Step length in metres.
  double estimate(Step step) {
    final amplitude = step.amplitude;
    if (amplitude <= 0) return config.defaultStepM;

    final length = _k * math.pow(amplitude, 0.25).toDouble();
    if (!length.isFinite) return config.defaultStepM;

    // Clamped rather than trusted: an over-amplified peak from a knock against a
    // table would otherwise inject metres from a single step.
    return length.clamp(config.minStepM, config.maxStepM);
  }

  /// One-sigma uncertainty on a single step, metres.
  ///
  /// This is the *random* per-step error only. [PdrEngine] sums it in quadrature
  /// across steps, so it grows as the square root of the step count — which is
  /// right for the scatter of a Weinberg estimate about the walker's true mean
  /// stride, and wrong for the thing that currently dominates.
  ///
  /// What is NOT modelled here: an error in the gain itself. That is systematic,
  /// so it grows *linearly* with net displacement and never averages down. It is
  /// charged separately, by [gainSigma], and combined in `PdrEngine.positionSigma`
  /// — a larger number here would have been the wrong fix, because it would have
  /// grown as the root of the step count like scatter does.
  double sigmaFor(double lengthM) {
    // Before calibration the gain is a provisional population figure rather than
    // this user's. Tripled rather than doubled: the 2026-08-01 measurement put
    // the honest band on the uncalibrated gain at roughly +-20%, wider than the
    // doubling assumed when this was written.
    final relative = _calibrated ? config.relativeSigma : config.relativeSigma * 3;
    return lengthM * relative;
  }

  /// One-sigma error on the gain, as a fraction — the *systematic* term.
  ///
  /// Multiply by net displacement, never by distance walked. See
  /// [StepLengthConfig.gainSigma] for why the distinction is the whole point:
  /// a wrong gain scales the trajectory, and a scaled closed loop still closes.
  double get gainSigma =>
      _calibrated ? config.calibratedGainSigma : config.gainSigma;

  /// Solves `k` from a walk of known distance.
  ///
  /// **Nothing in the app calls this.** Its one caller was the outdoor
  /// calibration walk, which was removed as too tedious to be worth asking for;
  /// every session now runs on the population default gain and the wide
  /// [gainSigma] that goes with it. It is kept, tested, and reachable from
  /// `tools/calibrate.dart`, because the measurement it performs is still the
  /// only thing that can settle the gain — a closed loop carries no information
  /// about scale — and the day a distance looks wrong in the field, this is how
  /// it gets checked against a recorded log.
  ///
  /// Takes the GPS-measured distance and every step detected over it. Returns
  /// false and leaves the existing gain alone if the result is implausible,
  /// which is the common case when the GPS fix was poor or the user did not
  /// actually walk.
  bool calibrate({required double knownDistanceM, required List<Step> steps}) {
    if (steps.isEmpty || knownDistanceM <= 0) return false;

    var amplitudeSum = 0.0;
    for (final s in steps) {
      if (s.amplitude > 0) {
        amplitudeSum += math.pow(s.amplitude, 0.25).toDouble();
      }
    }
    if (amplitudeSum <= 0) return false;

    final solved = knownDistanceM / amplitudeSum;

    // Sanity band on the gain itself. A user who stopped halfway, or a GPS track
    // that wandered, produces a value well outside anything anatomically real.
    final impliedMean = solved * (amplitudeSum / steps.length);
    if (impliedMean < config.minStepM || impliedMean > config.maxStepM) {
      return false;
    }

    _k = solved;
    _calibrated = true;
    return true;
  }

  /// Restores a gain calibrated in an earlier session.
  void restore(double k) {
    _k = k;
    _calibrated = true;
  }

  void reset() {
    _k = config.weinbergK;
    _calibrated = false;
  }
}
