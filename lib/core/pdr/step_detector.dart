import 'dart:collection';
import 'dart:math' as math;

import '../events.dart';
import '../types.dart';
import 'pdr_config.dart';

/// One detected footfall.
class Step {
  /// Timestamp of the acceleration peak, which is the moment the foot lands.
  final Micros t;

  /// Peak and trough of the filtered accelerometer magnitude across this step.
  final double peakAccel;
  final double troughAccel;

  /// Time since the previous step, or null for the first one.
  final Duration? interval;

  const Step({
    required this.t,
    required this.peakAccel,
    required this.troughAccel,
    this.interval,
  });

  /// Vertical bounce amplitude, m/s^2. Weinberg's step-length estimator is a
  /// function of this: a longer stride bounces the body further.
  double get amplitude => math.max(0.0, peakAccel - troughAccel);

  /// Steps per second implied by [interval].
  double? get cadenceHz {
    final i = interval;
    if (i == null || i.inMicroseconds <= 0) return null;
    return kMicrosPerSecond / i.inMicroseconds;
  }

  @override
  String toString() => 'Step(t=${(t / kMicrosPerSecond).toStringAsFixed(2)}s, '
      'amp=${amplitude.toStringAsFixed(2)})';
}

/// Detects footfalls from accelerometer magnitude.
///
/// Works on the magnitude rather than any single axis, so it does not care how
/// the phone is oriented — which matters because it will spend the night in a
/// pocket, rotating freely.
///
/// The threshold adapts to the signal because amplitude depends entirely on
/// carriage: a phone in a coat pocket sees a fraction of what one in a hand does,
/// and a fixed threshold tuned for one misses every step of the other.
///
/// Note that this deliberately detects *footfalls*, not *travel*. Someone
/// bouncing on the spot produces a textbook step signal. Separating the two is
/// the motion classifier's job, and is why nothing here tries to be clever about
/// rejecting dancing.
class StepDetector {
  final StepDetectorConfig config;

  StepDetector({StepDetectorConfig? config})
      : config = config ?? const StepDetectorConfig();

  // Two cascaded time-aware exponential filters approximate a second-order
  // low pass. Time-aware because real sensor delivery jitters and drops
  // samples, and fixed IIR coefficients would quietly mistune whenever it did.
  double? _lp1;
  double? _lp2;
  Micros? _lastSampleTime;

  /// Statistics on the *filtered* signal, driving the adaptive threshold.
  final _RollingStats _filtered = _RollingStats();

  /// Statistics on the *raw* signal, for the motion classifier.
  ///
  /// Deliberately separate. The low-pass filter exists to make peaks clean
  /// enough to time, and in doing so it strips out the high-frequency energy
  /// that is precisely what separates dancing from walking. Handing the
  /// classifier the filtered variance throws away its best feature — measured on
  /// the synthetic fixture, filtering compresses the walk/dance separation from
  /// roughly 3x down to under 3x of a much smaller number.
  final _RollingStats _raw = _RollingStats();

  bool _armed = false;
  double _peak = 0;
  Micros _peakTime = 0;
  double _trough = double.infinity;
  Micros? _lastStepTime;

  int _stepCount = 0;

  int get stepCount => _stepCount;

  /// Filtered accelerometer magnitude, for the debug screen.
  double? get filteredMagnitude => _lp2;

  /// Current adaptive threshold, or null before the window has filled.
  double? get threshold {
    if (_filtered.count < 8) return null;
    return _filtered.mean +
        math.max(config.thresholdK * _filtered.stdDev, config.minProminence);
  }

  /// Feeds one IMU sample. Returns a [Step] on the sample where a footfall is
  /// confirmed, otherwise null.
  Step? update(ImuEvent sample) {
    final magnitude = sample.accel.norm;
    final t = sample.t;

    final dt = _lastSampleTime == null
        ? 0.0
        : (t - _lastSampleTime!) / kMicrosPerSecond;
    _lastSampleTime = t;

    // Guard against a non-advancing or absurd timestamp: an out-of-order sample
    // must not be able to reset the filter state.
    if (dt < 0 || dt > 1.0) {
      _lp1 ??= magnitude;
      _lp2 ??= magnitude;
      return null;
    }

    final alpha = _lp1 == null ? 1.0 : 1 - math.exp(-dt / config.lowPassTau);
    _lp1 = _lp1 == null ? magnitude : _lp1! + alpha * (magnitude - _lp1!);
    _lp2 = _lp2 == null ? _lp1! : _lp2! + alpha * (_lp1! - _lp2!);

    final filtered = _lp2!;
    _filtered.push(t, filtered, config.statsWindow);
    _raw.push(t, magnitude, config.statsWindow);

    final th = threshold;
    if (th == null) return null;

    final mean = _filtered.mean;

    // Track the trough while below the threshold; it pairs with the next peak
    // to give the bounce amplitude Weinberg's estimator needs.
    if (!_armed && filtered < _trough) _trough = filtered;

    if (!_armed && filtered > th) {
      _armed = true;
      _peak = filtered;
      _peakTime = t;
      return null;
    }

    if (_armed) {
      if (filtered > _peak) {
        _peak = filtered;
        _peakTime = t;
      }
      // The step is confirmed on the way back down through the mean, not on the
      // way up, so that the true peak has been seen before it is timestamped.
      if (filtered < mean) {
        _armed = false;
        return _emit();
      }
    }

    return null;
  }

  Step? _emit() {
    final peakTime = _peakTime;
    final last = _lastStepTime;

    if (last != null) {
      final gap = peakTime - last;
      if (gap < config.refractory.inMicroseconds) {
        // Same footfall counted twice, usually a double-humped heel strike.
        _resetPeakTracking();
        return null;
      }
    }

    final interval = last == null ? null : Duration(microseconds: peakTime - last);
    final trough = _trough.isFinite ? _trough : _peak;

    final step = Step(
      t: peakTime,
      peakAccel: _peak,
      troughAccel: trough,
      // A gap longer than maxStepInterval means the gait was broken, so the
      // interval is not a cadence measurement and reporting it would corrupt
      // the classifier's regularity feature.
      interval: interval != null && interval <= config.maxStepInterval ? interval : null,
    );

    _lastStepTime = peakTime;
    _stepCount++;
    _resetPeakTracking();
    return step;
  }

  void _resetPeakTracking() {
    _peak = 0;
    _trough = double.infinity;
  }

  /// Standard deviation of *raw* accelerometer magnitude over the current
  /// window. The motion classifier's primary feature for separating still,
  /// walking and dancing.
  double get accelStdDev => _raw.stdDev;

  void reset() {
    _lp1 = null;
    _lp2 = null;
    _lastSampleTime = null;
    _filtered.clear();
    _raw.clear();
    _armed = false;
    _lastStepTime = null;
    _stepCount = 0;
    _resetPeakTracking();
  }
}

/// Running mean and standard deviation over a time-bounded window.
class _RollingStats {
  final Queue<(Micros, double)> _window = Queue();
  double _sum = 0;
  double _sumSq = 0;

  int get count => _window.length;

  double get mean => _window.isEmpty ? 0 : _sum / _window.length;

  double get stdDev {
    final n = _window.length;
    if (n < 2) return 0;
    final m = _sum / n;
    // Clamped because accumulated floating-point error in the running sums can
    // drive this marginally negative when the signal is nearly constant.
    return math.sqrt(math.max(0.0, _sumSq / n - m * m));
  }

  void push(Micros t, double value, Duration window) {
    _window.addLast((t, value));
    _sum += value;
    _sumSq += value * value;

    final cutoff = t - window.inMicroseconds;
    while (_window.isNotEmpty && _window.first.$1 < cutoff) {
      final (_, v) = _window.removeFirst();
      _sum -= v;
      _sumSq -= v * v;
    }
  }

  void clear() {
    _window.clear();
    _sum = 0;
    _sumSq = 0;
  }
}
