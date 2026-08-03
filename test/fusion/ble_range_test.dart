import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/fusion/ble_range.dart';
import 'package:offline_location/core/types.dart';

Micros _sec(double s) => (s * kMicrosPerSecond).round();

void main() {
  const cfg = BleRangeConfig();

  BleRangeEstimator estimator({BleRangeConfig? config}) =>
      BleRangeEstimator(config: config ?? cfg);

  /// Feeds [n] copies of [rssi] at the 2 s link cadence and returns the last
  /// result, so a test can state a steady-state expectation in one line.
  BleRange? steady(BleRangeEstimator e, int rssi, {int n = 5, double from = 0}) {
    BleRange? last;
    for (var i = 0; i < n; i++) {
      last = e.add(_sec(from + i * 2.0), rssi);
    }
    return last;
  }

  group('the path-loss model', () {
    test('reads exactly one metre at the reference level', () {
      final r = steady(estimator(), cfg.refRssiDbm.round());
      expect(r, isNotNull);
      expect(r!.rangeM, closeTo(1.0, 0.01),
          reason: 'the reference level is defined as the signal at 1 m');
    });

    test('doubles the distance every 6 dB at the free-space exponent', () {
      final r = steady(estimator(), (cfg.refRssiDbm - 6.02).round());
      expect(r!.rangeM, closeTo(2.0, 0.05),
          reason: 'inverse-square loss is 6 dB per doubling');
    });

    test('is monotonic: a weaker signal is never a nearer phone', () {
      var previous = 0.0;
      for (final rssi in [-40, -50, -60, -70, -80]) {
        final r = steady(estimator(), rssi);
        expect(r, isNotNull);
        expect(r!.rangeM, greaterThan(previous));
        previous = r.rangeM;
      }
    });

    test('a learned reference shifts the whole curve', () {
      final e = estimator()..refRssiDbm = -48.98;
      final r = steady(e, -55);
      expect(r!.rangeM, closeTo(2.0, 0.05),
          reason: 'a pair that is 6 dB louder at 1 m puts the same reading twice as far out');
    });
  });

  group('the reported sigma', () {
    test('grows with the range, because the model derivative does', () {
      final near = steady(estimator(), cfg.refRssiDbm.round())!;
      final far = steady(estimator(), (cfg.refRssiDbm - 12).round())!;
      expect(far.rangeM, greaterThan(near.rangeM));
      expect(far.sigmaM, greaterThan(near.sigmaM * 2),
          reason: 'four times the distance is at least four times the error');
    });

    test('never claims to beat UWB', () {
      final r = steady(estimator(), -20);
      expect(r!.sigmaM, greaterThanOrEqualTo(cfg.minSigmaM),
          reason: 'signal strength is not a time-of-flight measurement');
    });

    test('carries more uncertainty than distance once far out', () {
      final r = steady(estimator(), (cfg.refRssiDbm - 26).round());
      expect(r!.rangeM, greaterThan(15));
      expect(r.sigmaM, greaterThan(r.rangeM),
          reason: 'a far reading must self-disable rather than be cut off');
    });
  });

  group('smoothing', () {
    test('rejects a single dropout outright', () {
      final clean = estimator();
      final impulse = estimator();
      for (final r in [-55, -55, -55, -55, -55]) {
        clean.add(_sec(0), r);
      }
      var t = 0.0;
      for (final r in [-55, -55, -95, -55, -55]) {
        impulse.add(_sec(t), r);
        t += 2;
      }
      final cleanRange = steady(estimator(), -55)!.rangeM;
      final impulseRange = impulse.add(_sec(t), -55)!.rangeM;
      expect(impulseRange, closeTo(cleanRange, cleanRange * 0.05),
          reason: 'a hand over the antenna for one sample is not four metres of walking');
    });

    test('refuses an unstable window however many samples arrive', () {
      final e = estimator();
      BleRange? last;
      for (var i = 0; i < 12; i++) {
        last = e.add(_sec(i * 2.0), i.isEven ? -45 : -75);
      }
      expect(last, isNull);
      expect(e.stable, isFalse,
          reason: 'a channel that is bouncing has no median that is a distance');
    });

    test('a bimodal window is not mistaken for a stable one', () {
      // The trap the median absolute deviation walks into: deviations of
      // [0, 0, 0, 30, 30] have a median of zero, so MAD calls a body swinging
      // in and out of the path perfectly steady.
      final e = estimator();
      BleRange? last;
      for (final sample in [-45, -45, -45, -75, -75]) {
        last = e.add(_sec(e.sampleCount * 2.0), sample);
      }
      expect(last, isNull);
      expect(e.spreadDb, greaterThan(cfg.maxSpreadDb));
    });
  });

  group('the window', () {
    test('says nothing until it has enough samples', () {
      final e = estimator();
      expect(e.add(_sec(0), -55), isNull);
      expect(e.add(_sec(2), -55), isNull);
      expect(e.add(_sec(4), -55), isNotNull, reason: 'minSamples is 3');
    });

    test('ages out samples from before a stall', () {
      final e = estimator();
      steady(e, -55);
      final afterGap = e.add(_sec(120), -55);
      expect(afterGap, isNull,
          reason: 'samples from two minutes ago do not describe where the phones are now');
      expect(e.sampleCount, 1);
    });

    test('a disconnect drops the window', () {
      final e = estimator();
      steady(e, -55);
      e.reset();
      expect(e.sampleCount, 0);
      expect(e.smoothedRssiDbm, isNull);
      expect(e.add(_sec(100), -55), isNull,
          reason: 'a fresh connection is a fresh channel');
    });
  });
}
