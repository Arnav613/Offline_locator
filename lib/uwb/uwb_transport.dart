import 'dart:typed_data';

import '../core/types.dart';

/// Which half of the UWB ranging relationship this device plays.
///
/// Unlike [BleRole], this is not negotiated on its own — it is derived from the
/// BLE role already elected, so the two radios cannot disagree about who leads.
/// See `UwbCoordinator.roleFor`.
enum UwbRole {
  /// Picks the session parameters — session id, complex channel, key — and
  /// publishes them in its handshake. The BLE central takes this role.
  controller,

  /// Adopts the controller's parameters and contributes only its own address.
  controlee,
}

/// Why UWB ranging cannot run on this device.
enum UwbUnavailableReason {
  /// No UWB radio. The overwhelmingly common case: the A55 has none, and
  /// neither does most mid-range Android.
  noHardware,

  /// Hardware present, OS too old. Android needs API 31+.
  unsupportedOs,

  /// Runtime permission not granted. `UWB_RANGING` on Android 31+,
  /// `NSNearbyInteractionUsageDescription` consent on iOS.
  permissionDenied,

  /// The radio exists but the OS reports it disabled — airplane mode, or the
  /// user turning UWB off in settings.
  disabled,
}

/// What UWB can do on this device, asked once at startup.
class UwbAvailability {
  final bool ready;
  final UwbUnavailableReason? reason;

  const UwbAvailability({required this.ready, this.reason});

  static UwbAvailability fromJson(Map<Object?, Object?> j) => UwbAvailability(
        ready: j['ready'] as bool? ?? false,
        reason: switch (j['reason'] as String?) {
          'noHardware' => UwbUnavailableReason.noHardware,
          'unsupportedOs' => UwbUnavailableReason.unsupportedOs,
          'permissionDenied' => UwbUnavailableReason.permissionDenied,
          'disabled' => UwbUnavailableReason.disabled,
          _ => null,
        },
      );

  @override
  String toString() => 'UwbAvailability(ready: $ready, reason: $reason)';
}

/// Coarse lifecycle of the native ranging session.
enum UwbSessionPhase {
  idle,

  /// A local handshake has been produced and the peer's is awaited.
  preparing,

  /// Ranging, though individual reports may still be absent while the peers are
  /// out of each other's aperture.
  ranging,

  stopped,
}

/// Something the native UWB layer observed.
///
/// Every event carries [t] on the **sensor clock**, stamped natively at the
/// moment of the callback — the same base as `SensorEvent.timestamp` on Android
/// and `ProcessInfo.systemUptime` on iOS. This matters more here than anywhere
/// else in the app: a ranging fix is fused against a PDR position interpolated
/// to the same instant, so a timestamp taken in Dart would fold platform-channel
/// latency straight into the geometry.
sealed class UwbTransportEvent {
  final Micros t;
  const UwbTransportEvent(this.t);
}

/// One ranging report.
class UwbRangingResult extends UwbTransportEvent {
  /// Metres, time-of-flight.
  final double distanceM;

  /// Horizontal angle to the peer in this device's frame, radians.
  ///
  /// Null far more often than not. Angle-of-arrival needs multiple antennas and
  /// the peer roughly within the aperture; Android reports it only when the
  /// hardware supports AoA and the geometry allows, and iOS drops `direction`
  /// whenever the peer leaves the field of view.
  final double? azimuthRad;

  final double? elevationRad;

  const UwbRangingResult(
    super.t, {
    required this.distanceM,
    this.azimuthRad,
    this.elevationRad,
  });
}

/// The native session changed phase.
class UwbSessionStateChanged extends UwbTransportEvent {
  final UwbSessionPhase phase;
  const UwbSessionStateChanged(super.t, this.phase);
}

/// The native layer reported a failure.
///
/// Surfaced rather than swallowed, for the same reason the BLE layer surfaces
/// its errors: a ranging session that has quietly stopped retrying is
/// indistinguishable, on the readout, from a peer who is simply out of range.
class UwbTransportError extends UwbTransportEvent {
  final String code;
  final String message;

  /// Whether the coordinator should stop trying. A missing radio is fatal; a
  /// session that failed to start is not.
  final bool fatal;

  const UwbTransportError(
    super.t, {
    required this.code,
    required this.message,
    this.fatal = false,
  });
}

/// The contract the native UWB layer fulfils.
///
/// Deliberately narrow, and — as with [BleTransport] — free of policy. When to
/// start, who leads, how often to retry and whether the pair are even eligible
/// are all decided in Dart by `UwbCoordinator`, where they can be tested against
/// a fake instead of against two phones that do not exist yet.
///
/// ## The two-step handshake, and why it is two steps
///
/// UWB cannot bootstrap itself: before any energy is radiated, both sides must
/// agree parameters neither can guess. The shape below is the one that covers
/// both platforms without leaking either into Dart:
///
///   1. [prepareSession] creates the native session and returns an **opaque
///      blob** to hand the peer out of band. On Android as controller that blob
///      carries the local address, complex channel, session id and key; as
///      controlee, just the local address. On iOS it is the archived
///      `NIDiscoveryToken`, and the roles are symmetric.
///   2. [startRanging] takes the peer's blob and begins.
///
/// Dart never inspects a blob. That is what keeps `UwbCoordinator` testable with
/// a fake transport and arbitrary bytes, and what keeps a platform detail like
/// the preamble index from ending up in a wire format it would then be stuck
/// with.
abstract class UwbTransport {
  Future<UwbAvailability> availability();

  /// Native events, all timestamped on the sensor clock.
  Stream<UwbTransportEvent> get events;

  /// Creates the native session and returns the handshake blob to send to the
  /// peer. Never interpreted in Dart.
  Future<Uint8List> prepareSession({required UwbRole role});

  /// Begins ranging against the peer described by [peerHandshake].
  ///
  /// Must follow a [prepareSession] on the same connection: on iOS the local
  /// `NISession` created there is the one the peer's token is configured
  /// against, and pairing a token with a session from a previous link yields a
  /// configuration the framework rejects.
  Future<void> startRanging(Uint8List peerHandshake);

  Future<void> stopRanging();

  Future<void> dispose();
}
