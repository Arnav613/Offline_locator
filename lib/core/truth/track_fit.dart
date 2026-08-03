import 'dart:math' as math;

import '../types.dart';

/// The rigid-body relationship between an estimated track and a true one.
///
/// Comparing a dead-reckoned track to GPS coordinate by coordinate is
/// meaningless as it stands, and the reason is structural rather than a matter
/// of tuning: the PDR frame's yaw origin is *arbitrary by construction* (see
/// [Quat]), so the two tracks are related by an unknown rotation before any
/// error is involved at all. Subtracting them directly measures that unknown,
/// not the estimator.
///
/// So the comparison has to solve for the relationship first and read the error
/// off what is left over. Doing that also splits the error usefully in two,
/// because the parameters are separately meaningful:
///
///   * [rotationRad] is the frame offset. It is *not* an error — but its drift
///     over the session is exactly the gyro drift the whole design worries about.
///   * [scale] is the step-length calibration factor. 1.05 means every step was
///     5% longer than the estimator believed, which is a one-constant fix.
///   * whatever remains in [rmsM] after both is the error that is actually the
///     estimator's fault.
class TrackFit {
  /// Counter-clockwise rotation taking the estimated track onto the true one,
  /// radians. Applied by [Vec2.rotated].
  ///
  /// Note the sign convention when comparing this against a *bearing*: bearings
  /// run clockwise from north, so rotating counter-clockwise by this angle
  /// lowers a bearing by it. A heading in the estimator's frame becomes a true
  /// heading by subtracting [rotationRad].
  final double rotationRad;

  /// Ratio of true distance to estimated distance. Fixed at 1 for a rigid fit.
  final double scale;

  final Vec2 translation;

  /// Points the fit was solved from.
  final int n;

  /// Root-mean-square residual after applying the fit, metres. The headline
  /// error number.
  final double rmsM;

  /// Worst single residual, metres.
  final double maxM;

  /// How much of the two tracks' shape the transform actually accounts for, in
  /// [0, 1]. The correlation between them, once both are centred.
  ///
  /// This is the guard against a fit that is arithmetically valid and physically
  /// meaningless. A spread test alone does not catch it: a phone standing still
  /// under a clear sky produces a GNSS cloud several metres across, which passes
  /// any reasonable spread threshold while containing no shape whatsoever. Solve
  /// a rotation from that and you get a confident, uniformly distributed angle —
  /// and one such window dropped into a drift regression drags the slope
  /// anywhere it likes.
  ///
  /// Near 1 means the estimate really is a rotated, scaled copy of the truth.
  /// Near 0 means one of the two is noise.
  final double coherence;

  const TrackFit({
    required this.rotationRad,
    required this.scale,
    required this.translation,
    required this.n,
    required this.rmsM,
    required this.maxM,
    required this.coherence,
  });

  /// Maps a point from the estimated track into the true frame.
  Vec2 apply(Vec2 p) => p.rotated(rotationRad) * scale + translation;

  /// The inverse: a true position expressed in the estimator's own frame.
  ///
  /// This is the direction the on-screen overlay needs. Drawing the estimate in
  /// the true frame instead would mean redrawing the whole trail every time the
  /// fit moved, and would put the walker's own position somewhere other than
  /// where the rest of the app says it is.
  Vec2 unapply(Vec2 p) => (p - translation).rotated(-rotationRad) * (1 / scale);

  /// Residual for one pair, in the true frame: how far the mapped estimate
  /// lands from where it should have.
  Vec2 residual(Vec2 estimate, Vec2 truth) => apply(estimate) - truth;

  /// Solves for the transform that best takes [estimate] onto [truth], in the
  /// least-squares sense. Umeyama's closed form, in two dimensions.
  ///
  /// Returns null when there is nothing to solve: fewer than two pairs, or a
  /// track that never went anywhere. A stationary track admits *every* rotation
  /// equally, and returning an arbitrary one of them as though it were measured
  /// is far worse than admitting the fit is not determined — a phone left on a
  /// table would otherwise report a confident, meaningless frame offset.
  ///
  /// Set [fitScale] false to hold scale at 1. Both are worth having: the rigid
  /// fit says how wrong the track really is, and the scaled fit says how much of
  /// that was step length alone.
  ///
  /// [minCoherence] rejects a fit whose rotation is not actually determined by
  /// the data — see [coherence]. Zero disables the check, which is right for the
  /// whole-session fit, where a poor correlation is a finding rather than a
  /// reason to report nothing.
  static TrackFit? solve(
    List<Vec2> estimate,
    List<Vec2> truth, {
    bool fitScale = true,
    double minSpreadM = 2.0,
    double minCoherence = 0.0,
  }) {
    final n = math.min(estimate.length, truth.length);
    if (n < 2) return null;

    var pxSum = 0.0, pySum = 0.0, qxSum = 0.0, qySum = 0.0;
    for (var i = 0; i < n; i++) {
      pxSum += estimate[i].x;
      pySum += estimate[i].y;
      qxSum += truth[i].x;
      qySum += truth[i].y;
    }
    final pBar = Vec2(pxSum / n, pySum / n);
    final qBar = Vec2(qxSum / n, qySum / n);

    // `a` accumulates the aligned part of the correlation and `b` the
    // perpendicular part; together they are the 2x2 cross-covariance reduced to
    // the only two numbers a rotation can depend on.
    var a = 0.0, b = 0.0;
    var pVar = 0.0, qVar = 0.0;
    for (var i = 0; i < n; i++) {
      final p = estimate[i] - pBar;
      final q = truth[i] - qBar;
      a += p.x * q.x + p.y * q.y;
      b += p.x * q.y - p.y * q.x;
      pVar += p.x * p.x + p.y * p.y;
      qVar += q.x * q.x + q.y * q.y;
    }

    // Both tracks have to have actually moved. The estimate can be degenerate
    // while the truth is not — a step detector that fired on nothing — and that
    // must not be reported as a fit either.
    final spread = minSpreadM * minSpreadM * n;
    if (pVar < spread || qVar < spread) return null;

    final resultant = math.sqrt(a * a + b * b);
    final coherence = (resultant / math.sqrt(pVar * qVar)).clamp(0.0, 1.0);
    if (coherence < minCoherence) return null;

    final rotation = math.atan2(b, a);
    final scale = fitScale ? resultant / pVar : 1.0;
    final translation = qBar - (pBar.rotated(rotation) * scale);

    var sumSq = 0.0;
    var worst = 0.0;
    for (var i = 0; i < n; i++) {
      final r = (estimate[i].rotated(rotation) * scale + translation) - truth[i];
      final d2 = r.x * r.x + r.y * r.y;
      sumSq += d2;
      if (d2 > worst) worst = d2;
    }

    return TrackFit(
      rotationRad: rotation,
      scale: scale,
      translation: translation,
      n: n,
      rmsM: math.sqrt(sumSq / n),
      maxM: math.sqrt(worst),
      coherence: coherence,
    );
  }

  @override
  String toString() => 'TrackFit(n=$n, '
      'rot=${(rotationRad * 180 / math.pi).toStringAsFixed(1)}deg, '
      'scale=${scale.toStringAsFixed(3)}, '
      'rms=${rmsM.toStringAsFixed(2)}m, '
      'r=${coherence.toStringAsFixed(2)})';
}
