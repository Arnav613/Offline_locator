import 'dart:collection';
import 'dart:math' as math;

import '../model.dart';
import '../types.dart';
import 'pdr_config.dart';
import 'step_detector.dart';

/// The feature vector behind a classification, exposed for the debug screen and
/// for tuning against recorded logs.
class MotionFeatures {
  /// Standard deviation of accelerometer magnitude, m/s^2.
  final double accelStd;

  /// Mean steps per second over the window.
  final double cadenceHz;

  /// Spread of step intervals as a fraction of the mean. Walking is metronomic;
  /// dancing is not.
  final double cadenceIrregularity;

  /// Circular standard deviation of per-step heading, radians. Null when no
  /// heading is available yet.
  final double? headingSpread;

  /// Rate of barometric change, Pa/s. Null without a barometer.
  final double? pressureRate;

  final int stepsInWindow;

  const MotionFeatures({
    required this.accelStd,
    required this.cadenceHz,
    required this.cadenceIrregularity,
    required this.stepsInWindow,
    this.headingSpread,
    this.pressureRate,
  });

  @override
  String toString() => 'MotionFeatures(std=${accelStd.toStringAsFixed(2)}, '
      'cadence=${cadenceHz.toStringAsFixed(2)}Hz, '
      'irreg=${cadenceIrregularity.toStringAsFixed(2)}, '
      'headingSpread=${headingSpread?.toStringAsFixed(2) ?? "-"}, '
      'steps=$stepsInWindow)';
}

/// Decides whether detected footfalls are actually carrying the user anywhere.
///
/// This exists because a step detector cannot tell the difference between
/// crossing a room and bouncing on the spot, and in a club the second one
/// dominates the night. Without this, forty minutes of dancing injects several
/// hundred metres of displacement into a venue twenty-five metres across, and
/// every estimate downstream is worthless.
///
/// Motion on the spot is identified by agreement across three independent
/// features rather than any single threshold. That matters at the boundaries:
/// turning a corner briefly looks like heading chaos, and pushing through a
/// crowd briefly looks like violent acceleration, but neither trips two features
/// at once. Requiring agreement is what stops ordinary walking from being
/// discarded.
///
/// The output is [travelConfidence], a fraction, not a verdict. The previous
/// version gated displacement on a boolean and added hysteresis so that leaving
/// a dancefloor took more than a momentary lull. On a real fifteen-minute walk
/// that hysteresis was a trap: one window grazed the decisive acceleration
/// threshold, the state latched, and because ordinary hand-carried walking sits
/// permanently above the exit threshold it could never release. 62% of the walk
/// was discarded. A fraction has no state to latch.
class MotionClassifier {
  /// Steps in the window at which a gait is considered fully established.
  ///
  /// Below this a step is believed *in proportion*, not discarded. MEASURED
  /// 2026-08-02: as a cliff this was the single largest source of lost walking
  /// across the sixteen logs — 71 steps on the twelve walking logs, more than
  /// the notorious acceleration limit cost. It fires once at the start of every
  /// burst of walking, so on indoor back-and-forth legs it lands once per
  /// turnaround, and it always subtracts. That makes it a systematic shortfall
  /// in distance rather than noise that averages out.
  static const int _minStepsForTravel = 3;

  /// Steps below which there is no gait to measure at all.
  ///
  /// One step gives no interval, so cadence is unavailable and there is nothing
  /// to sanity-check the footfall against. Two is the first count at which the
  /// window says anything, and it is where partial credit starts.
  static const int _minStepsForAnyTravel = 2;

  final MotionClassifierConfig config;

  MotionClassifier({MotionClassifierConfig? config})
      : config = config ?? const MotionClassifierConfig();

  final Queue<_WindowedStep> _steps = Queue();

  double _accelStd = 0;
  Micros _now = 0;

  double? _lastPressure;
  Micros? _lastPressureTime;
  double? _pressureRate;

  MotionState _state = MotionState.unknown;
  MotionFeatures? _features;
  double _travelConfidence = 0;

  MotionState get state => _state;
  MotionFeatures? get features => _features;

  /// What fraction of a step detected right now is believed to have carried the
  /// user somewhere, in [0, 1].
  ///
  /// Step length is scaled by this rather than gated on it. The difference
  /// matters: the previous boolean gate, combined with hysteresis, let a single
  /// ambiguous window latch "not travelling" and then refuse to release,
  /// deleting 62% of a real fifteen-minute walk. A fraction cannot latch, and a
  /// marginal window costs a few percent of one step instead of four minutes of
  /// travel.
  double get travelConfidence => _travelConfidence;

  /// Records a detected step, with the device heading at that moment if known.
  ///
  /// Reclassifies immediately, so that a step is judged by a window that
  /// includes itself. Without this the first steps of a burst of dancing are
  /// scored against the walking that preceded them and their displacement is
  /// accepted before the classifier catches up.
  void addStep(Step step, {double? heading}) {
    _steps.addLast(_WindowedStep(step, heading));
    _now = math.max(_now, step.t);
    _trim();
    _reclassify();
  }

  /// Feeds the rolling accelerometer standard deviation, which the step detector
  /// already computes for its adaptive threshold.
  void updateAccel({required double accelStd, required Micros t}) {
    _accelStd = accelStd;
    if (t > _now) _now = t;
    _trim();
    _reclassify();
  }

  /// Feeds barometric pressure, where the device has a barometer. Only used to
  /// separate stairs and lifts from level walking.
  void updatePressure({required double pressurePa, required Micros t}) {
    final lastP = _lastPressure;
    final lastT = _lastPressureTime;
    if (lastP != null && lastT != null && t > lastT) {
      final dt = (t - lastT) / kMicrosPerSecond;
      if (dt > 0.05) {
        final rate = (pressurePa - lastP) / dt;
        // Lightly smoothed: raw barometer readings are noisy enough that a
        // single sample pair would flap between level and stairs.
        _pressureRate = _pressureRate == null ? rate : _pressureRate! * 0.7 + rate * 0.3;
        _lastPressure = pressurePa;
        _lastPressureTime = t;
      }
    } else {
      _lastPressure = pressurePa;
      _lastPressureTime = t;
    }
  }

  void _trim() {
    final cutoff = _now - config.window.inMicroseconds;
    while (_steps.isNotEmpty && _steps.first.step.t < cutoff) {
      _steps.removeFirst();
    }
  }

  void _reclassify() {
    final features = _computeFeatures();
    _features = features;
    _travelConfidence = _confidenceFor(features);
    _state = _decide(features, _travelConfidence);
  }

  MotionFeatures _computeFeatures() {
    final intervals = _steps
        .map((s) => s.step.interval)
        .whereType<Duration>()
        .map((d) => d.inMicroseconds / kMicrosPerSecond)
        .toList();

    var cadence = 0.0;
    var irregularity = 0.0;
    if (intervals.isNotEmpty) {
      final mean = intervals.reduce((a, b) => a + b) / intervals.length;
      cadence = mean > 0 ? 1 / mean : 0;
      if (intervals.length >= 2 && mean > 0) {
        final variance = intervals
                .map((x) => (x - mean) * (x - mean))
                .reduce((a, b) => a + b) /
            intervals.length;
        irregularity = math.sqrt(variance) / mean;
      }
    }

    return MotionFeatures(
      accelStd: _accelStd,
      cadenceHz: cadence,
      cadenceIrregularity: irregularity,
      headingSpread: _headingSpread(),
      pressureRate: _pressureRate,
      stepsInWindow: _steps.length,
    );
  }

  /// Circular standard deviation of per-step heading.
  ///
  /// Headings are angles, so an ordinary standard deviation is wrong: 359 and 1
  /// degrees are two degrees apart, not 358. Averaging unit vectors and taking
  /// the resultant length handles the wraparound correctly.
  double? _headingSpread() {
    final headings = _steps.map((s) => s.heading).whereType<double>().toList();
    if (headings.length < 3) return null;

    var sumSin = 0.0;
    var sumCos = 0.0;
    for (final h in headings) {
      sumSin += math.sin(h);
      sumCos += math.cos(h);
    }
    final r = math.sqrt(sumSin * sumSin + sumCos * sumCos) / headings.length;
    if (r <= 1e-9) return math.pi;
    if (r >= 1.0) return 0.0;
    return math.sqrt(-2 * math.log(r));
  }

  /// How much of this step to believe, as a continuous version of the old
  /// two-out-of-three vote.
  ///
  /// Each feature contributes a *doubt* between 0 and 1 instead of a yes/no
  /// vote, and two full doubts are needed to reject a step outright. That
  /// preserves the reason the vote existed — any one signal alone is a normal
  /// part of walking, since rounding a corner spreads heading, shouldering
  /// through a crowd spikes acceleration and a hesitant step upsets cadence —
  /// while removing the cliff edge at each threshold.
  double _confidenceFor(MotionFeatures f) {
    // Standing still is unambiguous and takes priority: whatever the step
    // detector thought it saw at this acceleration level was noise.
    if (f.accelStd < config.stillAccelStd) return 0;

    // One step is not a gait: no interval, so no cadence, so nothing to check
    // the footfall against. Believing it would let displacement accumulate on no
    // evidence at all.
    if (f.stepsInWindow < _minStepsForAnyTravel) return 0;

    // Climbing stairs genuinely carries you horizontally as well as vertically,
    // and its gait is irregular enough to look doubtful on every other feature.
    final rate = f.pressureRate;
    if (rate != null && rate.abs() > config.stairsPressureRate) return 1;

    // Sustained violent motion is decisive without a second opinion, because it
    // is the only feature that sees motion on the spot — jumping holds a heading
    // and keeps a beat, so neither of the other two notices it. See
    // [MotionClassifierConfig.accelStdHardLimit] for the measured separation.
    if (f.accelStd > config.accelStdHardLimit) return 0;

    // A cadence no human produces is decisive rather than merely doubtful,
    // because it is not evidence about the *activity* at all — it means the step
    // detector is mistiming footfalls, and a mistimed footfall has no length
    // worth trusting. Demoting the *upper* bound to a partial doubt measurably
    // hurt: on the 2026-08-01 walk it let 17 artefact steps back in and moved
    // closed-loop error at the middle mark from 20.1 m to 23.4 m.
    //
    // The lower bound is a different claim and is graded below, because
    // accelerating out of a standing stop genuinely passes through sub-1 Hz.
    if (f.cadenceHz > config.maxWalkCadence) return 0;
    if (f.cadenceHz < config.minWalkCadenceFloor) return 0;

    var doubt = _ramp(f.accelStd, config.accelStdSoftLimit, config.accelStdHardLimit);
    doubt += _ramp(f.cadenceIrregularity, config.maxCadenceIrregularity,
        config.maxCadenceIrregularity * 2);
    final spread = f.headingSpread;
    if (spread != null) {
      doubt += _ramp(spread, config.maxHeadingSpread, config.maxHeadingSpread * 2);
    }
    // Doubt rising as cadence falls away from a walking pace, mirroring the
    // ramps above. Like every other single feature this cannot convict alone —
    // two full doubts are still needed — which is exactly the intent: a slow
    // first step out of a stop is a real step covering real ground, and its
    // length comes from the bounce amplitude, not from the cadence.
    doubt += _rampDown(
        f.cadenceHz, config.minWalkCadence, config.minWalkCadenceFloor);

    // Scaled by how established the gait is. A step seen with only two others in
    // the window is not disbelieved, it is believed in proportion — and the
    // portion withheld is charged to positional variance by [PdrEngine] rather
    // than quietly dropped, so a partial step widens the confidence cone instead
    // of silently shortening the walk.
    final established =
        (f.stepsInWindow / _minStepsForTravel).clamp(0.0, 1.0);

    return (2 - doubt).clamp(0.0, 1.0) * established;
  }

  MotionState _decide(MotionFeatures f, double confidence) {
    if (f.accelStd < config.stillAccelStd) return MotionState.still;
    if (f.stepsInWindow < _minStepsForAnyTravel) return MotionState.unknown;

    final rate = f.pressureRate;
    if (rate != null && rate.abs() > config.stairsPressureRate) {
      return MotionState.stairs;
    }

    // Footfalls that are not carrying the user anywhere. Whether that is dancing,
    // marching on the spot or shuffling in a queue is not a distinction the
    // estimator has any use for.
    return confidence <= 0 ? MotionState.inPlace : MotionState.walking;
  }

  /// 0 below [lo], 1 above [hi], linear between.
  static double _ramp(double v, double lo, double hi) {
    if (v <= lo) return 0;
    if (v >= hi || hi <= lo) return 1;
    return (v - lo) / (hi - lo);
  }

  /// [_ramp] pointing the other way: 0 above [hi], 1 below [lo], linear between.
  /// For features where the doubt grows as the value *falls*.
  static double _rampDown(double v, double hi, double lo) {
    if (v >= hi) return 0;
    if (v <= lo || hi <= lo) return 1;
    return (hi - v) / (hi - lo);
  }

  void reset() {
    _steps.clear();
    _accelStd = 0;
    _lastPressure = null;
    _lastPressureTime = null;
    _pressureRate = null;
    _state = MotionState.unknown;
    _features = null;
    _travelConfidence = 0;
  }
}

class _WindowedStep {
  final Step step;
  final double? heading;

  const _WindowedStep(this.step, this.heading);
}
