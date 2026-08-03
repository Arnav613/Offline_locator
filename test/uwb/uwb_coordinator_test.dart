import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/uwb/uwb_coordinator.dart';
import 'package:offline_location/uwb/uwb_transport.dart';

import 'fake_uwb_transport.dart';

const _uwbAndroid = DeviceCapabilities(platform: 'android', hasUwb: true);
const _plainAndroid = DeviceCapabilities(platform: 'android');
const _uwbIos = DeviceCapabilities(platform: 'ios', hasUwb: true);

/// Collects what the coordinator asked to be sent to the peer.
class _Outbox {
  final List<(ControlFrameType, Uint8List)> sent = [];
  Future<void> send(ControlFrameType type, Uint8List payload) async {
    sent.add((type, payload));
  }
}

/// Builds a coordinator with everything overridable, so each test states only
/// what it cares about.
({UwbCoordinator coordinator, FakeUwbTransport transport, _Outbox outbox}) build({
  DeviceCapabilities self = _uwbAndroid,
  DeviceCapabilities? peer = _uwbAndroid,
  BleRole? role = BleRole.central,
  bool linkReady = true,
  UwbAvailability available = const UwbAvailability(ready: true),
  UwbConfig config = const UwbConfig(),
}) {
  final transport = FakeUwbTransport(available: available);
  final outbox = _Outbox();
  final coordinator = UwbCoordinator(
    transport: transport,
    selfCapabilities: self,
    peerCapabilities: () => peer,
    bleRole: () => role,
    linkReady: () => linkReady,
    sendControl: outbox.send,
    config: config,
  );
  return (coordinator: coordinator, transport: transport, outbox: outbox);
}

Micros _seconds(int s) => s * 1000000;

void main() {
  group('eligibility', () {
    test('a pair with no UWB never touches the radio', () async {
      // The overwhelmingly common case, and the one that must cost nothing: the
      // A55 has no UWB radio, and neither does most mid-range Android.
      final f = build(
        self: _plainAndroid,
        peer: _plainAndroid,
        available: const UwbAvailability(
          ready: false,
          reason: UwbUnavailableReason.noHardware,
        ),
      );

      final availability = await f.coordinator.start();
      expect(availability.ready, isFalse);

      await f.coordinator.tick(_seconds(1));
      expect(f.transport.prepareCount, 0);
      expect(f.coordinator.state, UwbCoordinatorState.inactive);
    });

    test('one side having UWB is not enough', () async {
      final f = build(self: _uwbAndroid, peer: _plainAndroid);
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));

      expect(f.coordinator.eligible, isFalse);
      expect(f.transport.prepareCount, 0);
    });

    test('cross-platform pairs are refused', () async {
      // There is no practical iOS-to-Android UWB interop, so a pair that both
      // report a radio still must not try.
      final f = build(self: _uwbAndroid, peer: _uwbIos);
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));

      expect(f.coordinator.eligible, isFalse);
      expect(f.transport.prepareCount, 0);
    });

    test('eligibility is re-evaluated, not cached at startup', () async {
      // The peer's capabilities arrive with its first state packet, which is
      // strictly after the link is ready. A value computed once at construction
      // would read false forever.
      DeviceCapabilities? peer;
      final transport = FakeUwbTransport();
      final outbox = _Outbox();
      final coordinator = UwbCoordinator(
        transport: transport,
        selfCapabilities: _uwbAndroid,
        peerCapabilities: () => peer,
        bleRole: () => BleRole.central,
        linkReady: () => true,
        sendControl: outbox.send,
      );

      await coordinator.start();
      expect(coordinator.eligible, isFalse);

      peer = _uwbAndroid;
      expect(coordinator.eligible, isTrue);
    });
  });

  group('role', () {
    test('the BLE role decides the UWB role', () {
      // Deliberately derived rather than elected separately: two radios electing
      // independently can disagree, and a pair with two controllers sits
      // forever, each waiting for the other to lead.
      expect(UwbCoordinator.roleFor(BleRole.central), UwbRole.controller);
      expect(UwbCoordinator.roleFor(BleRole.peripheral), UwbRole.controlee);
      expect(UwbCoordinator.roleFor(null), isNull);
    });

    test('the central prepares as controller', () async {
      final f = build(role: BleRole.central);
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));
      expect(f.transport.lastRole, UwbRole.controller);
    });

    test('the peripheral prepares as controlee', () async {
      final f = build(role: BleRole.peripheral);
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));
      expect(f.transport.lastRole, UwbRole.controlee);
    });
  });

  group('handshake', () {
    test('the local handshake is sent to the peer as a control frame', () async {
      final f = build();
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));

      expect(f.outbox.sent, hasLength(1));
      expect(f.outbox.sent.single.$1, ControlFrameType.uwbHandshake);
      expect(f.outbox.sent.single.$2, Uint8List.fromList([1, 2, 3, 4]));
      expect(f.coordinator.state, UwbCoordinatorState.handshaking);
    });

    test('ranging starts when the peer handshake arrives after ours', () async {
      final f = build();
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));
      expect(f.transport.startCount, 0);

      f.coordinator.onControlMessage(ControlMessage(
        type: ControlFrameType.uwbHandshake,
        payload: Uint8List.fromList([9, 9]),
      ));
      await f.coordinator.tick(_seconds(2));

      expect(f.transport.startCount, 1);
      expect(f.transport.peerHandshakes.single, Uint8List.fromList([9, 9]));
      expect(f.coordinator.state, UwbCoordinatorState.ranging);
    });

    test('a peer handshake arriving first is held, not dropped', () async {
      // Both sides prepare and send independently, so on a link that has just
      // come up the peer's frames can easily land first. Dropping it would
      // deadlock the pair, each waiting for a message the other already sent.
      final f = build();
      await f.coordinator.start();

      f.coordinator.onControlMessage(ControlMessage(
        type: ControlFrameType.uwbHandshake,
        payload: Uint8List.fromList([7]),
      ));

      await f.coordinator.tick(_seconds(1));

      expect(f.transport.startCount, 1);
      expect(f.coordinator.state, UwbCoordinatorState.ranging);
    });

    test('the handshake is re-sent when the peer stays silent', () async {
      final f = build(config: const UwbConfig(handshakeRetry: Duration(seconds: 3)));
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));
      expect(f.outbox.sent, hasLength(1));

      // Too early.
      await f.coordinator.tick(_seconds(2));
      expect(f.outbox.sent, hasLength(1));

      await f.coordinator.tick(_seconds(5));
      expect(f.outbox.sent, hasLength(2));
      expect(f.outbox.sent.last.$2, f.outbox.sent.first.$2,
          reason: 'a retry must re-send the same blob — building a fresh '
              'session would invalidate the one the peer is already holding');
    });

    test('retries stop at the configured ceiling', () async {
      // "Both phones claim UWB and it still will not start" is a real state —
      // mismatched vendor stacks, a controlee that never answers — and retrying
      // it all night with a UWB radio behind it is a battery drain.
      final f = build(
        config: const UwbConfig(
          handshakeRetry: Duration(seconds: 1),
          maxHandshakeAttempts: 3,
        ),
      );
      await f.coordinator.start();

      for (var s = 1; s < 30; s++) {
        await f.coordinator.tick(_seconds(s));
      }

      expect(f.outbox.sent.length, lessThanOrEqualTo(3));
      expect(f.coordinator.state, UwbCoordinatorState.failed);
    });
  });

  group('ranging output', () {
    test('a ranging report becomes a UwbEvent for the engine', () async {
      final f = build();
      await f.coordinator.start();

      f.transport.emitRange(_seconds(4), 12.5, azimuthRad: 0.3);
      await FakeUwbTransport.settle();

      final events = f.coordinator.drainEvents();
      expect(events, hasLength(1));
      final event = events.single as UwbEvent;
      expect(event.t, _seconds(4));
      expect(event.distanceM, 12.5);
      expect(event.azimuthRad, 0.3);
      expect(f.coordinator.fixes, 1);
    });

    test('draining twice does not repeat events', () async {
      final f = build();
      await f.coordinator.start();
      f.transport.emitRange(_seconds(1), 3.0);
      await FakeUwbTransport.settle();

      expect(f.coordinator.drainEvents(), hasLength(1));
      expect(f.coordinator.drainEvents(), isEmpty);
    });
  });

  group('teardown', () {
    test('the link dropping stops the native session', () async {
      final f = build();
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));
      f.coordinator.onControlMessage(ControlMessage(
        type: ControlFrameType.uwbHandshake,
        payload: Uint8List.fromList([1]),
      ));
      await f.coordinator.tick(_seconds(2));
      expect(f.coordinator.state, UwbCoordinatorState.ranging);

      await f.coordinator.onLinkLost();

      expect(f.transport.stopCount, greaterThan(0));
      expect(f.coordinator.state, UwbCoordinatorState.waitingForLink);
    });

    test('a peer that walks away tears the session down', () async {
      // The control channel is the only way a handshake reaches the peer, so
      // without a link there is nothing to do but wait — and anything in flight
      // is stale.
      var ready = true;
      final transport = FakeUwbTransport();
      final outbox = _Outbox();
      final coordinator = UwbCoordinator(
        transport: transport,
        selfCapabilities: _uwbAndroid,
        peerCapabilities: () => _uwbAndroid,
        bleRole: () => BleRole.central,
        linkReady: () => ready,
        sendControl: outbox.send,
      );

      await coordinator.start();
      await coordinator.tick(_seconds(1));
      coordinator.onControlMessage(ControlMessage(
        type: ControlFrameType.uwbHandshake,
        payload: Uint8List.fromList([1]),
      ));
      await coordinator.tick(_seconds(2));
      expect(coordinator.state, UwbCoordinatorState.ranging);

      ready = false;
      await coordinator.tick(_seconds(3));

      expect(transport.stopCount, greaterThan(0));
      expect(coordinator.state, UwbCoordinatorState.waitingForLink);
    });

    test('a fatal transport error stops the retries', () async {
      // iOS returns `userDidNotAllow` when the consent prompt is declined, and
      // it will not be asked again for the lifetime of the install. Retrying
      // that is pure battery.
      final f = build();
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));

      f.transport.emitError(_seconds(2), fatal: true);
      await FakeUwbTransport.settle();

      expect(f.coordinator.state, UwbCoordinatorState.failed);
    });
  });

  group('failures', () {
    test('a failed prepare backs off rather than spinning', () async {
      final f = build(
        config: const UwbConfig(restartBackoff: Duration(seconds: 10)),
      );
      f.transport.failPrepare = true;
      await f.coordinator.start();

      await f.coordinator.tick(_seconds(1));
      expect(f.transport.prepareCount, 1);

      // Inside the backoff window: no second attempt.
      await f.coordinator.tick(_seconds(5));
      expect(f.transport.prepareCount, 1);

      await f.coordinator.tick(_seconds(12));
      expect(f.transport.prepareCount, 2);
    });

    test('a failed start rebuilds the session rather than reusing it', () async {
      // A native session left over from a failed start is not reusable on
      // either platform.
      final f = build(
        config: const UwbConfig(restartBackoff: Duration(seconds: 5)),
      );
      f.transport.failStart = true;
      await f.coordinator.start();
      await f.coordinator.tick(_seconds(1));

      f.coordinator.onControlMessage(ControlMessage(
        type: ControlFrameType.uwbHandshake,
        payload: Uint8List.fromList([1]),
      ));
      await f.coordinator.tick(_seconds(2));
      expect(f.transport.startCount, 1);
      expect(f.coordinator.state, isNot(UwbCoordinatorState.ranging));

      f.transport.failStart = false;
      await f.coordinator.tick(_seconds(20));
      expect(f.transport.prepareCount, greaterThan(1),
          reason: 'the next attempt must build a fresh session');
    });
  });
}
