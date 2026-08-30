import 'dart:math' as math;

import '../events.dart';
import '../types.dart';
import 'pdr_config.dart';

/// Why a magnetometer sample was accepted or rejected. Surfaced for the debug
/// screen, because in a hostile venue the rejection *reason* is the interesting
/// signal, not the fact of rejection.
enum MagGateResult {
  accepted,

  /// Field strength is nowhere near Earth's. A speaker cabinet or a steel column.
  badMagnitude,

  /// Strength is plausible but the inclination is not, so the field has been
  /// bent rather than merely amplified. This is the dangerous case: it looks
  /// fine on magnitude alone while pointing somewhere entirely wrong.
  badInclination,

  /// Plausible but still moving. A field that has not settled is a field we are
  /// walking through, not one we can navigate by.
  unstable,

  /// No attitude yet, so the reading cannot be placed in the world.
  noAttitude,

  /// A magnetic source is *moving* relative to the device.
  ///
  /// Distinct from [badMagnitude], which is about the field after the platform's
  /// hard-iron estimate has been removed. This fires on the behaviour of the
  /// estimate itself.
  ///
  /// **Changed meaning 2026-08-03.** It used to fire on the estimate's *size*, on
  /// the reasoning that a large offset means a magnet is riding along and the
  /// remainder is the difference of two large numbers. That refused 100% of
  /// samples on every recording ever taken, and it was the wrong test: this
  /// handset reports a 630 uT bias while its stock compass works correctly,
  /// which is what a large factory-stored offset in the *uncalibrated* sensor
  /// stream looks like. Size alone cannot tell that apart from a magnet.
  ///
  /// Movement can. A hard-iron estimator can subtract a fixed offset and cannot
  /// track a source whose geometry keeps changing — a wrist-worn magnet on a
  /// swinging arm being the original motivating case. So the test is now on
  /// [HeadingConfig.maxHardIronDriftUtPerSec], with the old magnitude check
  /// demoted to a sanity ceiling.
  deviceMagnet,
}

/// Tracks the device's heading in the session's local frame.
///
/// The platform's fused attitude supplies a smooth, gravity-aligned yaw whose
/// origin is arbitrary and which drifts slowly. This class estimates the offset
/// between that arbitrary origin and the frame the two phones agreed on, and
/// maintains an honest uncertainty on it.
///
/// The magnetometer is the only absolute heading reference available indoors,
/// and in a club it is mostly unusable — so it is applied through a three-stage
/// gate and as a gentle nudge rather than a correction. Deliberately: a
/// confidently wrong heading is far worse than an admittedly uncertain one,
/// because the whole product rests on an arrow the user is willing to trust.
class HeadingTracker {
  final HeadingConfig config;

  /// Expected local field strength, microtesla, and the tolerance around it.
  /// Configured rather than measured: the outdoor walk that used to refine it
  /// no longer exists.
  final double expectedFieldUt;
  final double fieldToleranceUt;
  final Duration stabilityWindow;

  HeadingTracker({
    HeadingConfig? config,
    this.expectedFieldUt = 48.0,
    this.fieldToleranceUt = 8.0,
    this.stabilityWindow = const Duration(seconds: 1),
  }) : config = config ?? const HeadingConfig();

  double? _rawYaw;
  Quat? _attitude;

  /// Bearing of the reference frame's +y axis in the local frame, radians.
  ///
  /// The two frames differ by a yaw rotation and nothing else, so bearings map
  /// between them by *addition*: `local = reference + offset`. See
  /// [localFromReference] for why that is a rotation and not a reflection, and
  /// what a reflection cost when this was one.
  double _offset = 0;
  double _offsetSigma = double.infinity;

  Micros _now = 0;

  Vec3? _lastField;
  Micros? _stableSince;
  MagGateResult _lastGate = MagGateResult.noAttitude;

  /// Previous hard-iron estimate and when it arrived, for the drift test that
  /// replaced the magnitude cap. See [MagGateResult.deviceMagnet].
  Vec3? _lastBias;
  Micros? _lastBiasTime;

  /// Whether [alignToSharedNorth] has run. The frame has no meaning before it.
  bool _aligned = false;

  /// The uncertainty of the datum currently defining the frame.
  ///
  /// The irreducible part of the heading error: every later correction is
  /// measured against this datum, so none of them can do better than it did.
  /// Kept rather than recomputed because the datum's quality depends on where
  /// it came from — an alignment gesture and a GPS course are not equally good,
  /// and the floor has to follow whichever one is in force.
  double _datumSigma = double.infinity;

  /// The field's bearing in the reference frame at the moment of alignment.
  ///
  /// The magnetometer is only ever compared against this, never against north,
  /// so whatever local distortion the phone was sitting in when it was captured
  /// cancels out of every subsequent correction.
  double? _magAnchorBearing;

  int _accepted = 0;
  int _evaluated = 0;

  /// Device heading in the local frame, radians clockwise from local north.
  /// Null until an attitude sample has been seen.
  ///
  /// `-rawYaw`, not `+rawYaw`: [Quat.yaw] counts counter-clockwise about the
  /// reference vertical while every bearing in this project counts clockwise
  /// from north, so the phone's forward axis sits at reference bearing `-yaw`.
  /// See [localFromReference].
  double? get heading => _rawYaw == null ? null : wrapPi(_offset - _rawYaw!);

  /// One-sigma heading uncertainty, radians. Infinite until the first absolute
  /// correction, because before that the offset is genuinely unknown — not zero.
  double get sigma => _offsetSigma;

  Quat? get attitude => _attitude;

  /// Maps a bearing expressed in the platform's *reference* frame into the
  /// session's local frame: `local = referenceBearing + offset`.
  ///
  /// Addition, because the two frames differ by a yaw rotation and nothing else.
  /// [Quat.rotate] is a proper rotation, so the reference frame inherits the
  /// body frame's right-handedness, and world gravity landing on `+z` fixes
  /// which way up it is — together those make reference `atan2(x, y)` a
  /// clockwise-from-`+y` bearing exactly as it is locally. A rotation between
  /// two such frames can only shift a bearing; it can never negate one.
  ///
  /// **This was `offset - referenceBearing` until 2026-08-03, and that is a
  /// reflection.** A reflection cannot be absorbed by the local frame's yaw
  /// origin however arbitrary that origin is, so every trajectory came out
  /// mirrored east-for-west. Nothing caught it for two reasons worth
  /// remembering: a mirrored loop closes exactly as well as a correct one, so
  /// the closed-loop drift figure — the Phase 1 go/no-go number — was blind to
  /// it; and the synthetic fixture built its attitude as `yaw = +heading`, the
  /// same reflection, so the whole test suite agreed with the bug.
  ///
  /// MEASURED 2026-08-03, `10-steps-forward-turning-my-phone-90-deg`: the phone
  /// was turned ninety degrees to the **left** and the reported heading stepped
  /// from +16 to +106 degrees — a ninety-degree turn of exactly the right size
  /// in exactly the wrong direction.
  ///
  /// Null before any attitude has been seen, matching [heading].
  double? localFromReference(double referenceBearing) =>
      _rawYaw == null ? null : wrapPi(referenceBearing + _offset);

  MagGateResult get lastGateResult => _lastGate;
  int get acceptedSamples => _accepted;

  double? get acceptRate => _evaluated == 0 ? null : _accepted / _evaluated;

  /// Whether the heading is trustworthy enough to point an arrow with.
  bool get isConfident => _offsetSigma.isFinite && _offsetSigma < 0.6;

  void updateAttitude(AttitudeEvent e) {
    if (e.t > _now) {
      _growUncertainty(e.t);
      _now = e.t;
    }
    _attitude = e.attitude;
    _rawYaw = e.attitude.yaw;
  }

  /// Applies a magnetometer sample if it survives the gate. Returns the gate
  /// outcome either way.
  MagGateResult updateMagnetometer(MagEvent e) {
    if (e.t > _now) {
      _growUncertainty(e.t);
      _now = e.t;
    }
    _evaluated++;

    final field = correctedField(e);
    final result = _gate(e, field);
    _lastGate = result;
    if (result != MagGateResult.accepted) return result;

    _accepted++;
    _applyCorrection(e, field);
    return result;
  }

  /// The field with the platform's hard-iron estimate removed.
  ///
  /// The native adapters send the *raw* body-frame reading, so on Android it
  /// still carries the device's own magnetic offset — commonly tens of
  /// microtesla, which is the same order as Earth's field. Left in, it fails the
  /// magnitude gate on every single sample and heading runs open-loop while the
  /// accept-rate readout reports an honest-looking 0% "hostile venue".
  ///
  /// Subtracting here rather than in the adapter keeps the log raw, so a
  /// recording still contains what the sensor actually said and a bias jump —
  /// which looks exactly like the room turning hostile — stays visible on replay.
  static Vec3 correctedField(MagEvent e) =>
      e.bias == null ? e.field : e.field - e.bias!;

  MagGateResult _gate(MagEvent e, Vec3 field) {
    final attitude = _attitude;
    if (attitude == null) return MagGateResult.noAttitude;

    // Stage 0: is a magnetic source *moving* relative to the phone?
    //
    // MEASURED 2026-08-01: a smartwatch worn on the hand holding the phone put a
    // 613 uT offset on the body z axis — fourteen times Earth's field. Worse than
    // its size, in normal use the source moves: phone pocketed, watch on a
    // swinging wrist. A hard-iron estimator cannot track that at all, so the
    // remainder is not Earth's field with noise on it and its direction carries
    // no information.
    //
    // This used to be a test on the *size* of the offset, and that was wrong. It
    // refused every sample of every recording for four days, and the same 630 uT
    // reading coexists with a stock compass app that works — the signature of a
    // large factory offset in the uncalibrated stream, not of a magnet. What
    // separates the two cases is whether the offset holds still.
    //
    // MEASURED 2026-08-02/03 over seven logs: within-recording spread on bias.z
    // is 0.00-0.09 uT, and the between-session creep is about 0.0015 uT/s, which
    // is thermal. Both sit far under the threshold; a swinging wrist would not.
    final bias = e.bias;
    if (bias != null) {
      final previous = _lastBias;
      final previousAt = _lastBiasTime;
      _lastBias = bias;
      _lastBiasTime = e.t;

      // Sanity ceiling only. A reading this far out is broken rather than
      // merely offset, and no amount of stability makes it meaningful.
      if (bias.norm > config.maxHardIronUt) {
        _lastField = field;
        _stableSince = null;
        return MagGateResult.deviceMagnet;
      }

      if (previous != null && previousAt != null && e.t > previousAt) {
        final dt = (e.t - previousAt) / kMicrosPerSecond;
        final drift = (bias - previous).norm / dt;
        if (drift > config.maxHardIronDriftUtPerSec) {
          _lastField = field;
          _stableSince = null;
          return MagGateResult.deviceMagnet;
        }
      }
    }

    // Stage 1: is the field strength even plausibly Earth's?
    if ((field.norm - expectedFieldUt).abs() > fieldToleranceUt) {
      _lastField = field;
      _stableSince = null;
      return MagGateResult.badMagnitude;
    }

    // Stage 2: inclination. Magnitude alone is a weak test — nearby steel can
    // attenuate the field back into a believable range while rotating it, which
    // would pass stage 1 and then poison the heading.
    final world = attitude.rotate(field);
    final horizontal = math.sqrt(world.x * world.x + world.y * world.y);
    if (horizontal < 1e-6) {
      _lastField = field;
      _stableSince = null;
      return MagGateResult.badInclination;
    }
    final inclination = math.atan2(-world.z, horizontal).abs();
    if ((inclination - config.expectedDipRad).abs() > config.dipToleranceRad) {
      _lastField = field;
      _stableSince = null;
      return MagGateResult.badInclination;
    }

    // Stage 3: stability. A momentarily plausible reading taken while walking
    // past a steel door frame is still the wrong direction.
    final previous = _lastField;
    _lastField = field;
    if (previous == null) {
      _stableSince = e.t;
      return MagGateResult.unstable;
    }

    final changed = (field - previous).norm > 0.08 * expectedFieldUt;
    if (changed) {
      _stableSince = e.t;
      return MagGateResult.unstable;
    }

    _stableSince ??= e.t;
    if (e.t - _stableSince! < stabilityWindow.inMicroseconds) {
      return MagGateResult.unstable;
    }

    return MagGateResult.accepted;
  }

  /// Cancels the gyro drift the magnetometer has seen since the alignment.
  ///
  /// **This never sets an absolute heading, and that is the entire point.** The
  /// magnetometer is asked one question only — "has the field direction moved
  /// relative to the platform's yaw origin since we aligned?" — and any answer
  /// is attributed to the origin drifting, not to the field being north.
  ///
  /// The distinction matters because the two phones are metres apart in a room
  /// full of steel and speaker magnets, where each measures a different
  /// magnetic north. Steering each phone onto its own reading would pull the two
  /// local frames apart by exactly the disagreement between two hostile field
  /// samples, which is the one error the shared frame cannot absorb. A
  /// differential correction is blind to that: a constant local bias, however
  /// wrong, cancels in the difference.
  ///
  /// What it is *not* blind to is the field varying from place to place, which
  /// walking makes look like drift. Hence a gain far smaller than the old
  /// absolute one, and a sigma that is never allowed below the alignment's own.
  void _applyCorrection(MagEvent e, Vec3 field) {
    final attitude = _attitude!;
    if (_rawYaw == null) return;

    // Bearing of the field within the platform's arbitrary reference frame.
    // Called a reference bearing rather than "north" on purpose: nothing here
    // claims it points at north, only that it should hold still.
    final world = attitude.rotate(field);
    final fieldBearing = math.atan2(world.x, world.y);

    // Nothing to be differential against until the frame has a datum. Samples
    // before the alignment are gated, counted and then discarded, which is the
    // honest outcome: the offset really is unknown, and inventing one from the
    // magnetometer is precisely the behaviour being removed.
    final anchor = _magAnchorBearing;
    if (anchor == null) {
      if (_aligned) _magAnchorBearing = fieldBearing;
      return;
    }

    // How far the reference frame has rotated under us since the anchor. A
    // frame rotating by +d moves every bearing within it by -d, so the drift is
    // the negation of the change in the field's bearing.
    final drift = -angleDiff(fieldBearing, anchor);

    // Chase only a fraction of it, and move the anchor by the same fraction so
    // the correction converges instead of reapplying the same error forever.
    _offset = wrapPi(_offset + config.magDifferentialGain * drift);
    _magAnchorBearing =
        wrapPi(anchor + config.magDifferentialGain * angleDiff(fieldBearing, anchor));

    // Undo the growth drift caused, but never claim to be better than the
    // gesture that defined the frame — every correction here is measured
    // against that datum and inherits its error.
    //
    // The floor is the datum's own error, not a constant. Undoing drift can
    // return the estimate to how good the datum was and no further, because
    // that error is still sitting underneath it — but a GPS course fix is
    // tighter than the alignment gesture, and flooring at the gesture would
    // *widen* it on the next sample. Cancelling drift is not new information
    // about the frame and must never make the estimate worse than it found it.
    _offsetSigma = math.max(
      _datumSigma,
      _offsetSigma * (1 - config.magDifferentialGain),
    );
  }

  /// Bearing of the reference frame's +y axis in the local frame, radians.
  ///
  /// Exposed because redefining local north rotates every relationship measured
  /// against it, and the caller has to know by how much. See
  /// `Engine._applyAlignment`.
  double get offset => _offset;

  /// Adopts the phone's current facing as local north.
  ///
  /// The shared frame is defined here and nowhere else: both phones run this at
  /// the same moment, pointing the same way, so their local norths coincide
  /// without either one knowing where the Earth's north is.
  ///
  /// Heading becomes exactly zero, by construction — `heading` is
  /// `offset - rawYaw`, so the offset that zeroes it is `rawYaw` itself.
  ///
  /// Returns false when there is no attitude yet, in which case nothing is
  /// aligned and the caller should say so rather than report success: an
  /// alignment the user believes happened, and did not, is worse than one that
  /// visibly failed.
  bool alignToSharedNorth(Micros t) {
    final rawYaw = _rawYaw;
    if (rawYaw == null) return false;
    _adoptDatum(rawYaw, config.alignSigma, t);
    return true;
  }

  /// Establishes the frame, however the caller came to know it.
  ///
  /// Shared by the alignment gesture and by [applyAbsoluteHeading], because
  /// they are the same act: both replace the offset outright and both make the
  /// frame meaningful where it was not. Anything that establishes the frame must
  /// also re-anchor the magnetometer, or the differential correction would
  /// replay every degree of drift it had already cancelled against the old
  /// datum.
  void _adoptDatum(double offset, double sigma, Micros t) {
    _offset = wrapPi(offset);
    _offsetSigma = sigma;
    _datumSigma = sigma;
    _aligned = true;
    _now = math.max(_now, t);

    final attitude = _attitude;
    final field = _lastField;
    if (attitude != null && field != null) {
      final world = attitude.rotate(field);
      _magAnchorBearing = math.atan2(world.x, world.y);
    } else {
      // Taken from the next accepted sample instead.
      _magAnchorBearing = null;
    }
  }

  /// Whether the session's shared frame has been established. Until it has,
  /// [heading] is unmoored and [sigma] is infinite.
  bool get isAligned => _aligned;

  /// Heading confidence decays with time since the last absolute correction.
  ///
  /// Linear rather than square-root growth: gyro heading error is dominated by
  /// bias, which integrates, not by white noise, which random-walks. Being
  /// pessimistic here is the safe direction — it widens the cone the UI draws
  /// and prompts a sync sooner.
  void _growUncertainty(Micros to) {
    if (!_offsetSigma.isFinite) return;
    final dt = (to - _now) / kMicrosPerSecond;
    if (dt <= 0) return;
    _offsetSigma += config.driftSigmaPerSecond * dt;
  }

  /// Adopts a known absolute heading. Used by UWB bearing fixes in Phase 5.
  /// The outdoor calibration walk was its other caller, via GPS
  /// course-over-ground, until that walk was removed.
  void applyAbsoluteHeading(double headingRad, {required Micros t, double? sigma}) {
    final rawYaw = _rawYaw;
    if (rawYaw == null) return;
    // Inverting `heading = offset - rawYaw`.
    _adoptDatum(headingRad + rawYaw, sigma ?? config.correctedSigma, t);
  }

  void reset() {
    _rawYaw = null;
    _attitude = null;
    _offset = 0;
    _offsetSigma = double.infinity;
    _lastField = null;
    _stableSince = null;
    _lastGate = MagGateResult.noAttitude;
    _lastBias = null;
    _lastBiasTime = null;
    _aligned = false;
    _magAnchorBearing = null;
    _datumSigma = double.infinity;
    _accepted = 0;
    _evaluated = 0;
  }
}
