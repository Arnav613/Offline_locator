import 'dart:math' as math;

import '../types.dart';

/// Tunables for turning BLE signal strength into a distance.
///
/// Same provenance rule as [FusionConfig]: every constant says what measured it,
/// or says `STILL A GUESS`. Rather more of the latter here than anywhere else in
/// the project, and for a reason worth stating plainly — nothing below has been
/// scored against a real pair of phones yet, and the reference level in
/// particular is a property of *these two handsets* that no amount of reasoning
/// can supply. See `BleRangeCalibration`, which learns it.
class BleRangeConfig {
  /// Signal strength expected at one metre, dBm.
  ///
  /// The single most device-specific number here. Antenna design, case material
  /// and BLE transmit power move it by 10-15 dB between handsets, and through
  /// the path-loss curve below that is a factor of two to three in distance —
  /// so an uncalibrated pair does not merely read imprecisely, it reads
  /// consistently wrong by a scale factor.
  ///
  /// STILL A GUESS. -55 dBm is mid-range for phone-to-phone BLE at arm's length
  /// and is deliberately on the conservative side of the -50..-60 band, which
  /// makes an uncalibrated estimate read slightly *far* rather than slightly
  /// near — the safe direction, given that everything downstream is arranged to
  /// distrust a reading that pushes the peer away.
  final double refRssiDbm;

  /// Path-loss exponent: how fast signal falls with distance.
  ///
  /// Fixed near free-space and deliberately **not** fitted from data. A fitted
  /// exponent is a tempting idea and a trap: the residual it would be fitting is
  /// mostly body and pocket attenuation, which does not vary with distance at
  /// all, so fitting absorbs a constant loss into the distance model and
  /// mis-scales every subsequent reading. Two phones in open air are close to 2.0.
  final double pathLossExponent;

  /// Residual scatter of the *smoothed* sample about the model, dB.
  ///
  /// Not the scatter of a raw RSSI reading, which is far worse. This is what is
  /// left after the median window below has removed the impulsive part, and it
  /// is the number the reported sigma is built from.
  ///
  /// STILL A GUESS at 4 dB.
  final double rssiSigmaDb;

  /// Samples kept in the smoothing window.
  ///
  /// Five, at the 2 s RSSI cadence `LinkManager` already samples at, is about
  /// ten seconds of history — long enough for the median to have something to
  /// reject with, short enough that a pair walking at 1.5 m/s have not crossed
  /// the window's own width in distance.
  final int windowSize;

  /// Samples older than this are dropped regardless of [windowSize].
  ///
  /// Guards the case the sample count cannot see: a link that stalls and
  /// resumes leaves five perfectly good samples in the buffer describing where
  /// the phones were a minute ago.
  final Duration windowSpan;

  /// Fewest samples that will produce an estimate at all.
  final int minSamples;

  /// Largest spread across the window that is still treated as describing a
  /// distance, dB. See [BleRangeEstimator.spreadDb] for what is measured.
  ///
  /// The stability gate, and the load-bearing one. A window this spread out is
  /// not a noisy measurement of one distance — it is a channel bouncing, or a
  /// phone turning in a hand, and its median is not a distance at all. Refusing
  /// is strictly better than reporting the middle of it with a wide sigma,
  /// because the error in that case is not zero-mean.
  ///
  /// STILL A GUESS at 6 dB.
  final double maxSpreadDb;

  /// Quadratic term in the reported sigma, metres per metre squared.
  ///
  /// The linear term below falls out of the path-loss derivative honestly. This
  /// one is on top of it, and exists because multipath does not scale linearly:
  /// at twenty metres the direct path is one of many arrivals rather than the
  /// dominant one, and the estimate degrades faster than the derivative alone
  /// predicts. Its practical job is to make far readings self-disable by
  /// carrying a sigma too large for the filter to weight, without a hard cutoff
  /// that would make the behaviour discontinuous at some arbitrary metre mark.
  ///
  /// STILL A GUESS at 0.05, which adds 0.05 m at 1 m, 1.25 m at 5 m and 20 m at
  /// 20 m — so beyond about fifteen metres a BLE reading is carrying more
  /// uncertainty than distance.
  final double multipathSigmaPerM2;

  /// Floor on the reported sigma, metres.
  ///
  /// Exists so BLE can never claim to be better than UWB
  /// ([FusionConfig.uwbRangeSigmaM], 0.3 m). Radio signal strength between two
  /// handsets is not a time-of-flight measurement and must not be allowed to
  /// out-vote one in the fusion, however clean the window happens to look.
  final double minSigmaM;

  const BleRangeConfig({
    this.refRssiDbm = -55.0,
    this.pathLossExponent = 2.0,
    this.rssiSigmaDb = 4.0,
    this.windowSize = 5,
    this.windowSpan = const Duration(seconds: 12),
    this.minSamples = 3,
    this.maxSpreadDb = 6.0,
    this.multipathSigmaPerM2 = 0.05,
    this.minSigmaM = 0.3,
  });
}

/// One usable distance estimate derived from signal strength.
///
/// Carries the diagnostics it was computed from, not out of completeness but
/// because a range that turns out to be wrong is otherwise uninvestigable after
/// the fact — the raw samples are gone by the time anyone looks at the log.
class BleRange {
  final Micros t;

  /// Distance implied by the path-loss model, metres.
  final double rangeM;

  /// One-sigma on [rangeM], metres. Grows with the range itself; see
  /// [BleRangeEstimator.add] for the derivation.
  final double sigmaM;

  /// The windowed median this was computed from, dBm.
  final double smoothedRssiDbm;

  /// How spread out the window was, dB. See [BleRangeEstimator.spreadDb].
  final double spreadDb;

  const BleRange({
    required this.t,
    required this.rangeM,
    required this.sigmaM,
    required this.smoothedRssiDbm,
    required this.spreadDb,
  });

  @override
  String toString() => 'BleRange(${rangeM.toStringAsFixed(1)} m '
      '+/- ${sigmaM.toStringAsFixed(1)} m, '
      '${smoothedRssiDbm.toStringAsFixed(0)} dBm, '
      'mad ${spreadDb.toStringAsFixed(1)} dB)';
}

/// Turns a stream of RSSI samples into a distance with an honest uncertainty,
/// or into nothing at all when the signal is not describing a distance.
///
/// ## Why a median and not an EMA
///
/// RSSI error is impulsive, not Gaussian. A hand closing over the antenna, a
/// body passing between, a packet arriving on a bad channel — each produces a
/// single sample tens of dB low while the true distance has not moved. A median
/// rejects such a sample outright; an exponential average smears it across the
/// next several outputs, which is the worst of both, since the estimate is then
/// wrong for longer *and* looks smooth while it is wrong. The EMA is kept, but
/// only as a debug readout ([emaRssiDbm]) so the two can be compared in a log.
///
/// ## Why this reports a sigma rather than a confidence flag
///
/// The filter downstream weights by variance, so the useful thing to hand it is
/// the variance. With `d = 10^((P0 - P) / 10n)`, `dd/dP = -d ln10 / (10n)`, so
/// the distance error scales with the distance: at n = 2 and 4 dB of scatter
/// that is about 0.46 d, or half a metre at one metre and nine metres at twenty.
/// A far reading therefore stops mattering to the filter on its own, without a
/// threshold anywhere deciding it should.
class BleRangeEstimator {
  final BleRangeConfig config;

  BleRangeEstimator({BleRangeConfig? config, double? refRssiDbm})
      : config = config ?? const BleRangeConfig(),
        refRssiDbm = refRssiDbm ?? (config ?? const BleRangeConfig()).refRssiDbm;


  final List<Micros> _times = <Micros>[];
  final List<double> _rssi = <double>[];

  double? _median;
  double? _spread;
  double? _ema;
  bool _stable = false;

  /// Reference level in use, dBm. Settable so a learned per-pair calibration can
  /// replace the default mid-session without rebuilding the estimator and
  /// throwing away the window with it.
  double refRssiDbm;

  /// Windowed median of the samples currently held, dBm, or null if empty.
  double? get smoothedRssiDbm => _median;

  /// How spread out the window is, dB: the largest absolute deviation from the
  /// median once the single worst sample has been discounted. Null if empty.
  ///
  /// Deliberately not the median absolute deviation, which is degenerate on
  /// exactly the window that most needs catching. A channel alternating between
  /// blocked and clear — the commonest real instability, a body swinging in and
  /// out of the path as someone walks — gives deviations of `[0, 0, 0, 30, 30]`,
  /// whose *median* is zero. MAD would call that flapping window perfectly
  /// stable and hand its median on as a distance. Dropping one sample and taking
  /// the worst of the rest tolerates the single dropout the median is there to
  /// absorb, and nothing beyond it.
  double? get spreadDb => _spread;

  /// Exponential average, dBm. Diagnostic only — see the class comment.
  double? get emaRssiDbm => _ema;

  int get sampleCount => _times.length;

  /// Whether the last window was tight enough to describe a distance. False
  /// while the window is short, so callers wanting corroboration can test this
  /// alone rather than testing the count as well.
  bool get stable => _stable && _times.length >= config.minSamples;

  /// Feeds one sample and returns the resulting estimate, or null when the
  /// window is too short, too spread out, or empty.
  ///
  /// Returning null rather than a wide estimate is deliberate: an unstable
  /// window's error is not zero-mean, and the fusion has no way to represent
  /// "biased by an unknown amount in an unknown direction" other than by not
  /// being told.
  BleRange? add(Micros t, int rssi) {
    _times.add(t);
    _rssi.add(rssi.toDouble());

    // Age out first, so a resumed link cannot be answered from the samples it
    // stalled with, then trim to length.
    final oldest = t - config.windowSpan.inMicroseconds;
    while (_times.isNotEmpty && _times.first < oldest) {
      _times.removeAt(0);
      _rssi.removeAt(0);
    }
    while (_times.length > config.windowSize) {
      _times.removeAt(0);
      _rssi.removeAt(0);
    }

    final ema = _ema;
    _ema = ema == null ? rssi.toDouble() : ema + 0.4 * (rssi - ema);

    final median = _medianOf(_rssi);
    _median = median;
    final spread = _spreadOf(_rssi, median);
    _spread = spread;
    _stable = spread <= config.maxSpreadDb;

    if (_times.length < config.minSamples) return null;
    if (!_stable) return null;

    final n = config.pathLossExponent;
    final rangeM = math.pow(10, (refRssiDbm - median) / (10 * n)).toDouble();
    if (!rangeM.isFinite || rangeM <= 0) return null;

    // Linear term from the model derivative, quadratic term for multipath; added
    // in quadrature because they are independent error mechanisms.
    final linear = rangeM * (math.ln10 / (10 * n)) * config.rssiSigmaDb;
    final quadratic = config.multipathSigmaPerM2 * rangeM * rangeM;
    final sigmaM = math.max(
      config.minSigmaM,
      math.sqrt(linear * linear + quadratic * quadratic),
    );
    if (!sigmaM.isFinite) return null;

    return BleRange(
      t: t,
      rangeM: rangeM,
      sigmaM: sigmaM,
      smoothedRssiDbm: median,
      spreadDb: spread,
    );
  }

  /// Drops the window. Called on a disconnect: a fresh connection is a fresh
  /// channel, possibly on different frequencies with a different antenna
  /// orientation, and averaging across the gap would blend two of them.
  void reset() {
    _times.clear();
    _rssi.clear();
    _median = null;
    _spread = null;
    _ema = null;
    _stable = false;
  }

  /// Worst absolute deviation from [median] once the single largest is dropped.
  ///
  /// The one dropped sample is the whole point: it is the allowance for the
  /// impulsive dropout the median exists to reject, and dropping exactly one
  /// means anything systematic — two bad samples in five — still registers.
  static double _spreadOf(List<double> values, double median) {
    if (values.length < 2) return 0;
    final deviations = [for (final v in values) (v - median).abs()]..sort();
    return deviations[deviations.length - 2];
  }

  static double _medianOf(List<double> values) {
    if (values.isEmpty) return 0;
    final sorted = List<double>.of(values)..sort();
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) return sorted[mid];
    return (sorted[mid - 1] + sorted[mid]) * 0.5;
  }
}
