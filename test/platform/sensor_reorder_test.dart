import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/platform/duty_cycle.dart';
import 'package:offline_location/platform/sensor_batch.dart';
import 'package:offline_location/platform/sensor_reorder.dart';

/// One IMU sample. The estimator's primary gating stream.
ImuEvent _imu(Micros t) => ImuEvent(t, accel: Vec3(0, 0, 9.81), gyro: Vec3.zero);

MagEvent _mag(Micros t) => MagEvent(t, field: const Vec3(20, 0, -40));

AttitudeEvent _att(Micros t) =>
    AttitudeEvent(t, attitude: const Quat(1, 0, 0, 0));

BaroEvent _baro(Micros t) => BaroEvent(t, pressurePa: 101325);

GpsEvent _gps(Micros t) =>
    GpsEvent(t, latitude: 19.07, longitude: 72.87, accuracyM: 5);

SensorBatch _batch(List<Event> events) => SensorBatch(events: events);

/// Timestamps in emission order, for readable expectations.
List<Micros> _times(List<Event> events) => [for (final e in events) e.t];

const int ms = 1000;

void main() {
  group('SensorReorderBuffer', () {
    test('holds events until every gating stream has reported past them', () {
      final buffer = SensorReorderBuffer();

      // Only IMU has been seen, so nothing else gates yet and everything up to
      // the IMU frontier is releasable.
      expect(_times(buffer.add(_batch([_imu(10 * ms)]))), [10 * ms]);

      // Attitude and mag now gate too, and both are behind the IMU. The IMU
      // samples past the mag frontier have to wait.
      final out = buffer.add(_batch([
        _imu(20 * ms),
        _imu(30 * ms),
        _att(25 * ms),
        _mag(15 * ms),
      ]));

      // Watermark is the lowest frontier: mag at 15 ms.
      expect(_times(out), [15 * ms]);
      expect(buffer.pendingCount, 3);
    });

    test('restores order across batches that are each internally sorted', () {
      final buffer = SensorReorderBuffer();

      // The FIFO drains accel far ahead of mag: a realistic hub burst.
      buffer.add(_batch([
        _imu(100 * ms),
        _imu(200 * ms),
        _imu(300 * ms),
        _att(100 * ms),
        _att(200 * ms),
        _att(300 * ms),
        _mag(100 * ms),
      ]));

      // The next delivery fills in the mag samples that belong *between*
      // accelerometer samples already delivered. Without the buffer these would
      // reach the engine after 300 ms and trip its out-of-order counter.
      final out = buffer.add(_batch([
        _mag(150 * ms),
        _mag(250 * ms),
        _mag(350 * ms),
      ]));

      final all = [...out, ...buffer.flush()];
      final times = _times(all);

      expect(times, equals(List.of(times)..sort()), reason: 'released out of order');
      expect(times, containsAll([150 * ms, 200 * ms, 250 * ms, 300 * ms]));
      expect(buffer.outOfOrderReleases, 0);
    });

    test('a stalled gating stream does not deadlock the estimator', () {
      // The failure this guards: a magnetometer that stops reporting holds the
      // watermark at its last sample forever, and every IMU sample after it is
      // buffered rather than estimated. The app would show a frozen position
      // with no error anywhere.
      final buffer = SensorReorderBuffer(
        streamTimeout: const Duration(seconds: 2),
        maxHoldback: const Duration(seconds: 4),
      );

      buffer.add(_batch([_imu(0), _mag(0), _att(0)]));

      // Mag never reports again.
      var released = <Event>[];
      for (var t = 100 * ms; t <= 5000 * ms; t += 100 * ms) {
        released = buffer.add(_batch([_imu(t), _att(t)]));
      }

      expect(released, isNotEmpty, reason: 'a dead magnetometer stalled the pipeline');
      expect(buffer.pendingCount, lessThan(30));
    });

    test('GNSS and pressure never gate the watermark', () {
      // A GNSS receiver indoors stops producing fixes entirely, and the A55 has
      // no barometer at all. Either one gating would stall every session.
      final buffer = SensorReorderBuffer();

      buffer.add(_batch([_imu(0), _mag(0), _att(0), _gps(0), _baro(0)]));

      final out = buffer.add(_batch([
        _imu(100 * ms),
        _mag(100 * ms),
        _att(100 * ms),
      ]));

      expect(_times(out), contains(100 * ms),
          reason: 'a silent GNSS or barometer held the watermark down');
    });

    test('non-gating events still come out in order', () {
      final buffer = SensorReorderBuffer();

      buffer.add(_batch([_imu(0), _mag(0), _att(0)]));
      buffer.add(_batch([_imu(200 * ms), _mag(200 * ms), _att(200 * ms)]));
      // A late fix landing between samples already buffered.
      buffer.add(_batch([_gps(100 * ms)]));

      final times = _times(buffer.flush());
      expect(times, equals(List.of(times)..sort()));
    });

    test('flush releases everything held, for session teardown', () {
      final buffer = SensorReorderBuffer();

      buffer.add(_batch([_imu(10 * ms), _mag(10 * ms), _att(10 * ms)]));
      buffer.add(_batch([_imu(20 * ms), _imu(30 * ms)]));

      expect(buffer.pendingCount, greaterThan(0));
      final tail = buffer.flush();
      expect(_times(tail), [20 * ms, 30 * ms]);
      expect(buffer.pendingCount, 0);
    });

    test('watermark is a pure read', () {
      // It is a diagnostic the debug screen reads on every rebuild. A getter
      // that advanced the backstop counter would report a fault rate
      // proportional to how often someone was looking at the screen.
      final buffer = SensorReorderBuffer(maxHoldback: const Duration(seconds: 1));
      buffer.add(_batch([_imu(0), _mag(0), _att(0)]));
      buffer.add(_batch([_imu(10000 * ms), _att(10000 * ms)]));

      final before = buffer.backstopReleases;
      for (var i = 0; i < 20; i++) {
        buffer.watermark;
      }
      expect(buffer.backstopReleases, before);
    });

    test('forLatency keeps thresholds above the FIFO latency', () {
      // The trap: a streamTimeout below the FIFO latency expires a healthy
      // sensor on every drain, silently turning the buffer off rather than
      // failing. Both thresholds must clear the latency with room to spare.
      for (final latency in [
        Duration.zero,
        const Duration(seconds: 1),
        const Duration(seconds: 5),
        const Duration(seconds: 30),
      ]) {
        final buffer = SensorReorderBuffer.forLatency(latency);
        expect(buffer.streamTimeout, greaterThan(latency));
        expect(buffer.maxHoldback, greaterThan(buffer.streamTimeout));
      }
    });
  });

  group('DutyCyclePolicy', () {
    const policy = DutyCyclePolicy();

    test('interactive delivers immediately, background buffers', () {
      expect(policy.latency(DutyCycleMode.interactive), Duration.zero);
      expect(policy.latency(DutyCycleMode.background), greaterThan(Duration.zero));
    });

    test('GNSS stops in the background but never restarts uninvited', () {
      expect(policy.gpsEnabled(DutyCycleMode.interactive, requested: true), isTrue);
      expect(policy.gpsEnabled(DutyCycleMode.background, requested: true), isFalse);
      // A session started without GPS must not acquire it by being foregrounded.
      expect(policy.gpsEnabled(DutyCycleMode.interactive, requested: false), isFalse);
      expect(policy.gpsEnabled(DutyCycleMode.background, requested: false), isFalse);
    });

    test('keeping GNSS in the background is opt-in', () {
      const withGps = DutyCyclePolicy(gpsInBackground: true);
      expect(withGps.gpsEnabled(DutyCycleMode.background, requested: true), isTrue);
    });
  });
}
