import 'dart:typed_data';

import '../core/types.dart';

/// Which half of the GATT relationship this device is playing.
///
/// Both phones advertise *and* scan at once, because neither knows which one
/// will see the other first. The roles below are assigned only once they have
/// found each other — see `LinkManager` for the tie-break.
enum BleRole {
  /// Advertises and hosts the GATT service. Waits to be connected to.
  peripheral,

  /// Scans and initiates the connection.
  central,
}

/// Why the transport cannot currently run.
enum BleUnavailableReason {
  /// The adapter is switched off. Recoverable by the user.
  adapterOff,

  /// Runtime permission not granted. Recoverable by the user.
  permissionDenied,

  /// The OS does not support the peripheral role. Some older Android devices
  /// genuinely cannot advertise; there is no workaround, and the pair must fall
  /// back to this device always acting as central.
  noPeripheralSupport,

  /// Bluetooth LE not supported at all.
  unsupported,
}

/// What the transport can do on this device, asked once at startup.
class BleAvailability {
  final bool ready;
  final BleUnavailableReason? reason;

  /// Whether this device can advertise. Checked rather than assumed: a pair of
  /// central-only devices can never connect, and the user deserves to be told
  /// that plainly rather than watching a spinner all night.
  final bool canAdvertise;

  const BleAvailability({
    required this.ready,
    this.reason,
    this.canAdvertise = true,
  });

  static BleAvailability fromJson(Map<Object?, Object?> j) => BleAvailability(
        ready: j['ready'] as bool? ?? false,
        canAdvertise: j['canAdvertise'] as bool? ?? true,
        reason: switch (j['reason'] as String?) {
          'adapterOff' => BleUnavailableReason.adapterOff,
          'permissionDenied' => BleUnavailableReason.permissionDenied,
          'noPeripheralSupport' => BleUnavailableReason.noPeripheralSupport,
          'unsupported' => BleUnavailableReason.unsupported,
          _ => null,
        },
      );

  @override
  String toString() =>
      'BleAvailability(ready: $ready, canAdvertise: $canAdvertise, reason: $reason)';
}

/// Something the native BLE layer observed.
///
/// **Every event carries [t] on the sensor clock**, stamped natively at the
/// moment of the callback — `SystemClock.elapsedRealtimeNanos()` on Android,
/// `ProcessInfo.systemUptime` on iOS, the same bases as `SensorEvent.timestamp`
/// and `CMLogItem.timestamp` respectively. Stamping in Dart instead would put
/// platform-channel latency into the log and break replay determinism.
sealed class BleTransportEvent {
  final Micros t;
  const BleTransportEvent(this.t);
}

/// A device advertising our service UUID came into view.
class BlePeerDiscovered extends BleTransportEvent {
  /// Platform-scoped handle used to connect. Not stable across reboots, and on
  /// iOS deliberately not the hardware address — so it is never an identity.
  final String deviceId;

  /// The rotating identifier from the advertisement payload, which is what
  /// actually establishes "this is my session partner".
  final Uint8List ephemeralId;

  final int rssi;

  const BlePeerDiscovered(
    super.t, {
    required this.deviceId,
    required this.ephemeralId,
    required this.rssi,
  });
}

/// The GATT link changed state.
class BleConnectionChanged extends BleTransportEvent {
  final BleLinkPhase phase;

  /// Populated on the transition into [BleLinkPhase.ready].
  final int? mtu;
  final BleRole? role;

  /// Which link this is about.
  ///
  /// Null on a build — or a platform path — that has only ever had one. Every
  /// connection-scoped event carries this now, because a phone in a group holds
  /// several links at once and an event that cannot say which one it belongs to
  /// would be applied to whichever peer happened to be first in the map. See
  /// [BleTransport].
  final String? deviceId;

  const BleConnectionChanged(
    super.t, {
    required this.phase,
    this.mtu,
    this.role,
    this.deviceId,
  });
}

/// Coarse GATT lifecycle, kept separate from the engine's [LinkState] because
/// the engine only cares whether packets can flow.
enum BleLinkPhase { idle, advertising, scanning, connecting, ready, disconnected }

/// Bytes arrived from the peer. Not yet decoded — the codec runs in Dart.
class BlePacketReceived extends BleTransportEvent {
  final Uint8List data;

  /// Which link the bytes arrived on. See [BleConnectionChanged.deviceId].
  final String? deviceId;

  const BlePacketReceived(super.t, this.data, {this.deviceId});
}

/// A signal-strength sample on the live connection.
///
/// Used for exactly one thing: deciding the two phones are practically
/// touching, which gates the rendezvous reset. Never for distance.
class BleRssiSample extends BleTransportEvent {
  final int rssi;

  /// Which link the reading was taken on. See [BleConnectionChanged.deviceId].
  final String? deviceId;

  const BleRssiSample(super.t, this.rssi, {this.deviceId});
}

/// The native layer reported a failure. Surfaced rather than swallowed: a link
/// that silently stops retrying looks identical to a peer who walked away.
class BleTransportError extends BleTransportEvent {
  final String code;
  final String message;

  /// Whether the link manager should keep retrying.
  final bool fatal;

  const BleTransportError(
    super.t, {
    required this.code,
    required this.message,
    this.fatal = false,
  });
}

/// The contract the native BLE layer fulfils.
///
/// Deliberately narrow and free of policy: when to retry, which side becomes
/// central and how often to send are all decisions made in Dart by
/// `LinkManager`, where they are testable against a fake without two phones and
/// a nightclub. The native side only does the things that genuinely cannot be
/// done in Dart.
///
/// ## Several links at once
///
/// A phone in a group holds a link to more than one friend, so every
/// connection-scoped operation and event names the link it belongs to. The
/// parameter is **optional throughout**, and omitting it means "the only link
/// there is" — which keeps a pairwise session, and every test written for one,
/// working exactly as before.
///
/// The platform sets the ceiling here rather than this app: Android will hold
/// roughly seven concurrent GATT connections and iOS is no more generous, which
/// is why a group larger than that depends on relaying to stay connected at all
/// and why `Group.maxMembers` is where it is. Choosing *which* links to hold is
/// policy and therefore lives in Dart — see `GroupLink`.
abstract class BleTransport {
  Future<BleAvailability> availability();

  /// Native events, all timestamped on the sensor clock.
  Stream<BleTransportEvent> get events;

  /// Begins advertising the session's service UUID with [ephemeralId] in the
  /// advertisement payload.
  Future<void> startAdvertising(Uint8List ephemeralId);
  Future<void> stopAdvertising();

  /// Begins scanning for other devices advertising the same service UUID.
  Future<void> startScanning();
  Future<void> stopScanning();

  /// Connects as central to a device previously reported by [BlePeerDiscovered].
  Future<void> connect(String deviceId);

  /// Drops one link, or every link when [deviceId] is omitted.
  Future<void> disconnect({String? deviceId});

  /// Sends one state packet to the peer. Fire and forget — BLE notifications
  /// are unacknowledged at this layer, and the sequence number in the packet is
  /// what detects loss.
  /// Sends to one link, or to the only link when [deviceId] is omitted.
  Future<void> send(Uint8List packet, {String? deviceId});

  /// Requests a signal strength reading; the answer arrives as a
  /// [BleRssiSample] rather than a return value, because on Android it is an
  /// asynchronous GATT callback.
  Future<void> requestRssi({String? deviceId});

  Future<void> dispose();
}
