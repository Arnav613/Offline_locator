import 'package:flutter/services.dart';

import '../core/engine_config.dart';
import '../core/model.dart';
import 'sensor_batch.dart';

/// Dart side of the sensor contract.
///
/// Two channels, deliberately:
///
///   * a [MethodChannel] for the things asked once — what this device can
///     actually do;
///   * an [EventChannel] for **batched** samples. At 100 Hz IMU plus 100 Hz
///     attitude plus 20 Hz magnetometer, per-sample messages would be ~220
///     platform channel round trips a second, all night. Batching at 10 Hz cuts
///     that to 10 while changing nothing about the data, because every sample
///     carries its own hardware timestamp and none of them care when they were
///     delivered.
///
/// Sensors start when the stream is listened to and stop when the subscription
/// is cancelled — there is no separate start/stop call to forget to make.
///
/// `sensors_plus` is deliberately not used here. It does not reliably expose the
/// hardware sensor timestamp, and arrival-time-in-Dart carries enough jitter to
/// corrupt step timing outright.
class SensorStream {
  static const MethodChannel _method = MethodChannel(methodChannelName);
  static const EventChannel _samples = EventChannel(eventChannelName);

  /// Channel names. Shared with the Kotlin and Swift adapters.
  static const String methodChannelName = 'offline_location/sensors';
  static const String eventChannelName = 'offline_location/sensors/samples';

  const SensorStream();

  /// What this device can do, plus enough identity to label a recording.
  ///
  /// Never assumed anywhere: the A55 has neither UWB nor a barometer, and that
  /// is the common configuration rather than the exceptional one.
  static Future<DeviceInfo> deviceInfo() async {
    final raw = await _method.invokeMapMethod<String, Object?>('capabilities');
    if (raw == null) {
      throw PlatformException(
        code: 'no-capabilities',
        message: 'Sensor adapter returned no capabilities',
      );
    }
    return DeviceInfo.fromJson(raw);
  }

  /// Batched samples, in timestamp order within each batch.
  ///
  /// Starts the sensors on first listen and stops them on cancel.
  ///
  /// **Order is guaranteed within a batch, not across batches**, once
  /// [setLatency] has been used to turn on hardware FIFO batching. Feed these
  /// through a `SensorReorderBuffer` before dispatching them to the engine; see
  /// that class for why the engine's out-of-order counter depends on it.
  static Stream<SensorBatch> batches({
    SensorStreamConfig config = const SensorStreamConfig(),
  }) =>
      _samples.receiveBroadcastStream(config.toJson()).map((batch) {
        if (batch is! Map) {
          throw FormatException('Sensor batch is ${batch.runtimeType}, expected a map');
        }
        return decodeSensorBatch(batch.cast<Object?, Object?>());
      });

  /// Asks the sensor hub to buffer up to [latency] before waking the CPU.
  ///
  /// [Duration.zero] restores immediate delivery. The rates are untouched — this
  /// changes when samples arrive, never what is sampled.
  ///
  /// Silently a no-op on a device whose sensors have no hardware FIFO, and on
  /// iOS, where the equivalent does not exist as a per-sensor setting. Failure
  /// is swallowed for the same reason: a duty-cycle optimisation that could not
  /// be applied is not a reason to end a recording.
  static Future<void> setLatency(Duration latency) async {
    try {
      await _method.invokeMethod<void>('setLatency', {
        'latencyUs': latency.inMicroseconds,
      });
    } on PlatformException {
      // Older build of the native adapter, or a platform without the call.
    } on MissingPluginException {
      // iOS, today.
    }
  }
}

/// Requested sensor rates, handed to the native adapter when the stream starts.
///
/// The IMU rate is a ceiling of 100 Hz on purpose: Android gates anything from
/// 200 Hz upward behind the `HIGH_SAMPLING_RATE_SENSORS` permission, and a
/// six-hour night at 200 Hz costs battery for detail that step detection cannot
/// use anyway.
///
/// **These are requests, not settings, and the platform rounds them.** MEASURED
/// on the A55 across the sixteen recordings of 2026-08-02: every one delivered
/// **125.0 Hz** against the 100 asked for here, with a sample period of exactly
/// 8 ms. Android picks the nearest rate its sensor supports and says nothing.
///
/// Nothing downstream depends on the requested figure — every sample carries its
/// own hardware timestamp and the step detector's filters are time-aware for
/// precisely this reason — so the gap is harmless. It is documented because a
/// constant that reads like a setting invites someone to compute with it, and
/// `EngineStats.largestImuGap` plus the live rate readout are the numbers that
/// describe what actually arrived.
class SensorStreamConfig {
  /// Requested, not guaranteed. See the class comment: the A55 delivers 125 Hz
  /// when asked for 100.
  final int imuRateHz;
  final int magRateHz;
  final int baroRateHz;

  /// How long the native side accumulates before pushing a batch across.
  final Duration batchInterval;

  /// Requested GNSS fix interval. [Duration.zero] leaves the receiver off, which
  /// is the setting for a real night — GPS here is a measurement reference, not
  /// part of the product, and it costs battery and a permission prompt.
  final Duration gpsInterval;

  const SensorStreamConfig({
    this.imuRateHz = 100,
    this.magRateHz = 20,
    this.baroRateHz = 5,
    this.batchInterval = const Duration(milliseconds: 100),
    this.gpsInterval = const Duration(seconds: 1),
  });

  /// Keeps the live rates and the tuning constants from drifting apart: both
  /// come from the one [EngineConfig] the replay harness sweeps.
  factory SensorStreamConfig.from(EngineConfig config) => SensorStreamConfig(
        imuRateHz: config.imuRateHz,
        magRateHz: config.magRateHz,
        baroRateHz: config.baroRateHz,
        batchInterval: config.sensorBatchInterval,
        gpsInterval: config.gpsInterval,
      );

  Map<String, dynamic> toJson() => {
        'imuHz': imuRateHz,
        'magHz': magRateHz,
        'baroHz': baroRateHz,
        'batchMs': batchInterval.inMilliseconds,
        'gpsMs': gpsInterval.inMilliseconds,
      };
}

/// Device capabilities plus the identity a log header needs to make sensor
/// quirks attributable to specific hardware later.
class DeviceInfo {
  final DeviceCapabilities capabilities;

  /// Model string: "SM-A556B", "iPhone14,5".
  final String device;

  final String osVersion;

  const DeviceInfo({
    required this.capabilities,
    this.device = 'unknown',
    this.osVersion = '',
  });

  static DeviceInfo fromJson(Map<String, Object?> j) => DeviceInfo(
        capabilities: DeviceCapabilities.fromJson(j),
        device: j['device'] as String? ?? 'unknown',
        osVersion: j['os'] as String? ?? '',
      );

  @override
  String toString() => '$device ($osVersion) $capabilities';
}
