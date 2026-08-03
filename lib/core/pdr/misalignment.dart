import 'dart:math' as math;

import '../types.dart';
import 'pdr_config.dart';
import 'step_impulse.dart';
import 'travel_direction.dart';

/// Why the misalignment estimate was thrown away.
enum CarryChangeReason {
  /// The phone's own orientation shifted — taken out of a pocket, or turned in
  /// the hand. Detected from gravity in the body frame, which turning does not
  /// affect, so this fires on the phone moving and not on the user moving.
  orientation,

  /// The orientation held, but recent samples stopped agreeing with the long-run
  /// estimate. Catches the phone going back into a pocket the other way up,
  /// where the tilt is unchanged and only the yaw within the pocket moved.
  statistical,
}

/// How far the phone is rotated from the direction the user is walking.
///
/// The rest of the pipeline takes device heading *as* the direction of travel
/// ([PdrEngine]), which is true only while the phone is carried facing forward.
/// Held sideways that is 90 degrees of error on every step; in a pocket it is an
/// arbitrary angle that changes each time the phone is put away.
///
/// ## Why this estimates an offset rather than a direction
///
/// [TravelDirectionEstimator] answers "which way am I walking?" per step, and
/// measured against the 2026-08-01 walk that answer is close to noise: 4-fold
/// bearing concentration 0.062 against 0.487 for simply using device heading,
/// and closed-loop error 17.5 m -> 137.5 m. Driving position from it directly is
/// worse than the assumption it replaces.
///
/// The question this class asks instead is how far *off* the phone is, which is
/// a different quantity with a different statistical character: near-constant
/// while the phone stays put, so it can be averaged over hundreds of steps
/// rather than believed one step at a time. The same recording supports it —
/// misalignment concentration rises to r=0.491 in the top coherence band against
/// 0.159 overall. Signal at roughly a 10% duty cycle is useless for a per-step
/// heading and ample for a slowly-varying state.
///
/// ## Why the accumulation used to be axial, and is not any more
///
/// The underlying fit is a *line*, so it carries a 180-degree ambiguity. While
/// that was resolved only by continuity with the previous estimate — a test
/// exactly degenerate at a U-turn — samples half a turn apart cancelled instead
/// of agreeing: on the synthetic rectangular loop the directional concentration
/// collapsed to r=0.023 against r=0.896 for the axial concentration of the very
/// same samples. So they were accumulated as axes ([harmonic] 2), which cost the
/// sign but kept the magnitude.
///
/// The price was that the estimate lived in (-90, +90] degrees, so a phone
/// carried backwards read as zero and, worse, +90 and -90 were the same
/// measurement — MEASURED as a coin flip between a perfect answer and a 180
/// degree reversal on the same walk. A phone lying sideways in a pocket is
/// precisely that case.
///
/// Since 2026-08-03 [TravelDirectionEstimator] resolves the direction from the
/// along-axis skew, so the accumulation is directional and the answer covers the
/// full circle. See [MisalignmentConfig.directional], and
/// [TravelDirectionConfig.resolveDirectionFromSkew] for the measurement the sign
/// rests on. Samples whose direction is unresolved are refused outright rather
/// than accumulated, because directionally they are half a turn out.
class MisalignmentEstimator {
  final MisalignmentConfig config;

  /// 1 once the travel axis carries a direction, 2 while it is only a line.
  /// See [MisalignmentConfig.directional].
  late final int _harmonic = config.directional ? 1 : 2;

  /// Long-run estimate. Decaying, weighted by travel coherence.
  late final CircularAccumulator _long = CircularAccumulator(
    harmonic: _harmonic,
    halfLife: config.halfLife,
  );

  /// Short-run estimate over the same samples, used only to notice that the two
  /// have parted company.
  late final CircularAccumulator _short = CircularAccumulator(
    harmonic: _harmonic,
    halfLife: config.carryChangeHalfLife,
  );

  /// Seed estimate over a *different* input: the single-step braking impulses
  /// from [StepImpulseDirection], which arrive from the first footfall instead of
  /// after the spectral fit and its skew smoothing have both settled.
  ///
  /// Its only job is to cover the gap. [_long] overrides it the instant that one
  /// converges, and everything downstream — the retroactive segment rotation in
  /// [PdrEngine.position] above all — is unchanged, so a rough early answer is
  /// still corrected in place once the good one lands.
  ///
  /// Accumulated at [_harmonic] rather than always directionally, so that
  /// [offset] means the same thing whichever lane produced it. The impulse is
  /// signed and would support harmonic 1 unconditionally; discarding that when
  /// [MisalignmentConfig.directional] is off costs nothing and keeps one
  /// quantity instead of two.
  late final CircularAccumulator _fast = CircularAccumulator(
    harmonic: _harmonic,
    halfLife: config.fastHalfLife,
  );

  MisalignmentEstimator({MisalignmentConfig? config})
      : config = config ?? const MisalignmentConfig();

  /// Gravity in the body frame *as the current carry left it* — set when the
  /// session starts and reset each time a carry change is declared, never
  /// otherwise. Yaw-invariant, so it moves when the phone moves and not when the
  /// user turns.
  ///
  /// This is a fixed baseline rather than a rolling one on purpose. The obvious
  /// alternative, slewing it slowly toward the current orientation, would need a
  /// time constant nothing has measured, and would quietly absorb exactly the
  /// slow re-seating in a pocket that [CarryChangeReason.statistical] exists to
  /// catch.
  Vec3? _carryGravity;

  /// When the orientation first left [_carryGravity] by more than the threshold,
  /// or null while it is where the carry left it.
  Micros? _shiftedAt;

  Micros _now = 0;
  int _carryChanges = 0;
  CarryChangeReason? _lastReason;
  Micros? _lastCarryChange;

  /// Coherent samples refused because the travel axis had a line but not yet a
  /// direction. Read alongside [sampleCount]: a session dominated by these is
  /// one where the skew never settled, which is a different diagnosis from slow
  /// convergence and points at the gait, not at the carry.
  int _ambiguousSamples = 0;
  int get ambiguousSamples => _ambiguousSamples;

  /// Angle to **add to the device heading** to get the direction of travel.
  ///
  /// Null until anything has been accumulated. The sign follows from the two
  /// bearings being differenced in the *same* frame: since 2026-08-03
  /// `HeadingTracker.localFromReference` is a rotation, so it shifts both by the
  /// same offset and the difference is frame-independent. A phone rotated
  /// `carryOffset` clockwise from the direction of travel therefore makes
  /// `travel_ref - deviceForward_ref` read `-carryOffset`, which is exactly the
  /// angle to add to the device heading to recover the travel heading.
  ///
  /// It survived the mirrored frame this pipeline ran in until then, because a
  /// reflection negates both bearings and leaves their difference alone.
  ///
  /// Falls back to the seed lane while the long accumulator has not converged.
  /// When neither is confident this still reports the long mean, because it is a
  /// *report* — [PdrEngine] consults [isConfident] before acting on it, and a
  /// recording can be scored against the number well before it is trusted.
  double? get offset {
    if (_longConfident) return _long.mean;
    if (_fastConfident) return _fast.mean;
    return _long.mean;
  }

  /// Resultant length of the accumulated axis, in [0, 1]. This is the
  /// confidence: how far the samples agreed, independent of how many arrived.
  double get confidence => _long.concentration;

  int get sampleCount => _long.count;

  /// The seed lane's own numbers, so the debug screen can show which of the two
  /// is steering and a replay can tell a fast answer from a converged one.
  double get fastConfidence => _fast.concentration;
  int get fastSampleCount => _fast.count;

  /// Whether the seed lane is currently the thing steering displacement — that
  /// is, an answer exists but the long accumulator has not yet produced it.
  bool get usingFastLane => !_longConfident && _fastConfident;

  bool get _longConfident =>
      _long.mean != null &&
      _long.count >= config.minSamples &&
      _long.concentration >= config.minConfidence;

  bool get _fastConfident =>
      config.fastEnabled &&
      _fast.mean != null &&
      _fast.count >= config.fastMinSamples &&
      _fast.concentration >= config.fastMinConfidence;

  /// Whether the estimate is settled enough to steer displacement. Independent
  /// of [MisalignmentConfig.enabled], which is the separate question of whether
  /// it is *allowed* to.
  bool get isConfident => _longConfident || _fastConfident;

  /// Number of times the carry has been judged to have changed, and why the last
  /// one fired. Surfaced because a session full of these is the signal that the
  /// user is fiddling with their phone, and that position is correspondingly
  /// less trustworthy than the step count alone suggests.
  int get carryChanges => _carryChanges;
  CarryChangeReason? get lastCarryChangeReason => _lastReason;
  Micros? get lastCarryChange => _lastCarryChange;

  /// Heading sigma to charge while the estimate is not usable, or null when it
  /// is. Widens the confidence cone during reconvergence instead of letting the
  /// estimate continue at full confidence on a heading known to be uncorrected.
  ///
  /// Three states, not two. A seed-lane answer is steering on as few as
  /// [MisalignmentConfig.fastMinSamples] samples, so it is charged
  /// [MisalignmentConfig.fastSigmaRad] rather than nothing — better than an
  /// uncorrected heading, and nowhere near a converged one. Returning null there
  /// would let two steps open the same cone as two hundred.
  double? get unconvergedSigma {
    if (_longConfident) return null;
    if (_fastConfident) return config.fastSigmaRad;
    return config.unconvergedSigmaRad;
  }

  /// Feeds the attitude, which is what carry changes are detected from.
  ///
  /// Separate from [addStep] because attitude arrives at 50 Hz while steps
  /// arrive at under 2 Hz, and a carry change should be noticed when it happens
  /// rather than at the next footfall.
  /// The orientation is compared against how the phone sat when the current
  /// carry began, **not** against the previous sample.
  ///
  /// That distinction is the whole detector. Comparing consecutive samples is
  /// what this did until 2026-08-02, and at the ~100 Hz attitude rate the
  /// orientation moves by well under a milliradian between two of them — while
  /// taking a phone out of a pocket, an unmistakable event, takes about a
  /// second. So the measured angle never once reached
  /// [MisalignmentConfig.orientationChangeRad], the candidate shift was cleared
  /// on every single sample, and the timer could never start. MEASURED: **zero
  /// fires across all sixteen logs of 2026-08-02**, including `test-3`, which is
  /// one minute in the hand and one minute in a pocket repeated with seven
  /// ground-truth marks, and a second log of ten steps in the hand followed by
  /// ten in a pocket. Both were recorded specifically to trigger this.
  void updateAttitude(Quat attitude, Micros t) {
    if (t > _now) _now = t;

    // Gravity as the phone sees it. Rotating reference up back into the body
    // frame; unaffected by yaw, so walking in a circle does not register.
    final g = attitude.conjugate.rotate(const Vec3(0, 0, 1)).normalized();
    final carry = _carryGravity;
    if (carry == null) {
      _carryGravity = g;
      return;
    }

    final cos = (g.dot(carry)).clamp(-1.0, 1.0);
    final angle = math.acos(cos);

    if (angle < config.orientationChangeRad) {
      // Back where the carry left it: not a carry change, just a wobble.
      _shiftedAt = null;
      return;
    }

    // Sustained, not a single stride's swing. An arm swings the phone through
    // tens of degrees every step and returns it well inside
    // [MisalignmentConfig.orientationChangeWindow]; a pocket-to-hand move does
    // not come back at all.
    final since = _shiftedAt;
    if (since == null) {
      _shiftedAt = t;
      return;
    }
    if (t - since >= config.orientationChangeWindow.inMicroseconds) {
      _carryGravity = g;
      _declareCarryChange(t, CarryChangeReason.orientation);
    }
  }

  /// Feeds one step's travel estimate. Returns whether the sample was used.
  bool addStep({
    required TravelEstimate? travel,
    required double? deviceForwardBearing,
    required Micros t,
  }) {
    if (t > _now) _now = t;
    _long.decayTo(t);
    _short.decayTo(t);
    _fast.decayTo(t);

    // The forward bearing is taken from the estimate, not from the caller's
    // instantaneous one, so that both sides of the difference are averaged over
    // the same window. See [TravelEstimate.deviceForwardBearing] — pairing a
    // six-second axis with a single-instant bearing cost four fifths of the
    // concentration on the longest hand-carried log.
    final forward = travel?.deviceForwardBearing ?? deviceForwardBearing;
    if (travel == null || forward == null) return false;
    if (travel.coherence < config.minCoherence) return false;

    // A directional accumulation cannot take an axis whose direction is still a
    // guess. Accumulated axially a reversed sample was indistinguishable from a
    // correct one and cost nothing; accumulated directionally it is half a turn
    // out, so it does not blur the answer, it destroys it. Refusing is cheap —
    // the skew resolves within a few steps of walking.
    if (config.directional && !travel.directionResolved) {
      _ambiguousSamples++;
      return false;
    }

    // No quarter turn. [TravelDirectionEstimator] now fits the axis carrying the
    // most energy at the *step* frequency, which is the fore-aft surge by
    // construction — so what arrives here is already a travel axis rather than
    // whichever of the two happened to be the more elongated. The correction
    // that used to sit on this line was a fixed 90 degrees applied on a coin
    // flip; see [MisalignmentConfig.axisResolved] for how that was measured and
    // what replaced it.
    final sample = wrapPi(travel.referenceBearing - forward);
    _long.add(sample, weight: travel.coherence, t: t);
    _short.add(sample, weight: travel.coherence, t: t);

    _checkStatisticalChange(t);
    return true;
  }

  /// Feeds one step's braking-impulse direction into the seed lane. Returns
  /// whether the sample was used.
  ///
  /// Separate from [addStep] because the two describe the same quantity from
  /// genuinely different evidence, and mixing them into one accumulator would be
  /// the wrong structure: the impulse is available immediately and individually
  /// poor, the spectral axis arrives late and is individually good, and averaging
  /// them together would produce something both late *and* poor. Kept apart, the
  /// good one simply takes over — see [offset].
  ///
  /// The difference formed here is identical to the one in [addStep], and must
  /// stay that way. Both bearings are in the platform reference frame, so the
  /// arbitrary yaw origin cancels and what is left is the angle to add to the
  /// device heading to recover the travel heading. See the derivation on
  /// [offset]; getting this sign wrong reverses the correction rather than
  /// weakening it.
  bool addImpulse({
    required ImpulseEstimate? impulse,
    required double? deviceForwardBearing,
    required Micros t,
  }) {
    if (!config.fastEnabled) return false;
    if (t > _now) _now = t;
    _fast.decayTo(t);

    if (impulse == null || deviceForwardBearing == null) return false;

    // The instantaneous forward bearing, not the window-averaged one [addStep]
    // uses. That pairing exists because a six-second axis differenced against a
    // single instant loses four fifths of its concentration — but this estimate
    // *is* a single instant, roughly 200 ms wide, so the instantaneous bearing is
    // the correctly matched one here and the averaged one would be the mismatch.
    final sample = wrapPi(impulse.referenceBearing - deviceForwardBearing);
    _fast.add(sample, weight: impulse.coherence, t: t);
    return true;
  }

  /// Fires when the short window has settled somewhere the long-run estimate has
  /// not followed.
  ///
  /// Deliberately does **not** require the long-run estimate to still be
  /// confident. It did at first, and that was backwards: a carry change is
  /// precisely the event that destroys long-run confidence, as old and new
  /// samples cancel — so gating on it switched the detector off exactly when it
  /// was needed. Measured: a 70-degree re-pocketing went undetected and the
  /// estimate degraded to -63 degrees at r=0.59, mixing two carries into one
  /// meaningless average, rather than being cut and relearned.
  ///
  /// What must hold is that the *short* window is concentrated — otherwise this
  /// is comparing a settled answer against noise — and that the long window has
  /// enough history to be worth disagreeing with.
  void _checkStatisticalChange(Micros t) {
    if (_short.count < config.carryChangeMinSamples) return;
    if (_long.count < config.minSamples) return;
    if (_short.concentration < config.minConfidence) return;

    final recent = _short.mean;
    final settled = _long.mean;
    if (recent == null || settled == null) return;

    // Differenced at the harmonic they were accumulated at. While these are
    // axes, 89 and -89 degrees are two degrees apart and not 178; once they are
    // directions, that same pair really is 178 apart and must read as such.
    final gap = _harmonic == 1
        ? angleDiff(recent, settled).abs()
        : angleDiff(recent * 2, settled * 2).abs() / 2;
    if (gap >= config.carryChangeThreshold) {
      _declareCarryChange(t, CarryChangeReason.statistical);
    }
  }

  void _declareCarryChange(Micros t, CarryChangeReason reason) {
    _carryChanges++;
    _lastReason = reason;
    _lastCarryChange = t;
    _long.reset();
    _shiftedAt = null;

    // The seed lane always goes, on either trigger. Everything in it describes
    // the carry that has just ended, and unlike the short window it is allowed to
    // steer on its own — so keeping it would mean actively correcting by the old
    // offset during precisely the interval the change was declared to end. It
    // refills from the next two footfalls, which is the entire reason it exists.
    _fast.reset();

    // The short window is deliberately kept: it holds the samples describing the
    // *new* carry, which is a head start on reconverging rather than something
    // to discard. On an orientation trigger it is stale too, so it goes.
    if (reason == CarryChangeReason.orientation) {
      _short.reset();
    } else {
      _seedFromShort();
    }
  }

  /// Re-seeds the long-run estimate from the short window after a statistical
  /// change, so reconvergence starts from the new evidence rather than from
  /// nothing. Weighted low so a genuine new carry still has to earn confidence.
  void _seedFromShort() {
    final recent = _short.mean;
    if (recent == null) return;
    _long.add(recent, weight: _short.concentration, t: _now);
  }

  void reset() {
    _long.reset();
    _short.reset();
    _fast.reset();
    _carryGravity = null;
    _shiftedAt = null;
    _now = 0;
    _carryChanges = 0;
    _lastReason = null;
    _lastCarryChange = null;
    _ambiguousSamples = 0;
  }
}
