import 'dart:typed_data';

import '../core/events.dart';
import '../core/types.dart';

/// Keys of the batched sensor payload sent up from the native adapters.
///
/// **Wire format**, shared verbatim with `SensorStreamHandler.kt` and
/// `SensorStreamHandler.swift`. Renaming one here does not fail loudly — it
/// produces silently empty batches — so treat these like the log tags.
///
/// The payload is parallel typed arrays rather than a list of per-sample maps.
/// A 100 ms batch carries roughly 22 samples across four sensors, and a map per
/// sample would box every field and, worse, round timestamps through the
/// codec's generic number path. Timestamps are the one thing that must survive
/// exactly: they come off the hardware clock in nanoseconds and everything
/// downstream depends on their precision.
abstract final class SensorBatchKeys {
  /// Int64: one microsecond timestamp per IMU sample.
  static const imuT = 'imuT';

  /// Float64, 6 per sample: ax, ay, az, gx, gy, gz.
  static const imuV = 'imuV';

  /// Int64: one timestamp per magnetometer sample.
  static const magT = 'magT';

  /// Float64, 3 per sample: field in the device body frame, microtesla.
  static const magV = 'magV';

  /// Float64, 3 per sample: platform hard-iron bias estimate. Optional —
  /// Android's uncalibrated magnetometer supplies it, iOS does not.
  static const magB = 'magB';

  /// Int64: one timestamp per attitude sample.
  static const attT = 'attT';

  /// Float64, 4 per sample: quaternion w, x, y, z.
  static const attV = 'attV';

  /// Float64, 1 per sample: platform accuracy estimate in radians. Optional.
  static const attA = 'attA';

  /// Int64: one timestamp per barometer sample.
  static const baroT = 'baroT';

  /// Float64, 1 per sample: pressure in pascals.
  static const baroV = 'baroV';

  /// Int64: one timestamp per GNSS fix, on the same monotonic sensor clock as
  /// every other stream here.
  ///
  /// Both platforms hand out a wall-clock time by default and it is the wrong
  /// one — see the adapters, which each convert. A fix stamped on the wall clock
  /// still looks like a plausible increasing number, so nothing downstream
  /// notices; it simply places the truth track days away from the walk.
  static const gpsT = 'gpsT';

  /// Float64, 5 per fix: latitude deg, longitude deg, horizontal accuracy m,
  /// course rad clockwise from true north, speed m/s.
  ///
  /// Course and speed are NaN when the receiver did not report them, which it
  /// does not while stationary — a course needs motion to be a direction at all.
  /// A sentinel rather than a parallel optional array because these two are
  /// absent per *fix*, not per session, so an optional array would have to be
  /// full-length anyway.
  static const gpsV = 'gpsV';

  /// Samples the native side discarded because its buffer overran before the
  /// batch could be flushed. Should always be zero; a non-zero value means the
  /// platform thread is blocked and the recording has holes in it.
  static const dropped = 'drop';
}

/// One decoded batch of native sensor samples.
class SensorBatch {
  /// Events across all sensors, merged into a single timestamp order.
  final List<Event> events;

  /// Samples the native adapter had to drop. Non-zero is a bug, not a hint.
  final int droppedSamples;

  const SensorBatch({required this.events, this.droppedSamples = 0});

  static const empty = SensorBatch(events: []);

  bool get isEmpty => events.isEmpty;
}

/// Decodes a native batch into engine events, in timestamp order.
///
/// Pure, and deliberately kept free of `package:flutter/services.dart` so the
/// decoding rules — which are the part that can actually be wrong — are testable
/// on the laptop without a device or a channel.
SensorBatch decodeSensorBatch(Map<Object?, Object?> batch) {
  final imu = _decodeImu(batch);
  final mag = _decodeMag(batch);
  final att = _decodeAttitude(batch);
  final baro = _decodeBaro(batch);
  final gps = _decodeGps(batch);

  return SensorBatch(
    events: _mergeSorted([imu, mag, att, baro, gps]),
    droppedSamples: (batch[SensorBatchKeys.dropped] as num?)?.toInt() ?? 0,
  );
}

List<Event> _decodeImu(Map<Object?, Object?> batch) {
  final t = _timestamps(batch[SensorBatchKeys.imuT], SensorBatchKeys.imuT);
  final v = _values(batch[SensorBatchKeys.imuV], SensorBatchKeys.imuV, t.length, 6);
  return [
    for (var i = 0; i < t.length; i++)
      ImuEvent(
        t[i],
        accel: Vec3(v[i * 6], v[i * 6 + 1], v[i * 6 + 2]),
        gyro: Vec3(v[i * 6 + 3], v[i * 6 + 4], v[i * 6 + 5]),
      ),
  ];
}

List<Event> _decodeMag(Map<Object?, Object?> batch) {
  final t = _timestamps(batch[SensorBatchKeys.magT], SensorBatchKeys.magT);
  final v = _values(batch[SensorBatchKeys.magV], SensorBatchKeys.magV, t.length, 3);
  final b = batch[SensorBatchKeys.magB] == null
      ? null
      : _values(batch[SensorBatchKeys.magB], SensorBatchKeys.magB, t.length, 3);
  return [
    for (var i = 0; i < t.length; i++)
      MagEvent(
        t[i],
        field: Vec3(v[i * 3], v[i * 3 + 1], v[i * 3 + 2]),
        bias: b == null ? null : Vec3(b[i * 3], b[i * 3 + 1], b[i * 3 + 2]),
      ),
  ];
}

List<Event> _decodeAttitude(Map<Object?, Object?> batch) {
  final t = _timestamps(batch[SensorBatchKeys.attT], SensorBatchKeys.attT);
  final v = _values(batch[SensorBatchKeys.attV], SensorBatchKeys.attV, t.length, 4);
  final a = batch[SensorBatchKeys.attA] == null
      ? null
      : _values(batch[SensorBatchKeys.attA], SensorBatchKeys.attA, t.length, 1);
  return [
    for (var i = 0; i < t.length; i++)
      AttitudeEvent(
        t[i],
        attitude: Quat(v[i * 4], v[i * 4 + 1], v[i * 4 + 2], v[i * 4 + 3]),
        accuracyRad: a?[i],
      ),
  ];
}

List<Event> _decodeBaro(Map<Object?, Object?> batch) {
  final t = _timestamps(batch[SensorBatchKeys.baroT], SensorBatchKeys.baroT);
  final v = _values(batch[SensorBatchKeys.baroV], SensorBatchKeys.baroV, t.length, 1);
  return [
    for (var i = 0; i < t.length; i++) BaroEvent(t[i], pressurePa: v[i]),
  ];
}

List<Event> _decodeGps(Map<Object?, Object?> batch) {
  final t = _timestamps(batch[SensorBatchKeys.gpsT], SensorBatchKeys.gpsT);
  final v = _values(batch[SensorBatchKeys.gpsV], SensorBatchKeys.gpsV, t.length, 5);
  return [
    for (var i = 0; i < t.length; i++)
      GpsEvent(
        t[i],
        latitude: v[i * 5],
        longitude: v[i * 5 + 1],
        accuracyM: v[i * 5 + 2],
        // NaN is the adapters' "the receiver did not say", and it has to be
        // turned back into null here rather than carried onward: a NaN course
        // poisons every circular mean it reaches, silently and without an error.
        courseRad: v[i * 5 + 3].isNaN ? null : v[i * 5 + 3],
        speedMps: v[i * 5 + 4].isNaN ? null : v[i * 5 + 4],
      ),
  ];
}

/// Merges already-sorted per-sensor sequences into one timestamp order.
///
/// This matters more than it looks. The engine tolerates out-of-order events but
/// counts them, and that counter is the tripwire for a native adapter that has
/// started timestamping with arrival time instead of the hardware clock.
/// Emitting every IMU sample and then every magnetometer sample would trip it on
/// every single batch and render the diagnostic useless.
List<Event> _mergeSorted(List<List<Event>> sequences) {
  final nonEmpty = sequences.where((s) => s.isNotEmpty).toList(growable: false);
  if (nonEmpty.isEmpty) return const [];
  if (nonEmpty.length == 1) return nonEmpty.single;

  var total = 0;
  for (final s in nonEmpty) {
    total += s.length;
  }

  final heads = List<int>.filled(nonEmpty.length, 0);
  final out = <Event>[];
  for (var emitted = 0; emitted < total; emitted++) {
    var pick = -1;
    Micros best = 0;
    for (var s = 0; s < nonEmpty.length; s++) {
      final i = heads[s];
      if (i >= nonEmpty[s].length) continue;
      final t = nonEmpty[s][i].t;
      // Strictly-less keeps the merge stable, so events sharing a timestamp
      // always come out in sensor order and a replay is reproducible.
      if (pick == -1 || t < best) {
        pick = s;
        best = t;
      }
    }
    out.add(nonEmpty[pick][heads[pick]++]);
  }
  return out;
}

/// Reads a timestamp array. Accepts either the typed [Int64List] the standard
/// codec produces or a plain list, so a hand-written test fixture stays readable.
Int64List _timestamps(Object? raw, String key) {
  if (raw == null) return Int64List(0);
  if (raw is Int64List) return raw;
  if (raw is List) {
    final out = Int64List(raw.length);
    for (var i = 0; i < raw.length; i++) {
      final v = raw[i];
      if (v is! num) {
        throw FormatException('Sensor batch "$key" holds a non-numeric entry');
      }
      out[i] = v.toInt();
    }
    return out;
  }
  throw FormatException('Sensor batch "$key" is ${raw.runtimeType}, expected a list');
}

/// Reads a value array and checks it against the sample count, because a stride
/// mismatch between Dart and one of the two native adapters would otherwise
/// silently shear every field by one position.
Float64List _values(Object? raw, String key, int samples, int stride) {
  final expected = samples * stride;
  if (raw == null) {
    if (expected == 0) return Float64List(0);
    throw FormatException('Sensor batch is missing "$key" for $samples samples');
  }

  final Float64List out;
  if (raw is Float64List) {
    out = raw;
  } else if (raw is List) {
    out = Float64List(raw.length);
    for (var i = 0; i < raw.length; i++) {
      final v = raw[i];
      if (v is! num) {
        throw FormatException('Sensor batch "$key" holds a non-numeric entry');
      }
      out[i] = v.toDouble();
    }
  } else {
    throw FormatException('Sensor batch "$key" is ${raw.runtimeType}, expected a list');
  }

  if (out.length != expected) {
    throw FormatException(
        'Sensor batch "$key" has ${out.length} values, expected $expected '
        '($samples samples x $stride)');
  }
  return out;
}
