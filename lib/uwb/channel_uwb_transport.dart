import 'package:flutter/services.dart';

import 'uwb_transport.dart';

/// Names shared verbatim with the Kotlin and Swift handlers. Changing one here
/// without changing it there fails at runtime, not at compile time.
class UwbChannels {
  static const String method = 'offline_location/uwb';
  static const String events = 'offline_location/uwb/events';
}

/// [UwbTransport] backed by the native handlers.
///
/// Deliberately thin, exactly like [ChannelBleTransport]: it decodes the event
/// stream and forwards method calls, and holds no policy. Everything worth
/// testing lives in `UwbCoordinator`, which runs against a fake instead of this.
class ChannelUwbTransport implements UwbTransport {
  static const MethodChannel _method = MethodChannel(UwbChannels.method);
  static const EventChannel _events = EventChannel(UwbChannels.events);

  Stream<UwbTransportEvent>? _stream;

  ChannelUwbTransport();

  @override
  Future<UwbAvailability> availability() async {
    // A device with no UWB radio is the common case rather than the error case,
    // so a channel that is not registered at all — which is what an older build
    // of the native side looks like — reports "no hardware" rather than
    // throwing.
    try {
      final raw = await _method.invokeMapMethod<String, Object?>('availability');
      if (raw == null) {
        return const UwbAvailability(
          ready: false,
          reason: UwbUnavailableReason.noHardware,
        );
      }
      return UwbAvailability.fromJson(raw);
    } on MissingPluginException {
      return const UwbAvailability(
        ready: false,
        reason: UwbUnavailableReason.noHardware,
      );
    }
  }

  @override
  Stream<UwbTransportEvent> get events => _stream ??= _events
      .receiveBroadcastStream()
      .map(_decode)
      .where((e) => e != null)
      .cast<UwbTransportEvent>();

  @override
  Future<Uint8List> prepareSession({required UwbRole role}) async {
    final raw = await _method.invokeMethod<Object?>('prepareSession', {
      'role': role.name,
    });
    final bytes = _bytes(raw);
    if (bytes.isEmpty) {
      // An empty handshake would be sent to the peer, accepted as well-formed,
      // and fail during ranging setup with nothing pointing back here.
      throw PlatformException(
        code: 'empty-handshake',
        message: 'Native prepareSession returned no handshake bytes',
      );
    }
    return bytes;
  }

  @override
  Future<void> startRanging(Uint8List peerHandshake) =>
      _method.invokeMethod('startRanging', {'peer': peerHandshake});

  @override
  Future<void> stopRanging() => _method.invokeMethod('stopRanging');

  @override
  Future<void> dispose() => _method.invokeMethod('dispose');

  /// Turns one native map into an event.
  ///
  /// Returns null for anything unrecognised rather than throwing, for the same
  /// reason the BLE transport does: a newer native layer emitting an event this
  /// build has never heard of should be ignored, not allowed to tear down the
  /// stream mid-session.
  static UwbTransportEvent? _decode(Object? raw) {
    if (raw is! Map) return null;
    final map = raw.cast<Object?, Object?>();

    final t = (map['t'] as num?)?.toInt();
    if (t == null) return null;

    return switch (map['e'] as String?) {
      'range' => UwbRangingResult(
          t,
          distanceM: (map['d'] as num?)?.toDouble() ?? 0.0,
          azimuthRad: (map['az'] as num?)?.toDouble(),
          elevationRad: (map['el'] as num?)?.toDouble(),
        ),
      'phase' => UwbSessionStateChanged(t, _phase(map['phase'] as String?)),
      'error' => UwbTransportError(
          t,
          code: map['code'] as String? ?? 'unknown',
          message: map['message'] as String? ?? '',
          fatal: map['fatal'] as bool? ?? false,
        ),
      _ => null,
    };
  }

  static UwbSessionPhase _phase(String? name) => switch (name) {
        'preparing' => UwbSessionPhase.preparing,
        'ranging' => UwbSessionPhase.ranging,
        'stopped' => UwbSessionPhase.stopped,
        _ => UwbSessionPhase.idle,
      };

  static Uint8List _bytes(Object? raw) => switch (raw) {
        final Uint8List b => b,
        final List<Object?> l => Uint8List.fromList(l.cast<int>()),
        _ => Uint8List(0),
      };
}
