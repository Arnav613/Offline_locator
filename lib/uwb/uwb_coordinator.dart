import 'dart:async';
import 'dart:typed_data';

import '../ble/ble_transport.dart';
import '../ble/control_frame.dart';
import '../core/events.dart';
import '../core/model.dart';
import '../core/types.dart';
import 'uwb_transport.dart';

/// Tunables for the UWB handshake. Radio policy, not estimator tuning — nothing
/// here changes a recorded log's meaning, so these may move without invalidating
/// anything already measured.
class UwbConfig {
  /// How long to wait for the peer's handshake before sending ours again.
  ///
  /// Control frames are unacknowledged BLE notifications, and a handshake is
  /// several fragments long, so losing one is ordinary. Re-sending the whole
  /// message is cheap and idempotent — the peer simply overwrites what it held.
  final Duration handshakeRetry;

  /// How long to wait after a failed or dropped session before rebuilding it.
  ///
  /// Not zero: a session that fails because the peer is out of aperture will
  /// fail again immediately, and a tight loop there is a battery drain with a
  /// UWB radio behind it.
  final Duration restartBackoff;

  /// Consecutive handshake attempts before the pair are left alone until the
  /// link next comes up.
  ///
  /// A ceiling exists because "both phones claim UWB and it still will not
  /// start" is a real state — mismatched Android vendor stacks, a controlee that
  /// never answers — and retrying it all night helps nobody.
  final int maxHandshakeAttempts;

  const UwbConfig({
    this.handshakeRetry = const Duration(seconds: 3),
    this.restartBackoff = const Duration(seconds: 10),
    this.maxHandshakeAttempts = 5,
  });
}

/// What the coordinator is currently doing. Reported for the debug readout —
/// "UWB is idle" and "UWB is trying and failing" look identical otherwise.
enum UwbCoordinatorState {
  /// Not attempting: no radio, no peer, or the pair are not eligible.
  inactive,

  /// Eligible and waiting for the BLE link to be ready.
  waitingForLink,

  /// Handshake sent, peer's awaited.
  handshaking,

  ranging,

  /// Gave up for this connection. Reset when the link next comes up.
  failed,
}

/// Drives UWB ranging: decides whether to try, exchanges the handshake over the
/// BLE link, starts the native session, and turns ranging reports into
/// [UwbEvent]s for the engine.
///
/// ## Why all of this is in Dart
///
/// None of it *needs* to be native, and keeping it here means the whole state
/// machine — eligibility, role election, the handshake race, retry, teardown —
/// is testable against a fake transport. That matters unusually much for this
/// phase, because the native halves cannot be run at all without two
/// same-platform UWB devices, and the A55 has no UWB radio. The Dart side is
/// the only part of Phase 5 that can be held to a test today.
///
/// ## Unverified against hardware
///
/// Stated plainly because the rest of this codebase earns its comments from
/// measurements, and this file has none. Every constant here is a guess, and the
/// handshake blob formats are written from the platform APIs rather than from
/// anything observed. Treat the first two-device bring-up as the real review.
class UwbCoordinator {
  final UwbTransport transport;
  final UwbConfig config;

  /// This device's capabilities. Decides eligibility together with the peer's.
  final DeviceCapabilities selfCapabilities;

  /// The peer's capabilities as last decoded from a state packet, or null before
  /// the first one arrives.
  final DeviceCapabilities? Function() peerCapabilities;

  /// The BLE role already elected. UWB does not run its own election: two radios
  /// electing separately can disagree, and a pair with two controllers never
  /// ranges while each waits for the other to lead.
  final BleRole? Function() bleRole;

  /// Whether the BLE link can carry a control frame right now.
  final bool Function() linkReady;

  /// Sends a control message to the peer. Wired to `LinkManager.sendControl`.
  final Future<void> Function(ControlFrameType type, Uint8List payload) sendControl;

  UwbCoordinator({
    required this.transport,
    required this.selfCapabilities,
    required this.peerCapabilities,
    required this.bleRole,
    required this.linkReady,
    required this.sendControl,
    this.config = const UwbConfig(),
  });

  StreamSubscription<UwbTransportEvent>? _subscription;
  UwbAvailability? _availability;

  UwbCoordinatorState _state = UwbCoordinatorState.inactive;
  UwbCoordinatorState get state => _state;

  /// The peer's handshake, held if it arrives before we have prepared our own.
  ///
  /// This race is normal rather than exceptional: both sides prepare and send
  /// independently, and on a link that has just come up the peer's frames can
  /// easily land first. Dropping it would deadlock the pair — each waiting for a
  /// message the other has already sent.
  Uint8List? _pendingPeerHandshake;

  bool _prepared = false;

  /// Our own handshake blob, kept so a retry re-sends the *same* one. Building a
  /// fresh session on every retry would invalidate the blob the peer is already
  /// holding.
  Uint8List? _localHandshake;

  int _attempts = 0;
  Micros? _handshakeSentAt;
  Micros? _retryAt;

  int _fixes = 0;
  int _sessionsStarted = 0;

  int get fixes => _fixes;
  int get sessionsStarted => _sessionsStarted;

  final List<Event> _pending = [];

  /// Engine events produced by ranging, drained by the session loop alongside
  /// the sensor and link events so they land in the `.olog` and replay
  /// identically.
  List<Event> drainEvents() {
    if (_pending.isEmpty) return const [];
    final out = List<Event>.of(_pending);
    _pending.clear();
    return out;
  }

  /// Whether this pair can range at all.
  ///
  /// Deliberately re-evaluated rather than cached: the peer's capabilities
  /// arrive with the first state packet, which is after the link is ready, so a
  /// value computed once at startup would always read false.
  bool get eligible {
    final peer = peerCapabilities();
    if (peer == null) return false;
    if (!(_availability?.ready ?? false)) return false;
    return selfCapabilities.canRangeWith(peer);
  }

  /// The UWB role implied by the BLE role. Central leads, because it is the side
  /// that chose to dial and is therefore already the initiator of the pair.
  static UwbRole? roleFor(BleRole? role) => switch (role) {
        BleRole.central => UwbRole.controller,
        BleRole.peripheral => UwbRole.controlee,
        null => null,
      };

  /// Asks the radio what it can do and begins listening. Safe to call twice.
  Future<UwbAvailability> start() async {
    if (_subscription != null) return _availability ?? const UwbAvailability(ready: false);

    final availability = await transport.availability();
    _availability = availability;

    // No radio means no listener and no retries — there is nothing to wait for,
    // and on the overwhelming majority of hardware this is the terminal state.
    if (!availability.ready) {
      _state = UwbCoordinatorState.inactive;
      return availability;
    }

    _subscription = transport.events.listen(_onTransportEvent);
    return availability;
  }

  /// Drives the handshake and its retries. Called from the session loop with the
  /// same clock the engine runs on.
  Future<void> tick(Micros now) async {
    if (!eligible) {
      // Covers the peer walking away as well as never having been eligible: if a
      // session was running, it has to come down with the link.
      if (_state == UwbCoordinatorState.ranging ||
          _state == UwbCoordinatorState.handshaking) {
        await _teardown();
      }
      if (_state != UwbCoordinatorState.failed) {
        _state = UwbCoordinatorState.inactive;
      }
      return;
    }

    if (!linkReady()) {
      // The control channel is the only way a handshake reaches the peer, so
      // without it there is nothing to do but wait — and anything in flight is
      // now stale.
      if (_state == UwbCoordinatorState.ranging ||
          _state == UwbCoordinatorState.handshaking) {
        await _teardown();
      }
      _state = UwbCoordinatorState.waitingForLink;
      _attempts = 0;
      _retryAt = null;
      return;
    }

    if (_state == UwbCoordinatorState.failed) return;
    if (_state == UwbCoordinatorState.ranging) return;

    if (_retryAt != null && now < _retryAt!) return;
    _retryAt = null;

    if (!_prepared) {
      await _prepareAndSend(now);
      return;
    }

    // The peer's handshake may have landed since we prepared — the common
    // ordering, in fact, since both sides send independently. Without this the
    // pair deadlock whenever our own prepare wins the race.
    await _maybeStartRanging(now);
    if (_state == UwbCoordinatorState.ranging) return;

    // Prepared and sent, still no peer handshake. Re-send rather than wait
    // forever: the loss of a single fragment is enough to strand the pair, and
    // the peer discards partial messages on its side anyway.
    final sentAt = _handshakeSentAt;
    if (sentAt != null && now - sentAt >= config.handshakeRetry.inMicroseconds) {
      if (_attempts >= config.maxHandshakeAttempts) {
        _state = UwbCoordinatorState.failed;
        return;
      }
      await _sendLocalHandshake(now);
    }
  }

  /// Handles a control message from the peer. Wired to
  /// `LinkManager.onControlMessage`.
  void onControlMessage(ControlMessage message) {
    if (message.type != ControlFrameType.uwbHandshake) return;
    _pendingPeerHandshake = message.payload;
    // Started on the next tick rather than here, so that session setup happens
    // on the session loop's clock and cannot re-enter a `tick` already running.
  }

  /// Called when the BLE link drops, so the native session comes down with it.
  Future<void> onLinkLost() async {
    await _teardown();
    _state = UwbCoordinatorState.waitingForLink;
    _attempts = 0;
    _retryAt = null;
  }

  Future<void> _prepareAndSend(Micros now) async {
    final role = roleFor(bleRole());
    // The role is elected on discovery, which precedes the link being ready, so
    // this is defensive rather than expected. Waiting costs one tick.
    if (role == null) return;

    try {
      _localHandshake = await transport.prepareSession(role: role);
      _prepared = true;
      _state = UwbCoordinatorState.handshaking;
      await _sendLocalHandshake(now);
      await _maybeStartRanging(now);
    } on Object catch (e) {
      _fail(now, 'prepare-failed', '$e');
    }
  }

  Future<void> _sendLocalHandshake(Micros now) async {
    final blob = _localHandshake;
    if (blob == null) return;
    _attempts++;
    _handshakeSentAt = now;
    try {
      await sendControl(ControlFrameType.uwbHandshake, blob);
    } on Object catch (e) {
      _fail(now, 'handshake-send-failed', '$e');
    }
  }

  Future<void> _maybeStartRanging(Micros now) async {
    final peer = _pendingPeerHandshake;
    if (peer == null || !_prepared) return;
    if (_state == UwbCoordinatorState.ranging) return;

    try {
      await transport.startRanging(peer);
      _pendingPeerHandshake = null;
      _sessionsStarted++;
      _state = UwbCoordinatorState.ranging;
    } on Object catch (e) {
      // Recoverable. A start can fail because the peer is momentarily out of
      // aperture, which is a wait-and-see condition rather than a broken pair.
      _pendingPeerHandshake = null;
      _fail(now, 'start-failed', '$e');
    }
  }

  void _fail(Micros now, String code, String message) {
    _retryAt = now + config.restartBackoff.inMicroseconds;
    if (_attempts >= config.maxHandshakeAttempts) {
      _state = UwbCoordinatorState.failed;
    } else {
      _state = UwbCoordinatorState.handshaking;
    }
    // Rebuild from scratch on the next attempt. A native session left over from
    // a failed start is not reusable on either platform.
    _prepared = false;
    _localHandshake = null;
  }

  void _onTransportEvent(UwbTransportEvent event) {
    switch (event) {
      case UwbRangingResult(:final t, :final distanceM):
        _fixes++;
        _pending.add(UwbEvent(
          t,
          distanceM: distanceM,
          azimuthRad: event.azimuthRad,
          elevationRad: event.elevationRad,
        ));

      case UwbSessionStateChanged(:final phase):
        if (phase == UwbSessionPhase.stopped && _state == UwbCoordinatorState.ranging) {
          _prepared = false;
          _localHandshake = null;
          _state = UwbCoordinatorState.handshaking;
        }

      case UwbTransportError(:final t, :final fatal):
        if (fatal) {
          _state = UwbCoordinatorState.failed;
          _prepared = false;
          _localHandshake = null;
        } else {
          _fail(t, event.code, event.message);
        }
    }
  }

  Future<void> _teardown() async {
    _prepared = false;
    _localHandshake = null;
    _pendingPeerHandshake = null;
    _handshakeSentAt = null;
    try {
      await transport.stopRanging();
    } on Object {
      // Tearing down a session that is already gone is not an error worth
      // propagating — the caller is on its way to a clean state either way.
    }
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    _subscription = null;
    await _teardown();
    await transport.dispose();
  }
}
