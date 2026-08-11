import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/discovery_payload.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/ble/pair_handshake.dart';
import 'package:offline_location/ble/pairing_manager.dart';
import 'package:offline_location/core/types.dart';

import 'fake_transport.dart';

Micros _sec(double s) => (s * kMicrosPerSecond).round();

/// Lets the transport's broadcast stream deliver what was just emitted.
///
/// `emit` returns before the manager has seen anything — the stream hands
/// events over on a later microtask — so a test that asserted immediately would
/// be checking the state from before the event every time.
Future<void> pump() => Future<void>.delayed(Duration.zero);

({PairingManager manager, FakeBleTransport transport}) build({
  String userName = 'Arnav',
}) {
  final transport = FakeBleTransport();
  return (
    manager: PairingManager(transport: transport, userName: userName),
    transport: transport,
  );
}

/// An advertisement from a phone calling itself [name].
BlePeerDiscovered _advert(
  String name, {
  required String deviceId,
  required int rssi,
  Micros t = 0,
}) =>
    BlePeerDiscovered(
      t,
      deviceId: deviceId,
      ephemeralId:
          DiscoveryPayload(token: DiscoveryPayload.newToken(), name: name)
              .encode(),
      rssi: rssi,
    );

/// Encodes a control message the way a peer's radio would deliver it.
List<Uint8List> _frames(ControlFrameType type, Uint8List payload) =>
    ControlFrameCodec.encode(type, payload, messageId: 1);

Future<void> _deliver(
  FakeBleTransport transport,
  ControlFrameType type,
  Uint8List payload, {
  Micros t = 0,
}) async {
  for (final frame in _frames(type, payload)) {
    transport.emit(BlePacketReceived(t, frame));
    await pump();
  }
}

void main() {
  group('discovery', () {
    test('advertises a name and listens at the same time', () async {
      // Both halves matter. A pair where each phone only scanned would sit
      // looking at two empty lists forever.
      final f = build();
      await f.manager.start();

      expect(f.manager.phase, PairingPhase.discovering);
      expect(f.transport.calls, contains('startScanning'));
      expect(f.transport.calls.any((c) => c.startsWith('startAdvertising')),
          isTrue);
    });

    test('a phone that cannot advertise still scans', () async {
      // Some older Android devices genuinely have no peripheral role. They can
      // still pair — they just have to be the one that taps — so this must not
      // be treated as a failure.
      final f = build();
      f.transport.availabilityResult =
          const BleAvailability(ready: true, canAdvertise: false);
      await f.manager.start();

      expect(f.manager.phase, PairingPhase.discovering);
      expect(f.transport.calls, contains('startScanning'));
      expect(f.transport.calls.any((c) => c.startsWith('startAdvertising')),
          isFalse);
    });

    test('says so plainly when the radio is off', () async {
      final f = build();
      f.transport.availabilityResult = const BleAvailability(
          ready: false, reason: BleUnavailableReason.adapterOff);
      await f.manager.start();

      expect(f.manager.phase, PairingPhase.failed);
      expect(f.manager.failure, contains('Bluetooth'));
    });

    test('lists nearby phones closest first', () async {
      // RSSI is a poor distance and an excellent ordering. In a room where
      // three people are pairing, the one you are standing next to is the one
      // you mean.
      final f = build();
      await f.manager.start();

      f.transport.emit(_advert('Far', deviceId: 'a', rssi: -80));
      await pump();
      f.transport.emit(_advert('Near', deviceId: 'b', rssi: -40));
      await pump();
      f.transport.emit(_advert('Middle', deviceId: 'c', rssi: -60));
      await pump();
      f.manager.tick(0);

      expect([for (final p in f.manager.nearby) p.name],
          ['Near', 'Middle', 'Far']);
    });

    test('ignores a paired phone advertising its rotating tag', () async {
      // Every device in the room arrives at the same callback. A six-byte
      // ephemeral ID is not an invitation to pair and must not appear in the
      // list.
      final f = build();
      await f.manager.start();

      f.transport.emit(BlePeerDiscovered(
        0,
        deviceId: 'stranger',
        ephemeralId: EphemeralId.generate(SessionKey.generate()),
        rssi: -50,
      ));
      await pump();
      f.manager.tick(0);

      expect(f.manager.nearby, isEmpty);
    });

    test('ignores its own advertisement echoed back by the scanner', () async {
      // Observed on Android for the paired path already; the same stack does it
      // here, and without this the user is offered themselves to pair with.
      // Taken from what the manager actually advertised, because the token in
      // it is what the filter matches on.
      final f = build(userName: 'Arnav');
      await f.manager.start();

      f.transport.emit(BlePeerDiscovered(0,
          deviceId: 'self',
          ephemeralId: f.transport.advertised.single,
          rssi: -30));
      await pump();
      f.manager.tick(0);

      expect(f.manager.nearby, isEmpty);
    });

    test('two friends who share a name can still see each other', () async {
      // The trap in the obvious self-filter. Comparing whole payloads would
      // make two people called Arnav invisible to one another, and neither
      // could ever guess why.
      final f = build(userName: 'Arnav');
      await f.manager.start();

      f.transport.emit(_advert('Arnav', deviceId: 'other', rssi: -50));
      await pump();
      f.manager.tick(0);

      expect(f.manager.nearby, hasLength(1));
      expect(f.manager.nearby.single.name, 'Arnav');
    });

    test('drops a phone that has stopped advertising', () async {
      // Tapping a row for a phone that has left produces a connect timeout,
      // which reads as the app being broken rather than as the friend leaving.
      final f = build();
      await f.manager.start();

      f.transport.emit(_advert('Gone', deviceId: 'a', rssi: -50, t: 0));
      await pump();
      f.manager.tick(0);
      expect(f.manager.nearby, hasLength(1));

      f.manager.tick(_sec(20));
      expect(f.manager.nearby, isEmpty);
    });

    test('a fresh sighting keeps a row alive and updates its strength', () async {
      final f = build();
      await f.manager.start();

      f.transport.emit(_advert('Arnav', deviceId: 'a', rssi: -70, t: 0));
      await pump();
      f.transport.emit(_advert('Arnav', deviceId: 'a', rssi: -45, t: _sec(5)));
      await pump();
      f.manager.tick(_sec(5));

      expect(f.manager.nearby, hasLength(1));
      expect(f.manager.nearby.single.rssi, -45);
    });

    test('a nameless sighting does not blank a name already heard', () async {
      // The two platforms encode the advert differently and one malformed
      // sighting should not wipe a row the user is in the middle of reading.
      final f = build();
      await f.manager.start();

      f.transport.emit(_advert('Arnav', deviceId: 'a', rssi: -50, t: 0));
      await pump();
      f.transport.emit(_advert('', deviceId: 'a', rssi: -50, t: _sec(1)));
      await pump();
      f.manager.tick(_sec(1));

      expect(f.manager.nearby.single.name, 'Arnav');
    });
  });

  group('choosing a phone', () {
    test('stops the radio chatter before connecting', () async {
      // Scanning slows the connection measurably, and continuing to advertise
      // would invite a third phone to connect in the middle of the handshake.
      final f = build();
      await f.manager.start();
      f.transport.emit(_advert('Arnav', deviceId: 'a', rssi: -50));
      await pump();
      f.manager.tick(0);

      await f.manager.choose('a');

      expect(f.manager.phase, PairingPhase.connecting);
      final calls = f.transport.calls;
      expect(calls.indexOf('stopScanning'), lessThan(calls.indexOf('connect(a)')));
      expect(
          calls.indexOf('stopAdvertising'), lessThan(calls.indexOf('connect(a)')));
    });

    test('gives up on a phone that never answers', () async {
      final f = build();
      await f.manager.start();
      f.transport.emit(_advert('Arnav', deviceId: 'a', rssi: -50));
      await pump();
      f.manager.tick(0);
      await f.manager.choose('a');

      f.manager.tick(_sec(30));

      expect(f.manager.phase, PairingPhase.failed);
      expect(f.manager.failure, contains('out of range'));
    });

    test('sends its public key the moment the link is ready', () async {
      final f = build();
      await f.manager.start();
      f.transport.emit(_advert('Arnav', deviceId: 'a', rssi: -50));
      await pump();
      f.manager.tick(0);
      await f.manager.choose('a');

      f.transport.emit(const BleConnectionChanged(0, phase: BleLinkPhase.ready));
      await pump();
      await Future<void>.delayed(Duration.zero);

      expect(f.manager.phase, PairingPhase.exchanging);
      expect(f.transport.sent, isNotEmpty);
    });

    test('answers a phone that connected to us first', () async {
      // Symmetric by design. Whoever tapped is the central, and the key
      // agreement does not care which end that is — so a phone still showing
      // the list must handle being connected to.
      final f = build();
      await f.manager.start();

      f.transport.emit(const BleConnectionChanged(0, phase: BleLinkPhase.ready));
      await pump();
      await Future<void>.delayed(Duration.zero);

      expect(f.manager.phase, PairingPhase.exchanging);
      expect(f.transport.sent, isNotEmpty);
    });

    test('stops advertising when it is the one connected to', () async {
      // The side that never tapped never ran `choose`, so nothing else would
      // quieten its radio — and a phone still advertising mid-handshake is
      // inviting a third one to connect while a key is being agreed.
      final f = build();
      await f.manager.start();
      expect(f.transport.calls.contains('stopAdvertising'), isFalse);

      f.transport.emit(const BleConnectionChanged(0, phase: BleLinkPhase.ready));
      await pump();
      await Future<void>.delayed(Duration.zero);

      expect(f.transport.calls, contains('stopAdvertising'));
      expect(f.transport.calls, contains('stopScanning'));
    });
  });

  group('the handshake', () {
    /// Drives a manager to the point where a code is on screen, using [peer] as
    /// the phone at the other end.
    Future<({PairingManager manager, FakeBleTransport transport, dynamic peer})>
        upToCode() async {
      final f = build();
      await f.manager.start();
      f.transport.emit(_advert('Bo', deviceId: 'a', rssi: -50));
      await pump();
      f.manager.tick(0);
      await f.manager.choose('a');
      f.transport.emit(const BleConnectionChanged(0, phase: BleLinkPhase.ready));
      await pump();
      await Future<void>.delayed(Duration.zero);

      final peer = await PairHandshake.generateKeyPair();
      await _deliver(f.transport, ControlFrameType.pairHello,
          await PairHandshake.publicKeyBytes(peer));
      await Future<void>.delayed(Duration.zero);

      return (manager: f.manager, transport: f.transport, peer: peer);
    }

    test('produces a code once both public keys are in', () async {
      final f = await upToCode();
      expect(f.manager.phase, PairingPhase.confirming);
      expect(f.manager.code, hasLength(PairHandshake.codeDigits));
    });

    test('both ends compute the same code from the same exchange', () async {
      final f = await upToCode();

      // Recompute from the peer's side using the public key our manager sent.
      final ourHello = f.transport.sent
          .map((p) => ControlFrameCodec.isControlFrame(p) ? p : null)
          .whereType<Uint8List>()
          .toList();
      final reassembler = ControlFrameReassembler();
      ControlMessage? hello;
      for (final frame in ourHello) {
        hello = reassembler.add(frame) ?? hello;
      }

      final theirView = await PairHandshake.derive(
          ours: f.peer, theirPublicKey: hello!.payload);
      expect(theirView.code, f.manager.code);
    });

    test('is not finished until both people have said the codes match',
        () async {
      // The one-sided case is the whole attack. A phone that never looked at
      // its screen must not adopt a key agreed with an impostor.
      final f = await upToCode();

      await f.manager.confirm();
      expect(f.manager.phase, PairingPhase.confirming,
          reason: 'still waiting on the other person');

      await _deliver(f.transport, ControlFrameType.pairConfirm, Uint8List(0));
      await Future<void>.delayed(Duration.zero);

      expect(f.manager.phase, PairingPhase.paired);
      expect(f.manager.result!.key.bytes, hasLength(32));
    });

    test('a peer confirming first is still not enough on its own', () async {
      final f = await upToCode();

      await _deliver(f.transport, ControlFrameType.pairConfirm, Uint8List(0));
      await Future<void>.delayed(Duration.zero);
      expect(f.manager.phase, PairingPhase.confirming);

      await f.manager.confirm();
      expect(f.manager.phase, PairingPhase.paired);
    });

    test('rejecting fails loudly rather than quietly offering another go',
        () async {
      // Two codes that disagree mean a bug or somebody in the middle. Neither
      // is a good reason to drop the user back on the same list.
      final f = await upToCode();

      await f.manager.reject();

      expect(f.manager.phase, PairingPhase.failed);
      expect(f.manager.failure, contains('did not match'));
      expect(f.transport.calls, contains('disconnect'));
    });

    test('refuses the all-zero public key', () async {
      // Not a robustness nicety. That key forces the shared secret to a value
      // anyone can compute, so accepting it hands the session to whoever sent
      // it.
      final f = build();
      await f.manager.start();
      f.transport.emit(const BleConnectionChanged(0, phase: BleLinkPhase.ready));
      await pump();
      await Future<void>.delayed(Duration.zero);

      await _deliver(f.transport, ControlFrameType.pairHello, Uint8List(32));
      await Future<void>.delayed(Duration.zero);

      expect(f.manager.phase, PairingPhase.failed);
    });

    test('gives up on a peer that connects and then says nothing', () async {
      final f = build();
      await f.manager.start();
      f.transport.emit(const BleConnectionChanged(0, phase: BleLinkPhase.ready));
      await pump();
      await Future<void>.delayed(Duration.zero);

      f.manager.tick(_sec(30));

      expect(f.manager.phase, PairingPhase.failed);
      expect(f.manager.failure, contains('did not answer'));
    });

    test('a drop mid-handshake fails rather than hanging', () async {
      final f = await upToCode();
      f.transport
          .emit(const BleConnectionChanged(0, phase: BleLinkPhase.disconnected));
          await pump();

      expect(f.manager.phase, PairingPhase.failed);
    });

    test('a drop after both confirmed does not undo the pairing', () async {
      // The link going down a moment after the key was agreed is not a failure;
      // the key is good and the next screen is about to use it.
      final f = await upToCode();
      await f.manager.confirm();
      await _deliver(f.transport, ControlFrameType.pairConfirm, Uint8List(0));
      await Future<void>.delayed(Duration.zero);
      expect(f.manager.phase, PairingPhase.paired);

      f.transport
          .emit(const BleConnectionChanged(0, phase: BleLinkPhase.disconnected));
          await pump();

      expect(f.manager.phase, PairingPhase.paired);
      expect(f.manager.result, isNotNull);
    });
  });

  group('giving up', () {
    test('cancel releases the radio without recording a failure', () async {
      final f = build();
      await f.manager.start();
      await f.manager.cancel();

      expect(f.manager.phase, PairingPhase.idle);
      expect(f.manager.failure, isNull);
      expect(f.transport.calls, contains('stopScanning'));
      expect(f.transport.calls, contains('stopAdvertising'));
    });

    test('dispose stops everything and keeps no key', () async {
      final f = await () async {
        final b = build();
        await b.manager.start();
        return b;
      }();

      await f.manager.dispose();

      expect(f.manager.phase, PairingPhase.idle);
      expect(f.manager.result, isNull);
      expect(f.manager.nearby, isEmpty);
    });
  });
}
