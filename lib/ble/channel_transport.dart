import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'ble_transport.dart';

/// Names shared verbatim with the Kotlin and Swift handlers. Changing one here
/// without changing it there fails at runtime, not at compile time.
class BleChannels {
  static const String method = 'offline_location/ble';
  static const String events = 'offline_location/ble/events';

  /// The service the pair advertises and connects to. Both phones must use the
  /// same value; it is what makes a scan result interesting at all.
  static const String serviceUuid = '8f2a1b40-6d3e-4c58-9a71-2e5b0c7d9f13';

  /// Peer writes its state packet here; we subscribe for notifications.
  static const String packetCharacteristicUuid =
      '8f2a1b41-6d3e-4c58-9a71-2e5b0c7d9f13';
}

/// [BleTransport] backed by the native handlers.
///
/// Deliberately thin — it decodes the event stream and forwards method calls,
/// and holds no policy of its own. Everything worth testing lives in
/// `LinkManager`, which runs against a fake instead of this.
class ChannelBleTransport implements BleTransport {
  static const MethodChannel _method = MethodChannel(BleChannels.method);
  static const EventChannel _events = EventChannel(BleChannels.events);

  Stream<BleTransportEvent>? _stream;

  ChannelBleTransport();

  @override
  Future<BleAvailability> availability() async {
    final raw = await _method.invokeMapMethod<String, Object?>('availability');
    if (raw == null) {
      return const BleAvailability(
        ready: false,
        reason: BleUnavailableReason.unsupported,
      );
    }
    return BleAvailability.fromJson(raw);
  }

  @override
  Stream<BleTransportEvent> get events =>
      _stream ??= _events.receiveBroadcastStream().map(_decode).where((e) => e != null).cast<BleTransportEvent>();

  @override
  Future<void> startAdvertising(Uint8List ephemeralId) =>
      _method.invokeMethod('startAdvertising', {'id': ephemeralId});

  @override
  Future<void> stopAdvertising() => _method.invokeMethod('stopAdvertising');

  @override
  Future<void> startScanning() => _method.invokeMethod('startScanning');

  @override
  Future<void> stopScanning() => _method.invokeMethod('stopScanning');

  @override
  Future<void> connect(String deviceId) =>
      _method.invokeMethod('connect', {'device': deviceId});

  // The `device` key is omitted rather than sent as null when the caller did
  // not name a link, so a native side that predates several links at once sees
  // exactly the arguments it always did and keeps working against a pairwise
  // session. See [BleTransport] for what the parameter means.
  @override
  Future<void> disconnect({String? deviceId}) => _method.invokeMethod(
        'disconnect',
        {'device': ?deviceId},
      );

  @override
  Future<void> send(Uint8List packet, {String? deviceId}) =>
      _method.invokeMethod('send', {
        'packet': packet,
        'device': ?deviceId,
      });

  @override
  Future<void> requestRssi({String? deviceId}) => _method.invokeMethod(
        'requestRssi',
        {'device': ?deviceId},
      );

  @override
  Future<void> dispose() => _method.invokeMethod('dispose');

  /// Turns one native map into an event.
  ///
  /// Returns null for anything unrecognised rather than throwing: a newer
  /// native layer emitting an event this build has never heard of should be
  /// ignored, not allowed to tear down the whole stream mid-session.
  ///
  /// Visible for testing because it *is* the contract with `BleHandler.kt` and
  /// `BleHandler.swift` — the key names here and the key names there are the
  /// same strings, and nothing else checks that they agree. A field dropped
  /// here compiles, runs, and silently discards whatever native worked to send:
  /// which is exactly how `device` came to be emitted by both platforms and
  /// read by neither.
  @visibleForTesting
  static BleTransportEvent? decodeEvent(Object? raw) => _decode(raw);

  static BleTransportEvent? _decode(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<Object?, Object?>();

    // Stamped natively on the sensor clock — the same base as
    // SensorEvent.timestamp on Android and CMLogItem.timestamp on iOS. Never
    // stamped here, because platform channel latency would land in the log and
    // break replay determinism.
    final t = (map['t'] as num?)?.toInt();
    if (t == null) return null;

    return switch (map['e'] as String?) {
      'discovered' => BlePeerDiscovered(
          t,
          deviceId: map['device'] as String? ?? '',
          ephemeralId: _bytes(map['id']),
          rssi: (map['rssi'] as num?)?.toInt() ?? 0,
        ),
      // `device` is null on a phase that belongs to the radio rather than to a
      // link — scanning, advertising — and on a native side that predates
      // several links at once. Null means "the only link there is", which is
      // what the pairwise path has always assumed.
      'phase' => BleConnectionChanged(
          t,
          phase: _phase(map['phase'] as String?),
          mtu: (map['mtu'] as num?)?.toInt(),
          role: switch (map['role'] as String?) {
            'central' => BleRole.central,
            'peripheral' => BleRole.peripheral,
            _ => null,
          },
          deviceId: map['device'] as String?,
        ),
      'packet' => BlePacketReceived(
          t,
          _bytes(map['data']),
          deviceId: map['device'] as String?,
        ),
      'rssi' => BleRssiSample(
          t,
          (map['rssi'] as num?)?.toInt() ?? 0,
          deviceId: map['device'] as String?,
        ),
      'error' => BleTransportError(
          t,
          code: map['code'] as String? ?? 'unknown',
          message: map['message'] as String? ?? '',
          fatal: map['fatal'] as bool? ?? false,
        ),
      _ => null,
    };
  }

  static BleLinkPhase _phase(String? name) => switch (name) {
        'advertising' => BleLinkPhase.advertising,
        'scanning' => BleLinkPhase.scanning,
        'connecting' => BleLinkPhase.connecting,
        'ready' => BleLinkPhase.ready,
        'disconnected' => BleLinkPhase.disconnected,
        _ => BleLinkPhase.idle,
      };

  static Uint8List _bytes(Object? raw) => switch (raw) {
        final Uint8List b => b,
        final List<Object?> l => Uint8List.fromList(l.cast<int>()),
        _ => Uint8List(0),
      };
}
