import 'dart:async';
import 'dart:typed_data';

import 'package:offline_location/core/types.dart';
import 'package:offline_location/uwb/uwb_transport.dart';

/// A [UwbTransport] with no radio behind it.
///
/// This is what makes Phase 5 testable at all: the native halves cannot run
/// without two same-platform UWB devices, so the fake stands in for the radio
/// and the coordinator's state machine — which is where every decision actually
/// lives — is exercised end to end on a laptop.
class FakeUwbTransport implements UwbTransport {
  FakeUwbTransport({
    this.available = const UwbAvailability(ready: true),
    this.handshake = const [1, 2, 3, 4],
  });

  final UwbAvailability available;

  /// Bytes [prepareSession] hands back. Opaque to Dart by design, so any value
  /// serves.
  final List<int> handshake;

  final _controller = StreamController<UwbTransportEvent>.broadcast();

  /// Every call made, in order, so a test can assert on the sequence rather than
  /// only the end state.
  final List<String> calls = [];

  /// Handshakes passed to [startRanging].
  final List<Uint8List> peerHandshakes = [];

  UwbRole? lastRole;

  /// Set to make the next [prepareSession] throw.
  bool failPrepare = false;

  /// Set to make the next [startRanging] throw.
  bool failStart = false;

  int prepareCount = 0;
  int startCount = 0;
  int stopCount = 0;

  @override
  Future<UwbAvailability> availability() async {
    calls.add('availability');
    return available;
  }

  @override
  Stream<UwbTransportEvent> get events => _controller.stream;

  @override
  Future<Uint8List> prepareSession({required UwbRole role}) async {
    calls.add('prepare');
    prepareCount++;
    lastRole = role;
    if (failPrepare) throw StateError('prepare failed');
    return Uint8List.fromList(handshake);
  }

  @override
  Future<void> startRanging(Uint8List peerHandshake) async {
    calls.add('start');
    startCount++;
    peerHandshakes.add(peerHandshake);
    if (failStart) throw StateError('start failed');
  }

  @override
  Future<void> stopRanging() async {
    calls.add('stop');
    stopCount++;
  }

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    await _controller.close();
  }

  // --- Driving the fake ------------------------------------------------------

  void emitRange(Micros t, double distanceM, {double? azimuthRad}) {
    _controller.add(UwbRangingResult(t, distanceM: distanceM, azimuthRad: azimuthRad));
  }

  void emitPhase(Micros t, UwbSessionPhase phase) {
    _controller.add(UwbSessionStateChanged(t, phase));
  }

  void emitError(Micros t, {bool fatal = false}) {
    _controller.add(UwbTransportError(t, code: 'test', message: 'test', fatal: fatal));
  }

  /// Lets the broadcast stream deliver before the test asserts.
  static Future<void> settle() => Future<void>.delayed(Duration.zero);
}
