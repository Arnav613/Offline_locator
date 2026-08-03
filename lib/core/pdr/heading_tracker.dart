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

  /// A magnet is attached to, or riding along with, the device.
  ///
  /// Distinct from [badMagnitude], which is about the field *after* the
  /// platform's hard-iron estimate has been removed. This fires on the size of
  /// the estimate itself: when the platform is subtracting hundreds of
  /// microtesla, the sensor is operating far from its calibrated range and the
  /// remainder is not Earth's field with noise on it — it is the difference of
  /// two large numbers, and its direction is meaningless.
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
  /// Refined during the outdoor calibration walk where the magnetometer still
  /// works.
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

  Micros? _lastCorrection;
  Micros _now = 0;

  Vec3? _lastField;
  Micros? _stableSince;
  MagGateResult _lastGate = MagGateResult.noAttitude;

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
  int get evaluatedSamples => _evaluated;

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

    // Stage 0: is there a magnet riding along with the phone?
    //
    // MEASURED 2026-08-01: a smartwatch worn on the hand holding the phone put a
    // 613 uT offset on the body z axis — fourteen times Earth's field — constant
    // to +-3 uT for fifteen minutes, because hand and wrist held a fixed
    // geometry. The platform's hard-iron estimator learned it and subtracted it,
    // and the remainder looked plausible often enough that roughly 7% of samples
    // passed the later stages. Those acceptances were confidently wrong: they
    // set the heading offset and made the readout claim confidence on a field
    // that was mostly wristwatch.
    //
    // Refusing outright is the honest answer. A wrong arrow the user trusts is
    // far worse than no arrow, and it is also recoverable information: the UI can
    // say "something magnetic is next to your phone" instead of silently lying.
    //
    // Worse still in normal use — phone pocketed, watch on a swinging wrist —
    // the source *moves*, which a hard-iron estimator cannot track at all.
    final bias = e.bias;
    if (bias != null && bias.norm > config.maxHardIronUt) {
      _lastField = field;
      _stableSince = null;
      return MagGateResult.deviceMagnet;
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

  /// Nudges the offset toward the heading implied by the magnetometer.
  void _applyCorrection(MagEvent e, Vec3 field) {
    final attitude = _attitude!;
    final rawYaw = _rawYaw;
    if (rawYaw == null) return;

    // Magnetic north's bearing within the platform's arbitrary reference frame.
    final world = attitude.rotate(field);
    final northBearing = math.atan2(world.x, world.y);

    // Offset that places the heading correctly relative to magnetic north.
    //
    // Magnetic north sits at local bearing zero by definition, and
    // [localFromReference] maps it to `northBearing + offset`, so the offset
    // that satisfies both is `-northBearing`. The sign is unobservable whenever
    // the platform's yaw origin happens to sit near north, which is why it is
    // worth stating rather than deriving in the head.
    final targetOffset = wrapPi(-northBearing);
    final error = angleDiff(targetOffset, _offset);

    if (!_offsetSigma.isFinite) {
      // First usable fix: adopt it outright rather than creeping toward it from
      // an arbitrary zero.
      _offset = targetOffset;
      _offsetSigma = config.correctedSigma;
    } else {
      _offset = wrapPi(_offset + config.magCorrectionGain * error);
      // Shrink toward, never below, the accuracy a single indoor fix deserves.
      _offsetSigma = math.max(
        config.correctedSigma,
        _offsetSigma * (1 - config.magCorrectionGain),
      );
    }
    _lastCorrection = e.t;
  }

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

  /// Adopts a known absolute heading. Used by the outdoor calibration walk,
  /// where GPS course-over-ground gives a trustworthy reference, and by UWB
  /// bearing fixes in Phase 5.
  void applyAbsoluteHeading(double headingRad, {required Micros t, double? sigma}) {
    final rawYaw = _rawYaw;
    if (rawYaw == null) return;
    // Inverting `heading = offset - rawYaw`.
    _offset = wrapPi(headingRad + rawYaw);
    _offsetSigma = sigma ?? config.correctedSigma;
    _lastCorrection = t;
    _now = math.max(_now, t);
  }

  Duration? timeSinceCorrection(Micros now) =>
      _lastCorrection == null ? null : Duration(microseconds: now - _lastCorrection!);

  void reset() {
    _rawYaw = null;
    _attitude = null;
    _offset = 0;
    _offsetSigma = double.infinity;
    _lastCorrection = null;
    _lastField = null;
    _stableSince = null;
    _lastGate = MagGateResult.noAttitude;
    _accepted = 0;
    _evaluated = 0;
  }
}
