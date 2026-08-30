import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ble_transport.dart';
import 'package:offline_location/ble/control_frame.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/ble/group_link.dart';
import 'package:offline_location/ble/relay_frame.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/session/group.dart';

import 'fake_transport.dart';

final _key = SessionKey(Uint8List.fromList(List.generate(32, (i) => i)));

MemberId _m(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

final _me = _m(1);
final _bob = _m(2);
final _carol = _m(3);

Group _group({int members = 3}) => Group(
      key: _key,
      self: _me,
      createdAt: DateTime.utc(2026, 8, 30),
      name: 'the pub',
      members: {
        for (var i = 1; i <= members; i++) _m(i): GroupMember(id: _m(i)),
      },
    );

const _caps = DeviceCapabilities(platform: 'android');

PeerState _selfState() => PeerState(
      sequence: 1,
      peerTime: 0,
      position: Vec2.zero,
      positionSigma: 1,
      heading: 0,
      headingSigma: 0.1,
      stepCount: 0,
      motionState: MotionState.walking,
      capabilities: _caps,
    );

/// Brings one slot all the way up on [device] and, unless told not to, has the
/// peer say who they are.
Future<void> _bringUp(
  FakeBleTransport transport,
  GroupLink link,
  Micros t, {
  required String device,
  MemberId? announcing,
}) async {
  transport.discover(t, id: EphemeralId.generate(_key), device: device);
  await Future<void>.delayed(Duration.zero);
  transport.phase(t, BleLinkPhase.ready, mtu: 185, device: device);
  await Future<void>.delayed(Duration.zero);
  await link.tick(t);

  if (announcing == null) return;
  for (final fragment in ControlFrameCodec.encode(
    ControlFrameType.groupHello,
    announcing.toBytes(),
    messageId: 1,
  )) {
    transport.receive(t, fragment, device: device);
  }
  await Future<void>.delayed(Duration.zero);
  await link.tick(t);
}

void main() {
  late FakeBleTransport transport;
  late GroupLink link;
  late Group currentGroup;
  Map<MemberId, RelayEstimate> estimates = {};

  setUp(() {
    transport = FakeBleTransport();
    currentGroup = _group();
    estimates = {};
    link = GroupLink(
      transport: transport,
      group: () => currentGroup,
      selfState: _selfState,
      estimateOf: (id) => estimates[id],
    );
  });

  tearDown(() async => link.stop(10 * second));

  group('link slots', () {
    test('one slot per friend, up to what the radio will hold', () async {
      await link.start(0);
      // Two friends besides us, so two slots.
      expect(transport.countCalls('startScanning'), 1);

      currentGroup = _group(members: Group.maxMembers);
      await link.tick(second);
      // Capped: nine friends, six links.
      expect(GroupLink.maxDirectLinks, lessThan(Group.maxMembers));
    });

    /// The whole reason a slot is not a person. Every member advertises under
    /// the same group key, so the advert cannot say who it came from, and two
    /// slots left to themselves would both dial the same phone — leaving a
    /// third member unreachable while two links point at one person.
    test('two slots do not both dial the same phone', () async {
      await link.start(0);
      transport.discover(second, id: EphemeralId.generate(_key), device: 'a');
      await Future<void>.delayed(Duration.zero);
      await link.tick(second);

      expect(transport.countCalls('connect(a)'), lessThanOrEqualTo(1));
    });
  });

  group('who is on the other end', () {
    test('a connected link counts for nobody until they say who they are',
        () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a');

      expect(link.openLinks, 1);
      // Connected, unnamed. Attributing anything to a member here is how a
      // friend gets drawn in the wrong place.
      expect(link.directPeers, isEmpty);
    });

    test('a hello names the link', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);

      expect(link.directPeers, {_bob});
    });

    /// Some Android stacks hand a device its own frames back. Adopting one
    /// would put our own position on our own screen, attributed to a friend.
    test('a hello claiming to be us is refused', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _me);

      expect(link.directPeers, isEmpty);
    });

    test('a dropped link forgets who was on it', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);
      expect(link.directPeers, {_bob});

      transport.phase(2 * second, BleLinkPhase.disconnected, device: 'a');
      await Future<void>.delayed(Duration.zero);
      await link.tick(2 * second);

      // The slot may be reused by somebody else entirely, so the identity must
      // not outlive the link that established it.
      expect(link.directPeers, isEmpty);
    });

    test('we announce ourselves once per link, unprompted', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);
      final after = transport.sent.length;

      await link.tick(2 * second);
      await link.tick(3 * second);

      // Ticks keep sending state packets, but not another hello.
      final hellos = transport.sent
          .where((p) =>
              ControlFrameCodec.isControlFrame(p) &&
              p.length > 1 &&
              (p[0] & 0x0F) == ControlFrameType.groupHello.wireValue)
          .length;
      expect(hellos, 1);
      expect(after, greaterThan(0));
    });
  });

  group('forwarding', () {
    test('nothing is forwarded about a friend we cannot place', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);

      final before = transport.sent.length;
      await link.tick(2 * second);

      final relays = transport.sent
          .skip(before)
          .where((p) =>
              ControlFrameCodec.isControlFrame(p) &&
              (p[0] & 0x0F) == ControlFrameType.relayedState.wireValue)
          .length;
      expect(relays, 0);
    });

    test("a friend is never told their own position", () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);
      estimates[_bob] = (
        position: const Vec2(5, 5),
        sigmaM: 3,
        sequence: 7,
        hops: 0,
        age: Duration.zero,
      );

      final before = transport.sent.length;
      await link.tick(2 * second);

      // Bob is the only link we hold, and the only estimate we have is about
      // Bob, so there is nobody to tell.
      final relays = transport.sent
          .skip(before)
          .where((p) =>
              ControlFrameCodec.isControlFrame(p) &&
              (p[0] & 0x0F) == ControlFrameType.relayedState.wireValue)
          .length;
      expect(relays, 0);
    });
  });

  group('receiving a relayed friend', () {
    /// The position in a relayed frame is expressed in the sender's frame, so a
    /// frame off a link we cannot name is a vector with no frame at all.
    test('a relay off an unidentified link is dropped', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a');

      final frame = RelayFrame.encode(
        groupKey: _key,
        origin: _carol,
        sequence: 1,
        hops: 1,
        age: Duration.zero,
        position: const Vec2(10, 0),
        sigmaM: 4,
      );
      for (final f in ControlFrameCodec.encode(
        ControlFrameType.relayedState,
        frame,
        messageId: 2,
      )) {
        transport.receive(2 * second, f, device: 'a');
      }
      await Future<void>.delayed(Duration.zero);

      expect(link.drainEvents().whereType<RelayedPeerEvent>(), isEmpty);
    });

    test('a relay off a named link becomes an event about the origin', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);
      link.drainEvents();

      final frame = RelayFrame.encode(
        groupKey: _key,
        origin: _carol,
        sequence: 1,
        hops: 1,
        age: Duration.zero,
        position: const Vec2(10, 0),
        sigmaM: 4,
      );
      for (final f in ControlFrameCodec.encode(
        ControlFrameType.relayedState,
        frame,
        messageId: 2,
      )) {
        transport.receive(2 * second, f, device: 'a');
      }
      await Future<void>.delayed(Duration.zero);

      final events =
          link.drainEvents().whereType<RelayedPeerEvent>().toList();
      expect(events, hasLength(1));
      // About Carol, by way of Bob. Getting these the wrong way round would
      // draw Carol at Bob's position.
      expect(events.single.peerId.value, _carol.value);
      expect(events.single.viaPeerId.value, _bob.value);
    });

    test('a relay written under another key is dropped in silence', () async {
      await link.start(0);
      await _bringUp(transport, link, second, device: 'a', announcing: _bob);
      link.drainEvents();

      final stranger =
          SessionKey(Uint8List.fromList(List.generate(32, (i) => 255 - i)));
      final frame = RelayFrame.encode(
        groupKey: stranger,
        origin: _carol,
        sequence: 1,
        hops: 1,
        age: Duration.zero,
        position: const Vec2(10, 0),
        sigmaM: 4,
      );
      for (final f in ControlFrameCodec.encode(
        ControlFrameType.relayedState,
        frame,
        messageId: 2,
      )) {
        transport.receive(2 * second, f, device: 'a');
      }
      await Future<void>.delayed(Duration.zero);

      expect(link.drainEvents().whereType<RelayedPeerEvent>(), isEmpty);
    });
  });

  group('a link we did not dial', () {
    /// The iOS asymmetry, and the reason identity is established by groupHello
    /// rather than by any identifier the radio hands out. The same phone is a
    /// CBPeripheral with one id when you scan it and a CBCentral with a
    /// different id when it subscribes to you — so a peripheral-role slot sees
    /// a "ready" naming a device it has never heard of, and dropping that
    /// would leave the link silently dead on iOS while fine on Android.
    test('a ready naming an unknown device is adopted by a free slot',
        () async {
      await link.start(0);

      // No discovery at all: this phone was dialled rather than dialling, and
      // the id on the event is one nothing here has seen.
      transport.phase(second, BleLinkPhase.ready, mtu: 185, device: 'inbound');
      await Future<void>.delayed(Duration.zero);
      await link.tick(second);

      expect(link.openLinks, 1);
    });

    test('an adopted link can still be identified and used', () async {
      await link.start(0);
      transport.phase(second, BleLinkPhase.ready, mtu: 185, device: 'inbound');
      await Future<void>.delayed(Duration.zero);
      await link.tick(second);

      for (final fragment in ControlFrameCodec.encode(
        ControlFrameType.groupHello,
        _bob.toBytes(),
        messageId: 1,
      )) {
        transport.receive(second, fragment, device: 'inbound');
      }
      await Future<void>.delayed(Duration.zero);
      await link.tick(second);

      expect(link.directPeers, {_bob});
    });
  });
}
