import 'dart:math' as math;

import '../events.dart';
import '../model.dart';
import '../truth/geo.dart';
import '../types.dart';
import 'log_format.dart';
import 'recorder.dart';

/// One segment of a scripted walk.
class WalkLeg {
  /// Direction of travel, radians clockwise from local north.
  final double headingRad;

  /// Distance covered, metres. Ignored when [dancing] is set.
  final double distanceM;

  /// Bouncing on the spot rather than translating.
  ///
  /// This is the case that breaks naive dead reckoning: a step detector fires
  /// happily throughout and, without motion classification, injects the full
  /// distance as phantom displacement.
  final bool dancing;

  /// Duration, used only for [dancing] legs where there is no distance to walk.
  final Duration danceDuration;

  /// Multiplier on the magnetic field magnitude over this leg. Values well above
  /// 1 model walking past a speaker stack, and should cause the anomaly gate to
  /// reject the samples rather than believe them.
  final double magneticAnomaly;

  /// How far the phone is rotated from the direction of travel, radians,
  /// positive clockwise seen from above.
  ///
  /// Zero is the phone held facing forward — the only carriage any real
  /// recording has ever contained, and the one case where device heading is
  /// already the travel direction. `pi/2` is held sideways; an arbitrary value
  /// models a pocket. This is the parameter that makes the misalignment
  /// pipeline testable at all: before it existed, device yaw was set equal to
  /// travel heading, so misalignment was structurally zero and
  /// `TravelDirectionEstimator` had no fixture.
  ///
  /// Note this rotates the *phone*, not the walk: the trajectory, and therefore
  /// the closed-loop drift figure, is identical at every offset. Only what the
  /// sensors see changes.
  final double carryYawOffsetRad;

  /// How far the phone is tilted from flat, radians.
  ///
  /// Models the difference between a phone lying flat in a hand and one standing
  /// near-vertical in a trouser pocket, which is most of a right angle. Distinct
  /// from [carryYawOffsetRad] because the two are detected by entirely different
  /// means: a yaw change is invisible to gravity and can only be caught
  /// statistically over minutes, while a tilt change shows up in the attitude
  /// within a second. A phone taken out of a pocket changes both.
  final double carryPitchRad;

  const WalkLeg({
    required this.headingRad,
    this.distanceM = 0,
    this.dancing = false,
    this.danceDuration = Duration.zero,
    this.magneticAnomaly = 1.0,
    this.carryYawOffsetRad = 0.0,
    this.carryPitchRad = 0.0,
  });

  static WalkLeg walk(
    double headingDeg,
    double distanceM, {
    double anomaly = 1.0,
    double carryYawOffsetRad = 0.0,
    double carryPitchRad = 0.0,
  }) =>
      WalkLeg(
        headingRad: headingDeg * math.pi / 180,
        distanceM: distanceM,
        magneticAnomaly: anomaly,
        carryYawOffsetRad: carryYawOffsetRad,
        carryPitchRad: carryPitchRad,
      );

  static WalkLeg dance(
    Duration duration, {
    double anomaly = 3.0,
    double carryYawOffsetRad = 0.0,
    double carryPitchRad = 0.0,
  }) =>
      WalkLeg(
        headingRad: 0,
        dancing: true,
        danceDuration: duration,
        magneticAnomaly: anomaly,
        carryYawOffsetRad: carryYawOffsetRad,
        carryPitchRad: carryPitchRad,
      );
}

/// Parameters for a generated session.
class SyntheticConfig {
  final List<WalkLeg> legs;
  final double stepLengthM;
  final double stepRateHz;
  final int imuRateHz;
  final int magRateHz;
  final int attitudeRateHz;

  /// Standard deviation of accelerometer noise, m/s^2.
  final double accelNoise;

  /// Peak accelerometer swing while walking, m/s^2.
  ///
  /// CALIBRATED 2026-08-01 against `logs/2026-08-01_183725.olog`, a real
  /// fifteen-minute hand-carried walk whose accelerometer magnitude standard
  /// deviation measured p50 **2.19**, p95 2.66, max 3.00. The previous value of
  /// 1.6 produced roughly 1.2, so this fixture modelled a walk nearly twice as
  /// gentle as a real one.
  ///
  /// That mis-scaling is not academic: it is the direct cause of the motion
  /// classifier's thresholds sitting below the median of real walking and
  /// discarding 62% of that recording. A fixture that is easier than reality
  /// produces constants that fail on reality.
  final double walkAmplitude;

  /// Peak accelerometer swing while moving on the spot, m/s^2.
  ///
  /// CALIBRATED 2026-08-02 against
  /// `logs/2026-08-02_022022_test-4-jumping-in-one-spot.olog` — 48 steps of
  /// jumping without leaving a one-metre square, the recording this constant
  /// spent its whole life waiting for. accelStd at each detected step:
  ///
  ///     real jumping   p05 11.01  p50 14.68  p95 18.12  max 18.38
  ///     fixture @38.0  p05 13.63  p50 14.76  p95 16.23  max 17.60
  ///
  /// The median matches to within 1%. The fixture's spread is narrower, because
  /// a generated dance is more uniform than a person is; treat the tails as
  /// optimistic.
  ///
  /// **The previous value of 8.2 was out by a factor of nearly five**, and its
  /// own comment said so: "STILL A GUESS… no recording of real motion on the
  /// spot exists yet to calibrate it against. Until one does, no threshold
  /// derived from the gap between these two numbers is measured." A threshold
  /// was derived from that gap anyway —
  /// [MotionClassifierConfig.accelStdHardLimit] at 5.0 — and it sat inside the
  /// range of real *walking*, where it destroyed 56 steps across twelve logs
  /// including 8.7 seconds of unbroken straight-line walking. It survived every
  /// regression test in this repository because synthetic dancing at 8.2 reached
  /// only accelStd 5.4, so 5.0 looked like a comfortable separator.
  ///
  /// Raising this alone would not have worked: with the vertical swing
  /// unclamped, accelerometer magnitude folded at free fall and the fixture
  /// saturated near 8.5 whatever this was set to. See `_imuAt`.
  final double inPlaceAmplitude;

  /// Standard deviation of gyro noise, rad/s.
  final double gyroNoise;

  /// Ratio of lateral sway amplitude to forward surge amplitude.
  ///
  /// MEASURED 2026-08-02 on `logs/2026-08-01_183725.olog` by projecting the
  /// gravity-aligned horizontal acceleration onto the phone's own forward axis
  /// and across it, over 118486 samples of a walk carried facing forward — so
  /// "forward" there is the true direction of travel. Median across/along
  /// amplitude ratio **1.10**, and it climbs with coherence:
  ///
  ///     coherence 0.1x  n=12843  ratio 1.012
  ///     coherence 0.3x  n=23640  ratio 1.168
  ///     coherence 0.5x  n= 9071  ratio 1.518
  ///     coherence 0.7x  n= 3482  ratio 1.778
  ///
  /// **This is the number that decides whether the travel estimator can work at
  /// all,** and it says it cannot. Above 1 the most elongated axis of horizontal
  /// acceleration is the side-to-side sway, not the forward surge, so the
  /// principal axis fit lands roughly ninety degrees away from the direction of
  /// travel. Worse, the relationship is monotonic in coherence: selecting the
  /// most linear windows selects the windows where sway dominates hardest, so
  /// the quality gate makes the answer more wrong rather than less.
  ///
  /// The default was 0.667 (forward 0.6, lateral 0.4) — a guess, and inverted.
  /// With it, `MisalignmentEstimator` recovers a carry angle exactly; with the
  /// measured value it does not, and the real log agrees with the measured
  /// value. Tests that need a fixture where the fit *can* find travel must set
  /// this below 1 explicitly and say why.
  final double lateralDominance;

  /// Stride-to-stride variation in how linear the horizontal motion is, as a
  /// fraction. Zero makes every stride identical.
  ///
  /// CALIBRATED 2026-08-02 against the travel-axis coherence measured on
  /// `logs/2026-08-01_183725.olog`: min 0.15, p25 0.24, p50 0.34, p75 0.46,
  /// p95 0.69, max 0.92. A metronomic fixture reproduced the *median* almost
  /// exactly (0.348) while spanning only 0.32-0.42, because with every stride
  /// identical every fitting window is identical too.
  ///
  /// That narrowness is not cosmetic. Coherence is the gate the misalignment
  /// pipeline selects samples with, and the band carrying the signal on the real
  /// walk is 0.60+ (r=0.491, against 0.17-0.21 in every band below it). A
  /// fixture that never reaches 0.60 cannot exercise the gate at all, and one
  /// tuned until it does would be answering a question this codebase set itself.
  /// Matching the measured distribution is the only version of this that is a
  /// measurement rather than a preference.
  ///
  /// Fitted by sweeping against those percentiles. At 1.00 the fixture gives
  /// 0.174 / 0.274 / 0.380 / 0.498 / 0.622 with 7.2% of samples above 0.60,
  /// against the measured 9.7%. Neighbouring values are clearly worse: 0.75
  /// produces almost no top band at all (0.2%), and 1.25 overshoots it more than
  /// twofold (25.2%).
  ///
  /// Refit whenever [lateralDominance] changes — the two interact, and the
  /// earlier fit of 1.25 was made against the old inverted amplitude ratio.
  ///
  /// It models stride-to-stride variation only. Real coherence also varies with
  /// pace, turns and how the phone is held, none of which this reproduces, so a
  /// distribution match is not a claim that the underlying process matches.
  final double gaitVariability;

  /// Heading drift injected into the reported attitude, radians per minute.
  ///
  /// Models the gyro bias that makes unaided dead reckoning diverge, and is the
  /// error the magnetic gate and rendezvous resets exist to bound.
  final double headingDriftRadPerMin;

  /// How lopsided the fore-aft surge is — the heel-strike/push-off asymmetry
  /// the 180-degree resolution reads. See `_imuAt` for the arithmetic and for
  /// why a fixture that authors this asymmetry cannot also prove it is real.
  ///
  /// Set to zero to model a gait with no usable asymmetry, which is what a walk
  /// the skew cannot resolve looks like.
  final double gaitAsymmetry;

  /// Local field strength and dip. Defaults match the values the magnetic gate
  /// expects, so a clean synthetic leg passes it; the anomaly multiplier on each
  /// [WalkLeg] is what pushes samples outside the band.
  final double fieldMagnitudeUt;
  final double fieldDipRad;

  // --- GNSS truth track -----------------------------------------------------

  /// Fix interval. [Duration.zero], the default, emits none.
  ///
  /// Off by default because every existing fixture and regression test was
  /// written against a log with no GPS in it, and a truth track appearing in all
  /// of them unasked would change what those tests are measuring.
  ///
  /// Switched on, this makes the whole comparison exercisable with no phone and
  /// no sky — which matters because the analysis is only trustworthy if it has
  /// been run against a walk whose errors are known in advance. A synthetic loop
  /// with a stated drift rate is exactly that.
  final Duration gpsInterval;

  /// One-sigma scatter added to each fix, metres, and the accuracy the fixes
  /// claim. Reported honestly, so a fix is as good as it says it is — the point
  /// of the synthetic is to check the arithmetic, not to model a bad receiver.
  final double gpsNoiseM;

  /// Where on Earth the synthetic walk happens. Only the latitude really
  /// matters, and only because it sets how many metres a degree of longitude is
  /// worth: a projection bug shows up as an east-west scale error and would be
  /// invisible at the equator.
  final double originLatDeg;
  final double originLonDeg;

  final int seed;

  const SyntheticConfig({
    required this.legs,
    this.stepLengthM = 0.7,
    this.stepRateHz = 1.8,
    this.imuRateHz = 100,
    this.magRateHz = 20,
    this.attitudeRateHz = 50,
    this.accelNoise = 0.15,
    this.walkAmplitude = 2.9,
    this.inPlaceAmplitude = 38.0,
    this.gyroNoise = 0.01,
    this.lateralDominance = 1.10,
    this.gaitVariability = 1.00,
    this.headingDriftRadPerMin = 0.0,
    this.gaitAsymmetry = 0.35,
    this.fieldMagnitudeUt = 45.0,
    this.fieldDipRad = 0.50,
    this.gpsInterval = Duration.zero,
    this.gpsNoiseM = 3.0,
    this.originLatDeg = 19.0760,
    this.originLonDeg = 72.8777,
    this.seed = 42,
  });

  /// A closed rectangular loop that returns exactly to the origin, with a dance
  /// segment in the middle.
  ///
  /// Because the true end position is the true start position, replaying this
  /// gives an unambiguous drift figure: whatever displacement the estimator
  /// reports at the end *is* the error. That is the same measurement the Phase 1
  /// go/no-go gate takes in a real venue, which is why the fixture is shaped this
  /// way rather than as an arbitrary wander.
  /// [carryYawOffsetRad] rotates the phone relative to travel for every leg, so
  /// the same loop can be replayed hand-forward and pocketed. [secondHalfCarry],
  /// when given, applies from the third leg onwards — a phone taken out mid-walk,
  /// which is what the carry-change detector has to notice.
  static SyntheticConfig closedLoop({
    double width = 20,
    double height = 15,
    int seed = 42,
    double headingDriftRadPerMin = 0.0,
    Duration danceDuration = const Duration(minutes: 2),
    double carryYawOffsetRad = 0.0,
    double? secondHalfCarry,
    Duration gpsInterval = Duration.zero,
  }) {
    final late = secondHalfCarry ?? carryYawOffsetRad;
    return SyntheticConfig(
      seed: seed,
      headingDriftRadPerMin: headingDriftRadPerMin,
      gpsInterval: gpsInterval,
      legs: [
        WalkLeg.walk(90, width, carryYawOffsetRad: carryYawOffsetRad),
        WalkLeg.walk(0, height, carryYawOffsetRad: carryYawOffsetRad),
        if (danceDuration > Duration.zero)
          WalkLeg.dance(danceDuration, carryYawOffsetRad: carryYawOffsetRad),
        WalkLeg.walk(270, width, carryYawOffsetRad: late),
        WalkLeg.walk(180, height, carryYawOffsetRad: late),
      ],
    );
  }
}

/// Result of generating a session: the log lines plus the true trajectory.
class SyntheticResult {
  final List<String> lines;

  /// True position at each step, in the session frame. The estimator never sees
  /// this; it is the answer key.
  final List<Vec2> truePath;

  /// True number of translating steps. Steps taken while dancing are excluded,
  /// since they cover no ground.
  final int trueWalkingSteps;

  final Duration duration;

  const SyntheticResult({
    required this.lines,
    required this.truePath,
    required this.trueWalkingSteps,
    required this.duration,
  });

  Vec2 get trueEndPosition => truePath.isEmpty ? Vec2.zero : truePath.last;
}

/// Generates a physically plausible sensor recording for a scripted walk.
///
/// Not a substitute for real data — a real pocket rotates, a real crowd blocks,
/// and a real venue has magnetic geometry no model captures. Its job is narrower
/// and still worth a lot: exercising the full pipeline before any hardware
/// exists, and providing a fixture whose correct answer is known exactly, so a
/// regression in step detection or heading integration fails a test rather than
/// waiting to be noticed on a Friday night.
///
/// Convention: [AttitudeEvent] carries exactly what the platforms deliver — a
/// rotation from the body frame into a gravity-aligned, **right-handed**
/// reference frame with `+z` up and an arbitrary yaw origin. So [Quat.yaw],
/// which counts counter-clockwise about that vertical, is the *negation* of a
/// device heading, which counts clockwise from north.
///
/// This said the opposite until 2026-08-03 — "yaw is the device heading, and the
/// native adapters must convert into this convention" — and that conversion was
/// never written, because on real hardware it cannot be: negating yaw alone
/// leaves the quaternion disagreeing with itself, and mirroring the frame is not
/// a rotation. What it did instead was make every fixture in this repository
/// agree with a reflection in [HeadingTracker.localFromReference], so a mirrored
/// estimator passed the whole suite. See that method.
class SyntheticWalk {
  static SyntheticResult generate(
    SyntheticConfig config, {
    String label = 'synthetic closed loop',
  }) {
    final rng = math.Random(config.seed);
    final sink = MemoryLogSink();
    final recorder = LogRecorder(sink);

    recorder.writeHeader(LogHeader(
      sessionId: 'synthetic-${config.seed}',
      startedAtUnixMs: 0,
      device: 'synthetic',
      label: label,
      capabilities: const DeviceCapabilities(
        platform: 'synthetic',
        hasUwb: false,
        // Matches the Samsung A55: no barometer, so the altitude channel stays
        // dark exactly as it will for most users.
        hasBarometer: false,
      ),
    ));

    final stepPeriodUs = (kMicrosPerSecond / config.stepRateHz).round();
    final imuPeriodUs = (kMicrosPerSecond / config.imuRateHz).round();
    final magPeriodUs = (kMicrosPerSecond / config.magRateHz).round();
    final attPeriodUs = (kMicrosPerSecond / config.attitudeRateHz).round();

    // Build the step schedule first, so sensor generation is a simple sweep.
    final steps = <_ScheduledStep>[];
    var position = Vec2.zero;
    var t = 0;
    final truePath = <Vec2>[position];
    var walkingSteps = 0;

    for (final leg in config.legs) {
      if (leg.dancing) {
        // Dancing: footfalls fire, heading wanders freely, net displacement is
        // zero, and crucially the cadence is *irregular*. Modelling dance as
        // metronomic makes it trivially separable on heading alone and hides
        // whether the classifier's cadence feature works at all.
        final end = t + leg.danceDuration.inMicroseconds;
        while (t < end) {
          final duration = (stepPeriodUs * (0.55 + rng.nextDouble() * 0.9)).round();
          final facing = rng.nextDouble() * 2 * math.pi;
          steps.add(_ScheduledStep(
            t: t,
            index: steps.length,
            lateralScale: _lateralScale(rng, config),
            durationUs: duration,
            position: position,
            heading: facing,
            // The dancer turns; the phone turns with them, so the carry offset
            // rides on top of whatever they are facing rather than replacing it.
            deviceYaw: wrapPi(facing + leg.carryYawOffsetRad),
            devicePitch: leg.carryPitchRad,
            dancing: true,
            magneticAnomaly: leg.magneticAnomaly,
          ));
          t += duration;
          truePath.add(position);
        }
      } else {
        final n = (leg.distanceM / config.stepLengthM).round();
        for (var i = 0; i < n; i++) {
          position = position +
              Vec2(math.sin(leg.headingRad), math.cos(leg.headingRad)) *
                  config.stepLengthM;
          steps.add(_ScheduledStep(
            t: t,
            index: steps.length,
            lateralScale: _lateralScale(rng, config),
            durationUs: stepPeriodUs,
            position: position,
            heading: leg.headingRad,
            deviceYaw: wrapPi(leg.headingRad + leg.carryYawOffsetRad),
            devicePitch: leg.carryPitchRad,
            dancing: false,
            magneticAnomaly: leg.magneticAnomaly,
          ));
          t += stepPeriodUs;
          truePath.add(position);
          walkingSteps++;
        }
      }
    }

    final endTime = t;

    recorder.annotate(LogAnnotation(
      t: 0,
      label: 'ground_truth',
      knownPosition: Vec2.zero,
    ));
    recorder.record(const UserActionEvent(0, action: UserAction.sessionStart));
    recorder.record(const UserActionEvent(0, action: UserAction.calibrationComplete));

    // Sweep the timeline once per sensor, then merge on write. The player sorts
    // by timestamp anyway, so emission order here only affects readability.
    final events = <Event>[];

    for (var ts = 0; ts < endTime; ts += imuPeriodUs) {
      events.add(_imuAt(ts, _stepAt(steps, ts), config, rng));
    }
    for (var ts = 0; ts < endTime; ts += attPeriodUs) {
      events.add(_attitudeAt(ts, _stepAt(steps, ts), config));
    }
    for (var ts = 0; ts < endTime; ts += magPeriodUs) {
      events.add(_magAt(ts, _stepAt(steps, ts), config, rng));
    }

    // The truth track, taken from the same schedule the sensors are generated
    // from. It is the *true* position, uncontaminated by the drift injected into
    // the attitude, which is what makes a synthetic run a genuine check: the
    // comparison has to recover a heading drift rate this file states up front.
    final gpsPeriodUs = config.gpsInterval.inMicroseconds;
    if (gpsPeriodUs > 0) {
      final plane = LocalTangentPlane.at(config.originLatDeg, config.originLonDeg);
      for (var ts = 0; ts < endTime; ts += gpsPeriodUs) {
        events.add(_gpsAt(ts, _stepAt(steps, ts), config, plane, rng));
      }
    }

    events.sort((a, b) => a.t.compareTo(b.t));
    recorder.recordAll(events);

    recorder.annotate(LogAnnotation(
      t: endTime,
      label: 'ground_truth',
      knownPosition: position,
    ));

    return SyntheticResult(
      lines: sink.lines,
      truePath: truePath,
      trueWalkingSteps: walkingSteps,
      duration: Duration(microseconds: endTime),
    );
  }

  /// Finds the step in progress at [ts].
  ///
  /// Binary search rather than division, because dance steps have irregular
  /// durations and a uniform index would silently desynchronise the generated
  /// accelerometer phase from the step schedule.
  static _ScheduledStep _stepAt(List<_ScheduledStep> steps, int ts) {
    if (steps.isEmpty) {
      return const _ScheduledStep(
        t: 0,
        durationUs: 1,
        position: Vec2.zero,
        heading: 0,
        deviceYaw: 0,
        dancing: false,
        magneticAnomaly: 1,
      );
    }
    var lo = 0;
    var hi = steps.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (steps[mid].t <= ts) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return steps[lo];
  }

  /// Accelerometer and gyro for one instant.
  ///
  /// Walking produces a clean near-sinusoidal vertical oscillation at the step
  /// rate with a strong second harmonic at heel strike. Dancing produces larger,
  /// less regular acceleration with no consistent heading — which is exactly the
  /// signature the motion classifier keys on to tell them apart.
  static ImuEvent _imuAt(
    int ts,
    _ScheduledStep step,
    SyntheticConfig config,
    math.Random rng,
  ) {
    // Phase within *this* step, so an irregular dance cadence produces
    // correspondingly irregular acceleration rather than a metronomic signal.
    final elapsed = (ts - step.t).clamp(0, step.durationUs);
    final phase = elapsed / step.durationUs * 2 * math.pi;
    final amplitude = step.dancing ? config.inPlaceAmplitude : config.walkAmplitude;
    final irregularity =
        step.dancing ? (rng.nextDouble() - 0.5) * 0.66 * amplitude : 0.0;

    // Specific force along the body's up axis. Clamped at zero because that is
    // free fall, and an accelerometer cannot read past it: with both feet off
    // the ground the sensor reads nothing, and the reading climbs again only on
    // landing.
    //
    // Unclamped this was a physics bug, and it hid inside the one activity that
    // could expose it. For walking, amplitude 2.9 never comes near kGravity, so
    // the clamp is a no-op and nothing about the walking fixture changes. For
    // motion on the spot the swing exceeds g, the old expression went to about
    // -10 m/s^2, and the accelerometer *magnitude* folded that back up to +10 —
    // turning the quietest part of a jump into one of the loudest. That folding
    // capped the standard deviation the fixture could produce no matter how
    // large [SyntheticConfig.inPlaceAmplitude] was set: 8.2 gave 5.38 and 22.0
    // still only gave 8.57, against 14.68 MEASURED on real jumping.
    //
    // The consequence was not confined to the fixture. It made synthetic dancing
    // permanently gentler than real dancing, which is what allowed
    // [MotionClassifierConfig.accelStdHardLimit] to sit at 5.0 — a value inside
    // the range of real *walking* — and still pass every regression test here.
    final swing = amplitude * math.sin(phase) +
        0.35 * amplitude * math.sin(2 * phase) +
        irregularity;
    final vertical =
        math.max(0.0, kGravity + swing) + _gauss(rng) * config.accelNoise;

    // Lateral sway runs at *half* the step rate: the body falls to one side on
    // the left step and the other on the right, so it completes one cycle per
    // stride while the vertical bounce and forward surge complete one per step.
    //
    // This was previously at the step rate and locked pi/3 behind the surge,
    // which made the two strongly correlated — and a correlated pair fits an
    // ellipse whose major axis is tilted away from *both* contributors. The
    // principal axis came out ~32 degrees off the direction of travel with a
    // coherence high enough to look trustworthy, so the estimator would have
    // been validated against a fixture that disagreed with the truth it was
    // being scored on. At half rate the correlation averages out across the
    // stride and the axis lands on travel.
    // Split so that total horizontal energy is unchanged as the ratio varies,
    // which keeps accelerometer magnitude — and therefore step detection — out
    // of it. 0.48 with a ratio of 1.10 reproduces the 0.6/0.4 total.
    const horizontalShare = 0.48;
    final strideFlip = step.index.isOdd ? math.pi : 0.0;
    final lateral = horizontalShare *
                config.lateralDominance *
                amplitude *
                step.lateralScale *
                math.sin(phase / 2 + strideFlip) +
            _gauss(rng) * config.accelNoise;
    // Fore-aft surge, deliberately *lopsided*. Heel strike brakes the body in a
    // sharp brief spike and push-off restores it over a longer, gentler arc:
    // equal in area, since a walker at steady speed neither gains nor loses
    // velocity over a stride, but different in shape. That difference is the
    // only physical signal that distinguishes forwards from backwards along the
    // travel axis, and `TravelDirectionEstimator` now reads it.
    //
    // A second harmonic in antiphase is the cheapest thing with the right third
    // moment: for `cos(p) - k*cos(2p)` the standardised skew works out at
    // `-0.75k / (0.5 + k^2/2)^1.5`, which at k=0.35 is about -0.62 — inside the
    // -0.50 to -1.02 the real logs measure. Normalised by `sqrt(1 + k^2)` so
    // total surge energy, and therefore step detection, is unchanged.
    //
    // **This asymmetry is authored, so the fixture cannot be evidence that the
    // signal exists in real gait** — that claim rests on the per-log table in
    // [TravelDirectionConfig.resolveDirectionFromSkew] and nothing else. What
    // the fixture tests is the machinery: that a reversed axis is noticed and
    // flipped, and that the carry angle survives past +-90 degrees once it is.
    final k = config.gaitAsymmetry;
    final surge =
        (math.cos(phase) - k * math.cos(2 * phase)) / math.sqrt(1 + k * k);
    final forward =
        horizontalShare * amplitude * surge + _gauss(rng) * config.accelNoise;

    // Body frame: +z up (so gravity reads +g on z, as it must for a frame the
    // pure-yaw quaternion below rotates about z), +y the phone's forward axis,
    // +x its right. This matches `_magAt`, which already puts the field's
    // downward component on -z, and matches the forward axis
    // `TravelDirectionEstimator.deviceForwardBearing` reads as body +y.
    //
    // It was previously `Vec3(lateral, vertical, forward)` — gravity on body y,
    // against a quaternion rotating about z. Rotating one by the other put the
    // forward surge on reference z, which the travel estimator discards, and
    // left gravity oscillating in the supposedly horizontal plane. So the
    // principal-axis fit was measuring vertical bounce, and the estimator had
    // never once seen a physically valid sample. Nothing failed, because every
    // other consumer reads accelerometer *magnitude*, which a permutation of the
    // axes leaves untouched.
    //
    // The travel axis sits at [_ScheduledStep.travelBearingInBody] within this
    // plane, which is zero only when the phone is carried facing forward.
    final beta = step.travelBearingInBody;
    final sinB = math.sin(beta);
    final cosB = math.cos(beta);
    final flat = Vec3(
      forward * sinB + lateral * cosB,
      forward * cosB - lateral * sinB,
      vertical,
    );
    // Into the tilted body frame. Cancels exactly against the pitch composed
    // into the attitude, so a tilted phone reports the same reference-frame
    // motion as a flat one — only its own view of gravity changes.
    final accel = step.pitchQuat.conjugate.rotate(flat);

    // Yaw rate belongs on the axis the attitude rotates about. Unused by the PDR
    // pipeline today, but a gyro-bias estimator would inherit the same trap.
    final yawRate = step.dancing
        ? (rng.nextDouble() - 0.5) * 2.0
        : _gauss(rng) * config.gyroNoise;
    final gyro = Vec3(
      _gauss(rng) * config.gyroNoise,
      _gauss(rng) * config.gyroNoise,
      yawRate,
    );

    return ImuEvent(ts, accel: accel, gyro: gyro);
  }

  static AttitudeEvent _attitudeAt(int ts, _ScheduledStep step, SyntheticConfig config) {
    final minutes = ts / kMicrosPerSecond / 60.0;
    final drift = config.headingDriftRadPerMin * minutes;
    // Device yaw, not travel heading: the attitude describes where the phone is
    // pointing. These are equal only when the phone is carried facing forward.
    final yaw = wrapPi(step.deviceYaw + drift);
    // Negated into the quaternion: `yaw` here is a bearing, clockwise from
    // north, and a right-handed rotation about the reference's upward axis runs
    // the other way. Building it as `+yaw` is what let a mirrored heading
    // pipeline pass every test in this repository.
    final yawQuat = Quat(math.cos(yaw / 2), 0, 0, math.sin(-yaw / 2));
    return AttitudeEvent(
      ts,
      // Yaw then pitch, so that rotating a tilted body reading back out lands in
      // the same reference frame the untilted one did.
      attitude: (yawQuat * step.pitchQuat).normalized(),
      accuracyRad: 0.05,
    );
  }

  /// Magnetometer reading for one instant.
  ///
  /// Earth's field is fixed in the world: north and, in the northern hemisphere,
  /// downwards. What the device measures is that constant vector expressed in a
  /// body frame rotated by the heading, so the device-frame reading is the world
  /// field rotated by *minus* the heading.
  ///
  /// Getting this backwards produces a world-frame field that spins with the
  /// user, which silently destroys the only absolute heading reference the
  /// system has indoors — and does so without any test failing, because the
  /// readings still look perfectly plausible in isolation.
  ///
  /// Under an anomaly the magnitude is scaled well outside Earth's range, which
  /// is what makes such a reading detectably wrong rather than merely noisy.
  static MagEvent _magAt(
    int ts,
    _ScheduledStep step,
    SyntheticConfig config,
    math.Random rng,
  ) {
    final magnitude = config.fieldMagnitudeUt * step.magneticAnomaly;
    // Derived from the dip rather than written as fixed components, so the
    // fixture cannot be left describing a different continent from the gate it
    // is used to test. These were 0.6/0.8 — a 53-degree dip — against a gate
    // expecting 66 and a phone sitting in a 28-degree field.
    final horizontal = magnitude * math.cos(config.fieldDipRad);
    final vertical = magnitude * math.sin(config.fieldDipRad);
    // Device yaw, not travel heading. The magnetometer reads in the body frame,
    // so building it from the travel heading would let the heading tracker learn
    // the direction of travel through the back door — masking the entire effect
    // the carry offset exists to model, and doing so invisibly.
    final h = step.deviceYaw;

    // World field (0, horizontal, -vertical) carried into the body frame by the
    // inverse of the attitude in `_attitudeAt`, then tilted with the phone like
    // every other body-frame reading. That attitude is a rotation of `-h` about
    // the vertical, so its inverse turns the field by `+h` and the east
    // component comes out negative for a phone facing east.
    final flat = Vec3(
      -horizontal * math.sin(h) + _gauss(rng) * 0.5,
      horizontal * math.cos(h) + _gauss(rng) * 0.5,
      -vertical + _gauss(rng) * 0.5,
    );
    return MagEvent(ts, field: step.pitchQuat.conjugate.rotate(flat));
  }

  /// One synthetic GNSS fix at the walker's true position.
  ///
  /// Built from [_ScheduledStep.position] and [_ScheduledStep.heading] — the
  /// *truth*, not the drifted attitude the IMU and magnetometer are generated
  /// from. That separation is the whole value of the fixture: the estimator sees
  /// only the corrupted sensors, the truth track sees only the script, and the
  /// comparison between them has to recover the corruption that was injected.
  ///
  /// Course is withheld during the dance segment. A dancer has a heading but no
  /// course over ground, and a receiver reports none below walking speed — so
  /// supplying one here would hand the carry-angle estimate a clean signal
  /// through a segment where a real walk gives it nothing.
  static GpsEvent _gpsAt(
    int ts,
    _ScheduledStep step,
    SyntheticConfig config,
    LocalTangentPlane plane,
    math.Random rng,
  ) {
    final scattered = Vec2(
      step.position.x + _gauss(rng) * config.gpsNoiseM,
      step.position.y + _gauss(rng) * config.gpsNoiseM,
    );
    final (lat, lon) = plane.unproject(scattered);
    return GpsEvent(
      ts,
      latitude: lat,
      longitude: lon,
      accuracyM: config.gpsNoiseM,
      courseRad: step.dancing ? null : step.heading,
      // Zero while dancing rather than null: a receiver reports a speed there,
      // it is simply too low to resolve a course from, and the comparison's own
      // speed gate is what has to reject it.
      speedMps: step.dancing ? 0.0 : config.stepLengthM * config.stepRateHz,
    );
  }

  /// Per-stride lateral sway multiplier.
  ///
  /// Log-uniform rather than Gaussian: coherence responds to the *ratio* of
  /// lateral to forward energy, so a symmetric spread in the ratio's logarithm
  /// is what produces a spread in coherence resembling the measured one. A
  /// Gaussian on the amplitude piles up against zero and skews the result.
  static double _lateralScale(math.Random rng, SyntheticConfig config) {
    final v = config.gaitVariability;
    if (v <= 0) return 1.0;
    return math.exp((rng.nextDouble() * 2 - 1) * v);
  }

  /// Box-Muller standard normal.
  static double _gauss(math.Random rng) {
    final u1 = 1.0 - rng.nextDouble();
    final u2 = rng.nextDouble();
    return math.sqrt(-2.0 * math.log(u1)) * math.cos(2 * math.pi * u2);
  }
}

class _ScheduledStep {
  final int t;

  /// Index in the schedule. Only its parity is used, to alternate which side the
  /// body sways to — lateral sway runs at half the step rate.
  final int index;

  /// Multiplier on this stride's lateral sway. Drawn once per step at schedule
  /// time rather than per sample, because it models a stride being more or less
  /// linear than the last — not sensor noise.
  final double lateralScale;

  /// How long this step lasts. Constant while walking, randomised while dancing.
  final int durationUs;

  final Vec2 position;

  /// Direction the user is travelling.
  final double heading;

  /// Direction the *phone* is pointing, which is [heading] plus the leg's carry
  /// offset. Kept separate because every sensor reads in the body frame and so
  /// must be built from this, while displacement is built from [heading].
  final double deviceYaw;

  /// Tilt of the phone from flat, radians.
  final double devicePitch;

  final bool dancing;
  final double magneticAnomaly;

  const _ScheduledStep({
    required this.t,
    this.index = 0,
    this.lateralScale = 1.0,
    required this.durationUs,
    required this.position,
    required this.heading,
    required this.deviceYaw,
    this.devicePitch = 0.0,
    required this.dancing,
    required this.magneticAnomaly,
  });

  /// Rotation taking the flat body frame to the tilted one, about body +x.
  ///
  /// Composed onto the attitude and applied inversely to every body-frame sensor
  /// reading, so the reference-frame result is *identical* to the untilted case.
  /// That is the point: tilt must change what the phone measures without
  /// changing where the user is, otherwise it would be testing two things at
  /// once.
  Quat get pitchQuat =>
      Quat(math.cos(devicePitch / 2), math.sin(devicePitch / 2), 0, 0);

  /// Body-frame bearing of the direction of travel: the angle the accelerometer
  /// oscillation sits at within the phone's own horizontal plane.
  double get travelBearingInBody => wrapPi(heading - deviceYaw);
}
