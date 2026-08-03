import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/platform/sensor_batch.dart';

/// Builds a payload shaped like the one the native adapters send.
Map<Object?, Object?> batch({
  List<int> imuT = const [],
  List<double> imuV = const [],
  List<int> magT = const [],
  List<double> magV = const [],
  List<double>? magB,
  List<int> attT = const [],
  List<double> attV = const [],
  List<double>? attA,
  List<int> baroT = const [],
  List<double> baroV = const [],
  List<int> gpsT = const [],
  List<double> gpsV = const [],
  int? dropped,
}) =>
    {
      if (imuT.isNotEmpty) 'imuT': Int64List.fromList(imuT),
      if (imuT.isNotEmpty) 'imuV': Float64List.fromList(imuV),
      if (magT.isNotEmpty) 'magT': Int64List.fromList(magT),
      if (magT.isNotEmpty) 'magV': Float64List.fromList(magV),
      if (magB != null) 'magB': Float64List.fromList(magB),
      if (attT.isNotEmpty) 'attT': Int64List.fromList(attT),
      if (attT.isNotEmpty) 'attV': Float64List.fromList(attV),
      if (attA != null) 'attA': Float64List.fromList(attA),
      if (baroT.isNotEmpty) 'baroT': Int64List.fromList(baroT),
      if (baroT.isNotEmpty) 'baroV': Float64List.fromList(baroV),
      if (gpsT.isNotEmpty) 'gpsT': Int64List.fromList(gpsT),
      if (gpsT.isNotEmpty) 'gpsV': Float64List.fromList(gpsV),
      'drop': ?dropped,
    };

void main() {
  group('decodeSensorBatch', () {
    test('an empty batch decodes to nothing', () {
      final decoded = decodeSensorBatch({});
      expect(decoded.events, isEmpty);
      expect(decoded.droppedSamples, 0);
    });

    test('splits the IMU stride into accel and gyro', () {
      final decoded = decodeSensorBatch(batch(
        imuT: [1000, 2000],
        imuV: [
          0.1, 0.2, 9.8, 0.01, 0.02, 0.03, //
          0.4, 0.5, 9.9, 0.04, 0.05, 0.06,
        ],
      ));

      expect(decoded.events, hasLength(2));
      final first = decoded.events.first as ImuEvent;
      expect(first.t, 1000);
      expect(first.accel.x, closeTo(0.1, 1e-12));
      expect(first.accel.z, closeTo(9.8, 1e-12));
      expect(first.gyro.x, closeTo(0.01, 1e-12));
      expect(first.gyro.z, closeTo(0.03, 1e-12));

      final second = decoded.events.last as ImuEvent;
      expect(second.t, 2000);
      expect(second.accel.y, closeTo(0.5, 1e-12));
      expect(second.gyro.y, closeTo(0.05, 1e-12));
    });

    test('carries the magnetometer bias when the platform supplies one', () {
      final decoded = decodeSensorBatch(batch(
        magT: [500],
        magV: [20, -30, 40],
        magB: [1, -2, 3],
      ));

      final mag = decoded.events.single as MagEvent;
      expect(mag.field.x, 20);
      expect(mag.bias!.y, -2);
    });

    test('leaves the bias null when the platform has none', () {
      final decoded = decodeSensorBatch(batch(magT: [500], magV: [20, -30, 40]));
      expect((decoded.events.single as MagEvent).bias, isNull);
    });

    test('reads the attitude quaternion scalar-first', () {
      final decoded = decodeSensorBatch(batch(
        attT: [700],
        attV: [0.7071, 0.0, 0.7071, 0.0],
        attA: [0.15],
      ));

      final att = decoded.events.single as AttitudeEvent;
      expect(att.attitude.w, closeTo(0.7071, 1e-9));
      expect(att.attitude.y, closeTo(0.7071, 1e-9));
      expect(att.accuracyRad, closeTo(0.15, 1e-9));
    });

    test('attitude accuracy is optional', () {
      final decoded =
          decodeSensorBatch(batch(attT: [700], attV: [1.0, 0.0, 0.0, 0.0]));
      expect((decoded.events.single as AttitudeEvent).accuracyRad, isNull);
    });

    test('decodes barometer samples', () {
      final decoded = decodeSensorBatch(batch(baroT: [900], baroV: [101325.0]));
      expect((decoded.events.single as BaroEvent).pressurePa, 101325.0);
    });

    test('decodes a GNSS fix', () {
      final decoded = decodeSensorBatch(batch(
        gpsT: [500],
        gpsV: [19.0760, 72.8777, 4.5, 1.2, 1.4],
      ));
      final gps = decoded.events.single as GpsEvent;
      expect(gps.t, 500);
      expect(gps.latitude, closeTo(19.0760, 1e-9));
      expect(gps.longitude, closeTo(72.8777, 1e-9));
      expect(gps.accuracyM, 4.5);
      expect(gps.courseRad, 1.2);
      expect(gps.speedMps, 1.4);
    });

    test('a NaN course or speed comes back as null, not as NaN', () {
      // The adapters signal "the receiver did not say" with NaN, because course
      // and speed are absent per fix rather than per session. Carried onward as
      // NaN it would poison every circular mean it reached, silently — NaN
      // compares false against every threshold, so no guard catches it.
      final decoded = decodeSensorBatch(batch(
        gpsT: [1],
        gpsV: [19.0, 72.0, 6.0, double.nan, double.nan],
      ));
      final gps = decoded.events.single as GpsEvent;
      expect(gps.courseRad, isNull);
      expect(gps.speedMps, isNull);
      expect(gps.accuracyM, 6.0);
    });

    test('GNSS fixes merge into the same timestamp order as the sensors', () {
      // Fixes arrive on the same monotonic clock as everything else, so they
      // interleave rather than being appended. Appending would trip the engine's
      // out-of-order counter on every batch and blunt the one tripwire that
      // catches an adapter timestamping with arrival time.
      final decoded = decodeSensorBatch(batch(
        imuT: [10, 30],
        imuV: [1, 2, 3, 4, 5, 6, 1, 2, 3, 4, 5, 6],
        gpsT: [20],
        gpsV: [19.0, 72.0, 5.0, 0.0, 1.0],
      ));
      expect(decoded.events.map((e) => e.t), [10, 20, 30]);
      expect(decoded.events[1], isA<GpsEvent>());
    });

    test('rejects a GNSS value array with the wrong stride', () {
      // Five doubles per fix. A four-wide array from a drifted adapter would
      // otherwise shear latitude into accuracy and read as a plausible fix
      // somewhere else entirely.
      expect(
        () => decodeSensorBatch(batch(gpsT: [1], gpsV: [19.0, 72.0, 5.0, 0.0])),
        throwsFormatException,
      );
    });

    test('reports samples the native side dropped', () {
      final decoded = decodeSensorBatch(
          batch(imuT: [1], imuV: [0, 0, 9.8, 0, 0, 0], dropped: 7));
      expect(decoded.droppedSamples, 7);
    });

    // The engine tolerates out-of-order events but counts them, and that counter
    // is how a native adapter timestamping with arrival time gets caught.
    // Emitting every IMU sample and then every mag sample would trip it on every
    // batch and burn the diagnostic.
    test('merges sensors into one timestamp order', () {
      final decoded = decodeSensorBatch(batch(
        imuT: [1000, 3000, 5000],
        imuV: List<double>.filled(18, 0),
        magT: [2000, 4000],
        magV: List<double>.filled(6, 0),
        attT: [1000, 3500],
        attV: List<double>.filled(8, 0),
        baroT: [4500],
        baroV: const [101000.0],
      ));

      final times = decoded.events.map((e) => e.t).toList();
      expect(times, [1000, 1000, 2000, 3000, 3500, 4000, 4500, 5000]);

      var previous = -1;
      for (final t in times) {
        expect(t, greaterThanOrEqualTo(previous));
        previous = t;
      }
    });

    test('ties keep sensor order, so a replay is reproducible', () {
      final decoded = decodeSensorBatch(batch(
        imuT: [1000],
        imuV: List<double>.filled(6, 0),
        magT: [1000],
        magV: List<double>.filled(3, 0),
        attT: [1000],
        attV: List<double>.filled(4, 0),
      ));

      expect(decoded.events.map((e) => e.kind).toList(),
          [ImuEvent.tag, MagEvent.tag, AttitudeEvent.tag]);
    });

    test('accepts plain lists as well as typed data', () {
      final decoded = decodeSensorBatch({
        'imuT': [1000, 2000],
        'imuV': [0, 0, 9.8, 0, 0, 0, 0, 0, 9.9, 0, 0, 0],
      });
      expect(decoded.events, hasLength(2));
      expect((decoded.events.last as ImuEvent).accel.z, closeTo(9.9, 1e-12));
    });

    // A stride disagreement between Dart and one of the two native adapters
    // would otherwise shear every field by one position and look like plausible
    // sensor noise.
    test('rejects a value array that does not match the sample count', () {
      expect(
        () => decodeSensorBatch(batch(imuT: [1, 2], imuV: [0, 0, 9.8, 0, 0, 0])),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects timestamps with no values', () {
      expect(
        () => decodeSensorBatch({'magT': Int64List.fromList([1])}),
        throwsA(isA<FormatException>()),
      );
    });

    test('rejects a non-numeric entry rather than coercing it', () {
      expect(
        () => decodeSensorBatch({
          'baroT': [1],
          'baroV': ['101325'],
        }),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
