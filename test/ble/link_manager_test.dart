import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/link_manager.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/ble/rssi_report_frame.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

import 'fake_transport.dart';

final ourId = Uint8List.fromList([0x50, 0x00]);
final lowerPeerId = Uint8List.fromList([0x10, 0x00]);
final higherPeerId = Uint8List.fromList([0x90, 0x00]);

PeerState state({int sequence = 0}) => PeerState(
      sequence: sequence,
      peerTime: 42 * second,
      position: const Vec2(3, 4),
      positionSigma: 2.0,
      heading: 0.5,
      headingSigma: 0.2,
      stepCount: 11,
      motionState: MotionState.walking,
      capabilities: const DeviceCapabilities(platform: 'android'),
    );

({LinkManager manager, FakeBleTransport transport}) build({
  LinkConfig config = const LinkConfig(),
  PeerState? Function()? selfState,
  Uint8List? id,
}) {
  final transport = FakeBleTransport();
  final manager = LinkManager(
    transport: transport,
    isOurPeer: (candidate) => candidate.isNotEmpty && candidate[0] != 0xFF,
    selfState: selfState ?? state,
    ephemeralId: id ?? ourId,
    config: config,
  );
  return (manager: manager, transport: transport);
}

/// Walks a manager all the way to a live link, which most tests need first.
Future<LinkManager> connected(
  ({LinkManager manager, FakeBleTransport transport}) f, {
  Uint8List? peerId,
}) async {
  await f.manager.start(0);
  f.manager.onTransportEvent(BlePeerDiscovered(second,
      deviceId: 'peer-1', ephemeralId: peerId ?? lowerPeerId, rssi: -50));
  f.manager.onTransportEvent(
      const BleConnectionChanged(2 * second, phase: BleLinkPhase.ready, mtu: 185));
  return f.manager;
}

void main() {
  group('startup', () {
    test('advertises and scans at once', () async {
      final f = build();
      await f.manager.start(0);
      expect(f.transport.calls, contains('startScanning'));
      expect(f.transport.countCalls('startAdvertising'), 1);
      expect(f.manager.drainEvents().whereType<LinkEvent>().last.state,
          LinkState.scanning);
    });

    test('does not start the radio when unavailable, and says why', () async {
      final f = build();
      f.transport.availabilityResult = const BleAvailability(
        ready: false,
        reason: BleUnavailableReason.adapterOff,
      );
      final result = await f.manager.start(0);

      expect(result.reason, BleUnavailableReason.adapterOff);
      expect(f.transport.calls, isNot(contains('startScanning')));
    });

    test('Bluetooth switched on mid-session is picked up', () async {
      // Availability used to be sampled exactly once, in start(). Someone who
      // began a session with Bluetooth off and turned it on a minute later
      // stayed dark for the rest of the night, with no way back that did not
      // discard the recording. iOS reports the change as a transport event;
      // Android does not, so it is polled.
      final f = build();
      f.transport.availabilityResult = const BleAvailability(
        ready: false,
        reason: BleUnavailableReason.adapterOff,
      );
      await f.manager.start(0);
      expect(f.transport.calls, isNot(contains('startScanning')));

      // Too soon to have asked again.
      await f.manager.tick(second);
      expect(f.transport.countCalls('availability'), 1);

      f.transport.availabilityResult = const BleAvailability(ready: true);
      await f.manager.tick(5 * second);

      expect(f.transport.calls, contains('startScanning'),
          reason: 'the radio coming up must bring the link up with it');
      expect(f.manager.drainEvents().whereType<LinkEvent>().last.state,
          LinkState.scanning);
    });

    test('rechecking stops once the radio is up', () async {
      // The recheck is a recovery path, not a background poll. Once the radio
      // is up it must never be asked again, or every tick costs a platform
      // channel round trip for the whole night.
      final f = build();
      await f.manager.start(0);
      final afterStart = f.transport.countCalls('availability');

      await f.manager.tick(10 * second);
      await f.manager.tick(60 * second);

      expect(f.transport.countCalls('availability'), afterStart);
    });

    test('a device that cannot advertise still scans', () async {
      final f = build();
      f.transport.availabilityResult = const BleAvailability(
        ready: true,
        canAdvertise: false,
        reason: BleUnavailableReason.noPeripheralSupport,
      );
      await f.manager.start(0);

      expect(f.transport.countCalls('startAdvertising'), 0);
      expect(f.transport.calls, contains('startScanning'));
    });
  });

  group('role election', () {
    test('the larger ephemeral ID dials', () async {
      final f = build();
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'peer-1', ephemeralId: lowerPeerId, rssi: -50));

      expect(f.manager.role, BleRole.central);
      expect(f.transport.connectedTo, 'peer-1');
    });

    test('the smaller ephemeral ID waits to be dialled', () async {
      final f = build();
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'peer-1', ephemeralId: higherPeerId, rssi: -50));

      expect(f.manager.role, BleRole.peripheral);
      expect(f.transport.countCalls('connect'), 0,
          reason: 'both sides dialling would leave two half-open links');
    });

    test('election is symmetric — the two phones never agree on a role', () async {
      // The property that actually matters. Run the same election from both
      // sides of the same pair and assert the answers are opposite.
      final a = build(id: ourId);
      final b = build(id: higherPeerId);
      await a.manager.start(0);
      await b.manager.start(0);

      a.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'b', ephemeralId: higherPeerId, rssi: -50));
      b.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'a', ephemeralId: ourId, rssi: -50));

      expect(a.manager.role, isNot(b.manager.role));
    });

    test('a device that cannot advertise is always central', () async {
      // Otherwise two devices both waiting to be dialled never connect at all.
      final f = build();
      f.transport.availabilityResult =
          const BleAvailability(ready: true, canAdvertise: false);
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'peer-1', ephemeralId: higherPeerId, rssi: -50));

      expect(f.manager.role, BleRole.central);
    });

    test('ignores its own advertisement echoed back by the scanner', () async {
      // Android reports the device's own advertisement to its own scan. It
      // authenticates — same session key — and the byte-identical IDs make the
      // election return `peripheral`, so the phone waits to be dialled by
      // itself and never connects to the real peer.
      final f = build(id: ourId);
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'self', ephemeralId: Uint8List.fromList(ourId), rssi: -30));

      expect(f.manager.role, isNull, reason: 'no role should be elected');
      expect(f.transport.countCalls('connect'), 0);
    });

    test('still dials a real peer after seeing its own advertisement', () async {
      final f = build(id: ourId);
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'self', ephemeralId: Uint8List.fromList(ourId), rssi: -30));
      f.manager.onTransportEvent(BlePeerDiscovered(2 * second,
          deviceId: 'peer-1', ephemeralId: lowerPeerId, rssi: -50));

      expect(f.manager.role, BleRole.central);
      expect(f.transport.connectedTo, 'peer-1');
    });

    test('ignores advertisements from strangers', () async {
      final f = build();
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'stranger',
          ephemeralId: Uint8List.fromList([0xFF, 0x01]),
          rssi: -50));

      expect(f.transport.countCalls('connect'), 0);
      expect(f.manager.role, isNull);
    });
  });

  group('sending', () {
    test('sends immediately on connect, then at the configured cadence', () async {
      final f = build(config: const LinkConfig(sendInterval: Duration(seconds: 1)));
      await connected(f);

      await f.manager.tick(2 * second);
      expect(f.manager.packetsSent, 1, reason: 'first packet must not wait');

      await f.manager.tick(2 * second + 500000);
      expect(f.manager.packetsSent, 1, reason: 'too soon');

      await f.manager.tick(3 * second);
      expect(f.manager.packetsSent, 2);
    });

    test('does not send before there is a state to send', () async {
      final f = build(selfState: () => null);
      await connected(f);
      await f.manager.tick(2 * second);
      expect(f.manager.packetsSent, 0);
    });

    test('stamps an incrementing sequence that wraps at a byte', () async {
      final f = build(config: const LinkConfig(sendInterval: Duration.zero));
      await connected(f);

      for (var i = 0; i < 260; i++) {
        await f.manager.tick(2 * second + i);
      }
      final sequences = f.transport.sent
          .map((p) => StatePacket.decode(p).sequence)
          .toList();

      expect(sequences.first, 0);
      expect(sequences[255], 255);
      expect(sequences[256], 0, reason: 'one byte, wraps cleanly');
    });

    test('does not send while disconnected', () async {
      final f = build(config: const LinkConfig(sendInterval: Duration.zero));
      await connected(f);
      f.manager.onTransportEvent(
          const BleConnectionChanged(3 * second, phase: BleLinkPhase.disconnected));

      final before = f.manager.packetsSent;
      await f.manager.tick(4 * second);
      expect(f.manager.packetsSent, before);
    });

    test('samples RSSI on its own slower schedule', () async {
      final f = build(
        config: const LinkConfig(
          sendInterval: Duration(milliseconds: 500),
          rssiInterval: Duration(seconds: 2),
        ),
      );
      await connected(f);

      await f.manager.tick(2 * second);
      await f.manager.tick(3 * second);
      expect(f.transport.countCalls('requestRssi'), 1);

      await f.manager.tick(4 * second);
      expect(f.transport.countCalls('requestRssi'), 2);
    });
  });

  group('receiving', () {
    test('a valid packet becomes a PeerPacketEvent', () async {
      final f = build();
      await connected(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(
          BlePacketReceived(3 * second, StatePacket.encode(state(sequence: 9))));

      final events = f.manager.drainEvents().whereType<PeerPacketEvent>().toList();
      expect(events, hasLength(1));
      expect(events.single.state.sequence, 9);
      expect(events.single.t, 3 * second);
      expect(f.manager.packetsRejected, 0);
    });

    test('an undecodable packet is counted and dropped, never guessed at', () async {
      final f = build();
      await connected(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(
          BlePacketReceived(3 * second, Uint8List.fromList([1, 2, 3])));

      expect(f.manager.drainEvents().whereType<PeerPacketEvent>(), isEmpty);
      expect(f.manager.packetsRejected, 1);
      expect(f.manager.packetsReceived, 1);
    });

    test('RSSI samples ride along on link events', () async {
      final f = build();
      await connected(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(const BleRssiSample(3 * second, -42));
      final link = f.manager.drainEvents().whereType<LinkEvent>().single;

      expect(link.rssi, -42);
      expect(link.state, LinkState.connected);
    });
  });

  group('reconnection', () {
    test('backoff doubles and then caps', () async {
      final f = build(
        config: const LinkConfig(
          reconnectBackoffMin: Duration(seconds: 1),
          reconnectBackoffMax: Duration(seconds: 4),
        ),
      );
      await connected(f);

      var now = 10 * second;
      final gaps = <int>[];
      // `connected()` already spent one connect call bringing the link up.
      final baseline = f.transport.countCalls('connect');
      for (var i = 0; i < 4; i++) {
        f.manager.onTransportEvent(
            BleConnectionChanged(now, phase: BleLinkPhase.disconnected));
        final droppedAt = now;
        // Advance until the retry fires.
        while (f.transport.countCalls('connect') <= baseline + i) {
          now += 250000;
          await f.manager.tick(now);
          if (now - droppedAt > 30 * second) break;
        }
        gaps.add(now - droppedAt);
      }

      expect(gaps[0], closeTo(1 * second, 250000));
      expect(gaps[1], closeTo(2 * second, 250000));
      expect(gaps[2], closeTo(4 * second, 250000));
      expect(gaps[3], closeTo(4 * second, 250000),
          reason: 'capped — a peer walking back into range must be noticed fast');
    });

    test('a successful connection resets the backoff', () async {
      final f = build(
        config: const LinkConfig(reconnectBackoffMin: Duration(seconds: 1)),
      );
      await connected(f);

      f.manager.onTransportEvent(
          const BleConnectionChanged(10 * second, phase: BleLinkPhase.disconnected));
      await f.manager.tick(12 * second);
      f.manager.onTransportEvent(
          const BleConnectionChanged(13 * second, phase: BleLinkPhase.ready));

      // Next drop must wait the minimum again, not the doubled interval.
      f.manager.onTransportEvent(
          const BleConnectionChanged(20 * second, phase: BleLinkPhase.disconnected));
      final before = f.transport.countCalls('connect');
      await f.manager.tick(21 * second + 100000);
      expect(f.transport.countCalls('connect'), before + 1);
    });

    test('abandons a connection attempt that hangs', () async {
      // Android will wait indefinitely on a device that has walked away, and
      // while it waits we are not scanning for the one that came back.
      final f = build(
        config: const LinkConfig(connectTimeout: Duration(seconds: 5)),
      );
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'peer-1', ephemeralId: lowerPeerId, rssi: -50));
      f.manager.onTransportEvent(
          const BleConnectionChanged(second, phase: BleLinkPhase.connecting));

      await f.manager.tick(4 * second);
      expect(f.transport.countCalls('disconnect'), 0, reason: 'still within timeout');

      await f.manager.tick(7 * second);
      expect(f.transport.countCalls('disconnect'), 1);
    });

    test('a peripheral goes back to scanning rather than dialling', () async {
      final f = build(config: const LinkConfig(reconnectBackoffMin: Duration(seconds: 1)));
      await f.manager.start(0);
      f.manager.onTransportEvent(BlePeerDiscovered(second,
          deviceId: 'peer-1', ephemeralId: higherPeerId, rssi: -50));
      f.manager.onTransportEvent(
          const BleConnectionChanged(2 * second, phase: BleLinkPhase.ready));
      f.manager.onTransportEvent(
          const BleConnectionChanged(10 * second, phase: BleLinkPhase.disconnected));

      final scansBefore = f.transport.countCalls('startScanning');
      await f.manager.tick(12 * second);

      expect(f.transport.countCalls('connect'), 0);
      expect(f.transport.countCalls('startScanning'), scansBefore + 1);
    });
  });

  group('link events', () {
    test('are emitted only on a real transition', () async {
      final f = build();
      await connected(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(
          const BleConnectionChanged(5 * second, phase: BleLinkPhase.ready));
      f.manager.onTransportEvent(
          const BleConnectionChanged(6 * second, phase: BleLinkPhase.ready));

      expect(f.manager.drainEvents().whereType<LinkEvent>(), isEmpty);
    });

    test('drain empties the queue', () async {
      final f = build();
      await connected(f);
      expect(f.manager.drainEvents(), isNotEmpty);
      expect(f.manager.drainEvents(), isEmpty);
    });
  });

  group('relaying RSSI to the peripheral', () {
    // Only the central can measure signal strength on a live link: both
    // platforms' APIs hang it off the central-role handle and CoreBluetooth
    // offers the peripheral no equivalent at all. Without the relay the
    // peripheral-role phone reads nothing, so it gets no BLE distance and can
    // never be told it has found anyone.

    /// Connects as central. A peer ID below ours wins us the election.
    Future<LinkManager> asCentral(
            ({LinkManager manager, FakeBleTransport transport}) f) =>
        connected(f, peerId: lowerPeerId);

    /// Connects as peripheral, which is the half that cannot measure.
    Future<LinkManager> asPeripheral(
            ({LinkManager manager, FakeBleTransport transport}) f) =>
        connected(f, peerId: higherPeerId);

    List<Uint8List> relays(FakeBleTransport t) =>
        t.sent.where(ControlFrameCodec.isControlFrame).where((f) {
          final m = ControlFrameReassembler().add(f);
          return m != null && m.type == ControlFrameType.rssiReport;
        }).toList();

    int? relayedValue(FakeBleTransport t) {
      final frames = relays(t);
      if (frames.isEmpty) return null;
      final m = ControlFrameReassembler().add(frames.last);
      return RssiReportFrame.decode(m!.payload);
    }

    test('the central passes its reading on', () async {
      final f = build();
      await asCentral(f);
      expect(f.manager.role, BleRole.central);

      f.manager.onTransportEvent(BleRssiSample(3 * second, -42));
      await f.manager.tick(3 * second);

      expect(relayedValue(f.transport), -42);
    });

    test('the peripheral does not, so the two cannot volley', () async {
      // A central that relayed to a central would feed its own measurement back
      // through the peer and count it twice, and the stability window would be
      // looking at two views of one sample and calling the agreement evidence.
      final f = build();
      await asPeripheral(f);
      expect(f.manager.role, BleRole.peripheral);

      f.manager.onTransportEvent(BleRssiSample(3 * second, -42));
      await f.manager.tick(3 * second);

      expect(relays(f.transport), isEmpty);
    });

    test('each reading goes out exactly once', () async {
      // Repeating a latched value on every tick would hand the peer a fabricated
      // sample rate, and its stability gate counts samples.
      final f = build();
      await asCentral(f);

      f.manager.onTransportEvent(BleRssiSample(3 * second, -42));
      await f.manager.tick(3 * second);
      await f.manager.tick(4 * second);
      await f.manager.tick(5 * second);

      expect(relays(f.transport).length, 1);
    });

    test('a relayed reading becomes a link event on the peripheral', () async {
      // The point of the whole exercise: downstream of here the peripheral sees
      // signal strength arriving exactly as the phone that measured it does.
      final f = build();
      await asPeripheral(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(BlePacketReceived(
        3 * second,
        ControlFrameCodec.encode(
          ControlFrameType.rssiReport,
          RssiReportFrame.encode(-38),
          messageId: 1,
        ).single,
      ));

      final events = f.manager.drainEvents().whereType<LinkEvent>().toList();
      expect(events, hasLength(1));
      expect(events.single.rssi, -38);
      expect(f.manager.rssiRelaysReceived, 1);
    });

    test('the central ignores one, however it arrives', () async {
      final f = build();
      await asCentral(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(BlePacketReceived(
        3 * second,
        ControlFrameCodec.encode(
          ControlFrameType.rssiReport,
          RssiReportFrame.encode(-38),
          messageId: 1,
        ).single,
      ));

      expect(f.manager.drainEvents().whereType<LinkEvent>(), isEmpty);
      expect(f.manager.rssiRelaysReceived, 0);
    });

    test('a corrupt frame is dropped, not guessed at', () async {
      // A fabricated strong reading is not cosmetic here — it is what makes two
      // phones across a venue decide they have met and zero the estimate that
      // was correctly telling them otherwise.
      final f = build();
      await asPeripheral(f);
      f.manager.drainEvents();

      f.manager.onTransportEvent(BlePacketReceived(
        3 * second,
        ControlFrameCodec.encode(
          ControlFrameType.rssiReport,
          Uint8List.fromList([99, 0]), // wrong version
          messageId: 1,
        ).single,
      ));

      expect(f.manager.drainEvents().whereType<LinkEvent>(), isEmpty);
      expect(f.manager.rssiRelaysReceived, 0);
    });

    test('a reading from a dropped connection is not relayed after it', () async {
      // It describes a channel that no longer exists, and the pair may have
      // walked apart in the meantime — while a strong sample is exactly what
      // triggers a rendezvous reset.
      final f = build();
      await asCentral(f);

      f.manager.onTransportEvent(BleRssiSample(3 * second, -30));
      f.manager.onTransportEvent(const BleConnectionChanged(
          4 * second, phase: BleLinkPhase.disconnected));
      await f.manager.tick(5 * second);

      expect(relays(f.transport), isEmpty);
    });
  });
}
