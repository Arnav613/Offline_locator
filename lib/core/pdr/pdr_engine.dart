import 'dart:math' as math;

import '../events.dart';
import '../model.dart';
import '../types.dart';
import 'heading_tracker.dart';
import 'misalignment.dart';
import 'motion_classifier.dart';
import 'pdr_config.dart';
import 'step_detector.dart';
import 'step_impulse.dart';
import 'step_length.dart';
import 'travel_direction.dart';

/// A step that was accepted as actually carrying the user somewhere.
class Displacement {
  final Micros t;
  final Vec2 delta;
  final double lengthM;
  final double headingRad;
  final double lengthSigma;
  final double headingSigma;

  /// Isotropic positional variance this step adds, m^2.
  ///
  /// Carried on the step rather than recomputed by whoever wants it, because the
  /// relative filter needs exactly the number the dead-reckoner charged itself —
  /// including the term for the portion of a partly-believed step that was
  /// withheld, which is not recoverable from the fields above. Two copies of
  /// this expression would agree today and quietly disagree the first time the
  /// PDR error model was tuned.
  final double varianceM2;

  const Displacement({
    required this.t,
    required this.delta,
    required this.lengthM,
    required this.headingRad,
    required this.lengthSigma,
    required this.headingSigma,
    required this.varianceM2,
  });

  /// One-sigma this step adds to position, metres.
  double get sigmaM => math.sqrt(varianceM2);
}

/// Dead reckoning for one phone.
///
/// Composes the four stages: detect footfalls, decide whether they are carrying
/// the user anywhere, work out how far each one went, and point it in a
/// direction. Position is the running sum.
///
/// Position is accumulated by summing discrete bounded step vectors rather than
/// by integrating acceleration. Double integration is the obvious approach and
/// it does not work at all with phone-grade sensors: a 0.05 m/s^2 bias, which is
/// typical and which wanders, becomes roughly 22 m of error in 30 seconds and
/// grows with the square of time. Summing steps makes the error grow with
/// distance walked instead, which is survivable between rendezvous.
class PdrEngine {
  final PdrConfig config;

  late final StepDetector _detector;
  late final MotionClassifier _classifier;
  late final HeadingTracker _heading;
  late final StepLengthEstimator _stepLength;
  late final TravelDirectionEstimator _travel;
  late final MisalignmentEstimator _misalignment;
  late final StepImpulseDirection _impulse;

  TravelEstimate? _lastTravel;
  ImpulseEstimate? _lastImpulse;

  /// Position at the start of the current carry, and displacement accumulated
  /// since, summed along *device* heading with no carry correction applied.
  ///
  /// Split this way so the correction can be applied retroactively. The carry
  /// offset is a constant that takes a few hundred steps to learn, and it was
  /// just as true during those steps as after them — so rotating the whole
  /// segment when it lands is not a fudge, it is the correction arriving late.
  ///
  /// Measured on the synthetic L-path at a 45-degree carry: applied forwards
  /// only, the estimate converges 54% of the way through and final bearing error
  /// falls 45.1 to 36.9 degrees. Applied to the segment, it falls to under a
  /// degree. Keeping the raw sum rather than rotating in place each step also
  /// means the rotation is applied exactly once however often the estimate is
  /// refined, instead of compounding rounding on every footfall.
  Vec2 _segmentStart = Vec2.zero;
  Vec2 _rawSegment = Vec2.zero;

  int _stepCount = 0;
  int _displacingSteps = 0;

  /// Accumulated positional variance from *random* per-step error, m^2,
  /// isotropic. The systematic scale term is not in here — see [positionSigma].
  double _positionVariance = 0;

  /// Where position was last known, which is what net displacement — and so the
  /// scale error — is measured from.
  Vec2 _origin = Vec2.zero;

  final List<Step> _calibrationSteps = [];
  bool _collectingCalibration = false;

  PdrEngine({
    PdrConfig? config,
    double expectedFieldUt = 48.0,
    double fieldToleranceUt = 8.0,
    Duration fieldStabilityWindow = const Duration(seconds: 1),
  }) : config = config ?? const PdrConfig() {
    _detector = StepDetector(config: this.config.stepDetector);
    _classifier = MotionClassifier(config: this.config.motion);
    _heading = HeadingTracker(
      config: this.config.heading,
      expectedFieldUt: expectedFieldUt,
      fieldToleranceUt: fieldToleranceUt,
      stabilityWindow: fieldStabilityWindow,
    );
    _stepLength = StepLengthEstimator(config: this.config.stepLength);
    _travel = TravelDirectionEstimator(config: this.config.travel);
    _misalignment = MisalignmentEstimator(config: this.config.misalignment);
    _impulse = StepImpulseDirection(config: this.config.stepImpulse);
  }

  /// Current position: the segment start plus the raw displacement since,
  /// rotated by whatever carry offset is currently believed.
  ///
  /// [Vec2.rotated] turns counter-clockwise while bearings run clockwise, so
  /// increasing a bearing by `d` is `rotated(-d)`.
  Vec2 get position =>
      _segmentStart + _rawSegment.rotated(-_appliedMisalignment);

  /// Whether the correction is allowed to touch position at all.
  ///
  /// Two flags, not one, and deliberately so. [MisalignmentConfig.enabled] is
  /// the operator's switch; [MisalignmentConfig.axisResolved] asserts that
  /// something has established which of the two fitted axes is the direction of
  /// travel. Both are true since 2026-08-03 — the spectral fit answered the
  /// second — but the pairing stays, because the failure it guards against is
  /// steering real walks a quarter turn wrong while reporting high confidence,
  /// and that is worth a flag that has to be argued away rather than merely
  /// flipped.
  ///
  /// Note this is separate from *which way along* the axis, which is gated
  /// per-sample inside [MisalignmentEstimator] on
  /// [TravelDirectionConfig.resolveDirectionFromSkew].
  bool get _mayApplyMisalignment =>
      config.misalignment.enabled && config.misalignment.axisResolved;

  /// The carry offset actually in force, which is zero unless the correction is
  /// permitted and settled.
  double get _appliedMisalignment {
    if (!_mayApplyMisalignment) return 0;
    if (!_misalignment.isConfident) return 0;
    return _misalignment.offset ?? 0;
  }

  int get stepCount => _stepCount;

  /// Direction of travel at the most recent step, exposed for the debug screen
  /// and for tuning. Null when the horizontal motion had no dominant axis.
  TravelEstimate? get lastTravel => _lastTravel;

  /// Whether the travel axis has a direction and not merely a line — that is,
  /// whether the along-axis skew has settled far enough from zero to say which
  /// way along it the user is walking.
  bool get travelDirectionResolved => _travel.directionResolved;

  /// The smoothed skew that decision rests on. Negative once resolved.
  double? get travelSkew => _travel.smoothedSkew;

  /// How consistently recent windows agreed on a direction, in [0, 1]. This is
  /// the gate, not the skew's size — see [TravelDirectionConfig.minSkewAgreement].
  double get travelSkewAgreement => _travel.skewAgreement;

  /// Steps that were judged to be carrying the user somewhere. The gap between
  /// this and [stepCount] is almost entirely dancing.
  int get displacingSteps => _displacingSteps;

  /// Carry offset: how far the phone is rotated from the direction of travel,
  /// radians, or null while unknown. Reported whether or not it is being acted
  /// on, so a recording can be scored against it before it is switched on.
  double? get misalignmentOffset => _misalignment.offset;
  double get misalignmentConfidence => _misalignment.confidence;
  int get misalignmentSampleCount => _misalignment.sampleCount;
  bool get misalignmentConverged => _misalignment.isConfident;

  /// Whether the offset currently steering displacement came from the
  /// single-step seed rather than from the converged spectral estimate.
  ///
  /// Worth surfacing rather than hiding behind [misalignmentConverged], because
  /// the two are not the same claim: a seed answer is steering on as few as two
  /// footfalls, and a replay that cannot tell them apart cannot attribute a
  /// bearing error to either.
  bool get misalignmentFast => _misalignment.usingFastLane;
  double get misalignmentFastConfidence => _misalignment.fastConfidence;
  int get misalignmentFastSampleCount => _misalignment.fastSampleCount;

  /// Travel direction implied by the most recent footfall's braking impulse, for
  /// the debug screen and for scoring the seed against the converged estimate.
  ImpulseEstimate? get lastImpulse => _lastImpulse;

  /// Coherent samples discarded because the sway and surge axes were too close
  /// in size to tell apart. Read alongside [misalignmentSampleCount]: a session
  /// where this dominates is one where the principal-axis method has nothing to
  /// say about the carry, which is a different diagnosis from slow convergence.
  int get misalignmentAmbiguousSamples => _misalignment.ambiguousSamples;

  /// How many times the phone is judged to have been moved to a new carry, and
  /// why the last one fired.
  int get carryChanges => _misalignment.carryChanges;
  CarryChangeReason? get lastCarryChangeReason =>
      _misalignment.lastCarryChangeReason;

  /// Whether the carry offset is actually steering displacement right now, as
  /// opposed to merely being measured.
  bool get misalignmentActive =>
      _mayApplyMisalignment && _misalignment.isConfident;

  MotionState get motionState => _classifier.state;
  MotionFeatures? get motionFeatures => _classifier.features;
  double? get heading => _heading.heading;
  double get headingSigma => _heading.sigma;
  bool get headingConfident => _heading.isConfident;
  bool get headingAligned => _heading.isAligned;

  /// Adopts the phone's current facing as the session's local north. Returns
  /// false if there is no attitude yet, so the caller can report the failure
  /// rather than let the user believe an alignment happened.
  bool alignHeading(Micros t) => _heading.alignToSharedNorth(t);

  double? get magAcceptRate => _heading.acceptRate;
  MagGateResult get lastMagGate => _heading.lastGateResult;
  double get stepLengthK => _stepLength.k;
  bool get stepLengthCalibrated => _stepLength.isCalibrated;

  /// One-sigma positional uncertainty, metres.
  ///
  /// Two error sources with genuinely different shapes, added in quadrature
  /// because they are independent:
  ///
  ///   * **Scatter** — this step was a bit long, the next a bit short, and the
  ///     heading was a degree off. Accumulates per step and grows as the root of
  ///     the step count, which is [_positionVariance].
  ///   * **Scale** — the Weinberg gain is one unknown multiplying every step in
  ///     the session. It never averages down, and because it scales the whole
  ///     trajectory it moves the endpoint in proportion to **net displacement**,
  ///     not to distance walked.
  ///
  /// The second was missing until 2026-08-02 and mattered more than the first.
  /// Measured on the two-phone synthetic: the phone that walked an open path
  /// ended 38.7 m from truth over 241 m of net displacement, essentially all of
  /// it scale, while the phone that walked a closed loop over the same 560 m
  /// ended 1.1 m out. A model built only on per-step scatter reports those two
  /// as equally uncertain, which is wrong about both.
  ///
  /// Multiplying by net displacement rather than distance walked is what makes
  /// the closed-loop case come out right: a scaled loop still closes.
  double get positionSigma {
    final scale = _stepLength.gainSigma * (position - _origin).norm;
    return math.sqrt(_positionVariance + scale * scale);
  }

  /// Feeds an IMU sample. Returns a [Displacement] on the sample where a step is
  /// both detected and accepted as travel, otherwise null.
  Displacement? handleImu(ImuEvent e) {
    final step = _detector.update(e);
    _classifier.updateAccel(accelStd: _detector.accelStdDev, t: e.t);
    _travel.update(e, _heading.attitude);
    _impulse.update(e, _heading.attitude);

    if (step == null) return null;

    _stepCount++;
    if (_collectingCalibration) _calibrationSteps.add(step);

    // The direction the phone points is used as the direction of travel, which
    // is only true while it is carried facing forward.
    //
    // [TravelDirectionEstimator]'s own per-step bearing does *not* drive
    // position, because on the 2026-08-01 walk it measured worse. That walk was
    // six laps of a rectangular building, so a correct bearing series must
    // cluster on four bearings ninety degrees apart; scoring the four-fold
    // circular concentration gave 0.487 for the device heading and 0.062 for the
    // fitted travel axis, and closed-loop error went 17.5 m to 137.5 m.
    //
    // What consumes it instead is [MisalignmentEstimator], which asks the
    // narrower question of how far *off* the phone is and averages that over
    // hundreds of steps rather than believing any single one. See that class for
    // why the distinction is what makes the signal usable.
    final attitude = _heading.attitude;
    final deviceForward = attitude == null
        ? null
        : TravelDirectionEstimator.deviceForwardBearing(attitude);
    _lastTravel = _travel.estimate(deviceForwardBearing: deviceForward);

    // The same question asked of this one footfall alone. Answers from the first
    // step instead of the fortieth, and worse when it does; see
    // [StepImpulseDirection] for why the two are kept as separate estimates
    // rather than blended into one.
    _lastImpulse = _impulse.onStep(step);

    final headingAtStep = _heading.heading;
    _classifier.addStep(step, heading: headingAtStep);

    // Classification is deliberately re-read *after* adding the step, so the
    // decision includes the step being judged.
    final motion = _classifier.state;

    // The carry angle is *relative to the direction of travel*, so a footfall
    // that went nowhere has no opinion about it — there is no direction for the
    // phone to be offset from. Feeding those steps in anyway was harmless while
    // the accumulation was axial, and stopped being harmless when it went
    // directional: MEASURED 2026-08-03 on the synthetic closed loop, whose
    // middle two minutes are dancing, seed 99 fired a spurious statistical carry
    // change inside the dance. That split the segment, so the two halves of the
    // loop were rotated by different offsets, and a figure that is invariant
    // under rotation stopped being invariant — closure went 3.25 m to 7.43 m.
    //
    // Note this is a different gate from coherence. A dance window can be
    // perfectly coherent; it just is not travel.
    if (motion.contributesDisplacement) {
      // A carry change ends the segment: everything up to here was accumulated
      // under the old offset and keeps it, and the new carry starts from the
      // position that produced. Freezing it before the estimator resets is what
      // stops the old walk being retroactively rotated by the *new* carry angle.
      final changesBefore = _misalignment.carryChanges;
      final positionBefore = position;
      _misalignment.addStep(
        travel: _lastTravel,
        deviceForwardBearing: deviceForward,
        t: step.t,
      );
      // Inside the same gate, and for the same reason. A dance window is often
      // perfectly coherent and still is not travel — feeding one in is what fired
      // a spurious carry change on seed 99 and pushed closure from 3.25 m to
      // 7.43 m. The seed lane is if anything more exposed to that than the long
      // one, because it can steer on two samples.
      _misalignment.addImpulse(
        impulse: _lastImpulse,
        deviceForwardBearing: deviceForward,
        t: step.t,
      );
      if (_misalignment.carryChanges != changesBefore) {
        _closeSegment(positionBefore);
      }
    }

    if (!motion.contributesDisplacement) return null;

    // Without a heading there is no direction to move in. Counting the step as
    // travel anyway — in some arbitrary direction — would be worse than
    // dropping it, because it corrupts position rather than merely omitting it.
    if (headingAtStep == null) return null;

    // Scaled by confidence rather than gated on it. A step we are 40% sure
    // carried the user contributes 40% of its length, which is the expected
    // displacement if it either happened in full or not at all.
    final confidence = _classifier.travelConfidence;
    if (confidence <= 0) return null;

    final fullLength = _stepLength.estimate(step);
    final length = fullLength * confidence;
    final lengthSigma = _stepLength.sigmaFor(length);

    // Device heading and travel heading are deliberately different quantities.
    // Only displacement is steered by the correction; [heading] stays the
    // direction the phone is pointing, because that is what orients the arrow on
    // screen relative to how the user is holding it, and it is what the peer is
    // told. Folding the correction into [heading] would rotate the display by
    // however the phone happens to be sitting in a pocket.
    final travelHeading = travelHeadingAt(headingAtStep);
    final headingSigma = math.max(_heading.sigma, _misalignmentSigma);

    // Accumulated along the *device* heading. The carry offset is applied by
    // [position], to the whole segment at once, so that learning it late still
    // corrects the part of the walk that happened before it was known.
    _rawSegment =
        _rawSegment + Vec2(math.sin(headingAtStep), math.cos(headingAtStep)) * length;
    _displacingSteps++;

    final delta = Vec2(math.sin(travelHeading), math.cos(travelHeading)) * length;

    // Along-track error comes from step length, cross-track from heading. Both
    // accumulate; the heading term dominates once sigma exceeds a few degrees,
    // which is exactly why bounding heading drift matters more than step length.
    final crossTrack = headingSigma.isFinite ? length * headingSigma : length;
    // A partially believed step is also a partially *unknown* step: the portion
    // that was withheld is displacement that may or may not have happened, so it
    // is charged to the variance rather than quietly dropped.
    final withheld = fullLength - length;
    final variance =
        lengthSigma * lengthSigma + crossTrack * crossTrack + withheld * withheld;
    _positionVariance += variance;

    return Displacement(
      t: step.t,
      delta: delta,
      lengthM: length,
      headingRad: travelHeading,
      lengthSigma: lengthSigma,
      headingSigma: headingSigma,
      varianceM2: variance,
    );
  }

  /// Freezes the walk so far at [at] and starts a fresh segment, so that a later
  /// offset rotates only the walk it actually describes.
  ///
  /// [at] must be sampled *before* the estimator resets, otherwise the old
  /// segment is frozen using the new carry's offset — which is zero immediately
  /// after a reset, silently discarding the correction already earned.
  void _closeSegment(Vec2 at) {
    _segmentStart = at;
    _rawSegment = Vec2.zero;
  }

  /// Direction of travel implied by a device heading, once the carry offset is
  /// applied. Equal to [deviceHeading] whenever the correction is disabled or
  /// has not converged, which is what makes enabling it a no-op until it has
  /// something to say.
  ///
  /// The sign is fixed by measurement rather than derivation — see
  /// [MisalignmentEstimator.offset].
  double travelHeadingAt(double deviceHeading) {
    if (!_mayApplyMisalignment) return deviceHeading;
    final offset = _misalignment.isConfident ? _misalignment.offset : null;
    if (offset == null) return deviceHeading;
    return wrapPi(deviceHeading + offset);
  }

  /// Extra heading uncertainty charged while the carry offset is unknown.
  ///
  /// Only applies when the correction is switched on: with it off, the estimator
  /// is an observer and must not inflate anyone's uncertainty.
  double get _misalignmentSigma {
    if (!_mayApplyMisalignment) return 0;
    return _misalignment.unconvergedSigma ?? 0;
  }

  void handleAttitude(AttitudeEvent e) {
    _heading.updateAttitude(e);
    _misalignment.updateAttitude(e.attitude, e.t);
  }

  MagGateResult handleMagnetometer(MagEvent e) => _heading.updateMagnetometer(e);

  void handleBarometer(BaroEvent e) =>
      _classifier.updatePressure(pressurePa: e.pressurePa, t: e.t);

  // --- Calibration ----------------------------------------------------------

  /// Starts collecting steps for step-length calibration. Called at the
  /// beginning of the outdoor walk.
  void beginCalibration() {
    _collectingCalibration = true;
    _calibrationSteps.clear();
  }

  /// Ends calibration, solving the step-length gain against a GPS-measured
  /// distance. Returns whether the solved value was plausible enough to adopt.
  bool endCalibration({required double knownDistanceM}) {
    _collectingCalibration = false;
    final ok = _stepLength.calibrate(
      knownDistanceM: knownDistanceM,
      steps: List.of(_calibrationSteps),
    );
    _calibrationSteps.clear();
    return ok;
  }

  /// Pins the heading to a known absolute value. The outdoor walk supplies this
  /// from GPS course-over-ground; Phase 5 will also supply it from UWB bearing.
  void applyAbsoluteHeading(double headingRad, {required Micros t, double? sigma}) =>
      _heading.applyAbsoluteHeading(headingRad, t: t, sigma: sigma);

  /// Sets the origin for the session, discarding accumulated position and its
  /// uncertainty. Called once the shared origin is agreed at the entrance.
  void setOrigin({Vec2 position = Vec2.zero}) {
    _segmentStart = position;
    _rawSegment = Vec2.zero;
    _positionVariance = 0;
    // Net displacement is measured from here too, so a fresh origin also clears
    // the accumulated scale error rather than leaving it charged against a walk
    // that no longer counts.
    _origin = position;
  }

  void reset() {
    _detector.reset();
    _classifier.reset();
    _heading.reset();
    _stepLength.reset();
    _travel.reset();
    _misalignment.reset();
    _impulse.reset();
    _lastTravel = null;
    _lastImpulse = null;
    _segmentStart = Vec2.zero;
    _rawSegment = Vec2.zero;
    _positionVariance = 0;
    _origin = Vec2.zero;
    _stepCount = 0;
    _displacingSteps = 0;
    _calibrationSteps.clear();
    _collectingCalibration = false;
  }
}
