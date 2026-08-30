import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/ephemeral_id.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/ble/relay_frame.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/relay.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/session/group.dart';

final _key = SessionKey(Uint8List.fromList(List.generate(32, (i) => i)));
final _other = SessionKey(Uint8List.fromList(List.generate(32, (i) => 255 - i)));

MemberId _m(int n) => MemberId(n.toRadixString(16).padLeft(16, '0'));

RelayedFix _fix({
  int origin = 2,
  int sequence = 1,
  int hops = 1,
  Duration age = Duration.zero,
  Vec2 position = const Vec2(10, 0),
  double sigmaM = 5,
}) =>
    RelayedFix(
      origin: _m(origin),
      sequence: sequence,
      hops: hops,
      age: age,
      position: position,
      sigmaM: sigmaM,
    );

void main() {
  group('the router', () {
    RelayRouter router() => RelayRouter(self: _m(1));

    test('a fresh observation is accepted and then forwarded', () {
      final r = router();
      final fix = _fix();
      expect(r.accept(fix), isTrue);
      expect(r.shouldForward(fix), isTrue);
    });

    test('our own position never comes back to us as news', () {
      final r = router();
      expect(r.accept(_fix(origin: 1)), isFalse);
      expect(r.shouldForward(_fix(origin: 1)), isFalse);
    });

    /// The loop control. Two relays both heard Carol's packet 41, so both
    /// forward it; the second is recognisably the same observation because the
    /// key was authored by Carol, not by either relay.
    test('the same observation by a second path is applied once', () {
      final r = router();
      expect(r.accept(_fix(sequence: 41, hops: 1)), isTrue);
      expect(r.accept(_fix(sequence: 41, hops: 2)), isFalse);
      expect(r.duplicates, 1);
    });

    test('a duplicate is not forwarded, which is what bounds the flood', () {
      final r = router();
      r.accept(_fix(sequence: 41));
      final again = _fix(sequence: 41, hops: 2);
      expect(r.accept(again), isFalse);
      // shouldForward is true only for the sequence we currently hold, and we
      // hold it because we accepted it once — a second arrival adds nothing to
      // pass on.
      expect(r.duplicates, 1);
    });

    test('a newer observation from the same member is accepted', () {
      final r = router();
      expect(r.accept(_fix(sequence: 41)), isTrue);
      expect(r.accept(_fix(sequence: 42)), isTrue);
    });

    test('a reordered older observation is refused', () {
      final r = router();
      expect(r.accept(_fix(sequence: 42)), isTrue);
      expect(r.accept(_fix(sequence: 41)), isFalse);
    });

    /// Sixteen bits wraps every 65536 packets — about nine hours at 2 Hz, which
    /// is the length of the night this app is for, so this is a case that
    /// happens rather than one that theoretically could.
    test('the sequence number wraps without the mesh stalling', () {
      final r = router();
      expect(r.accept(_fix(sequence: 65535)), isTrue);
      expect(r.accept(_fix(sequence: 0)), isTrue);
      expect(r.accept(_fix(sequence: 1)), isTrue);
    });

    test('an observation older than the stale window is refused', () {
      final r = router();
      expect(
        r.accept(_fix(age: const Duration(seconds: 30))),
        isFalse,
      );
      expect(r.stale, 1);
    });

    /// A first-hand packet is one composition closer to the truth and arrives
    /// more often. Folding a second-hand copy in beside it would put the same
    /// walk into the filter twice, at a worse sigma.
    test('a relayed copy is refused for somebody we can hear directly', () {
      final r = router();
      expect(r.accept(_fix(), directPeers: {_m(2)}), isFalse);
      expect(r.superseded, 1);
    });

    test('a shorter path to the same observation is remembered', () {
      final r = router();
      r.accept(_fix(sequence: 41, hops: 3));
      // Same observation, better route. Not applied again — that would double
      // count it — but worth knowing for next time.
      expect(r.accept(_fix(sequence: 41, hops: 1)), isFalse);
      expect(r.accept(_fix(sequence: 42, hops: 1)), isTrue);
    });

    test('each hop makes a friend vaguer, never sharper', () {
      final direct = RelayRouter.inflatedSigma(5, 0);
      final one = RelayRouter.inflatedSigma(5, 1);
      final four = RelayRouter.inflatedSigma(5, 4);

      expect(direct, 5);
      expect(one, greaterThan(direct));
      expect(four, greaterThan(one));
    });
  });

  group('the relay frame', () {
    test('round-trips everything it carries', () {
      final bytes = RelayFrame.encode(
        groupKey: _key,
        origin: _m(7),
        sequence: 4242,
        hops: 3,
        age: const Duration(milliseconds: 1500),
        position: const Vec2(12.34, -56.78),
        sigmaM: 9.25,
      );
      final back = RelayFrame.decode(bytes, groupKey: _key);

      expect(back.origin.value, _m(7).value);
      expect(back.sequence, 4242);
      expect(back.hops, 3);
      expect(back.age, const Duration(milliseconds: 1500));
      expect(back.position.x, closeTo(12.34, 0.01));
      expect(back.position.y, closeTo(-56.78, 0.01));
      expect(back.sigmaM, closeTo(9.25, 0.25));
    });

    test('fits in one control message with room to spare', () {
      expect(RelayFrame.length, lessThan(64));
    });

    /// Without the tag, anybody in radio range could invent a position for a
    /// member they have never met and move a dot on somebody's screen.
    test('a frame written under another key is refused', () {
      final bytes = RelayFrame.encode(
        groupKey: _other,
        origin: _m(7),
        sequence: 1,
        hops: 1,
        age: Duration.zero,
        position: const Vec2(1, 2),
        sigmaM: 3,
      );
      expect(
        () => RelayFrame.decode(bytes, groupKey: _key),
        throwsA(isA<PacketFormatException>()),
      );
    });

    test('a tampered body no longer authenticates', () {
      final bytes = RelayFrame.encode(
        groupKey: _key,
        origin: _m(7),
        sequence: 1,
        hops: 1,
        age: Duration.zero,
        position: const Vec2(1, 2),
        sigmaM: 3,
      );
      bytes[RelayFrame.bodyLength - 3] ^= 0xFF;
      expect(
        () => RelayFrame.decode(bytes, groupKey: _key),
        throwsA(isA<PacketFormatException>()),
      );
    });

    test('a position past the range clamps rather than wrapping', () {
      final bytes = RelayFrame.encode(
        groupKey: _key,
        origin: _m(7),
        sequence: 1,
        hops: 1,
        age: Duration.zero,
        position: const Vec2(5000, 0),
        sigmaM: 3,
      );
      final back = RelayFrame.decode(bytes, groupKey: _key);
      // Far away in that direction — degraded but true. A wrapped int16 would
      // have put them behind us.
      expect(back.position.x, closeTo(RelayFrame.positionMaxM, 0.01));
    });
  });

  group('composing a relayed friend into our own frame', () {
    final bob = PeerId('bob');
    final carol = PeerId('carol');
    const caps = DeviceCapabilities(platform: 'android');

    int sec(double s) => (s * kMicrosPerSecond).round();

    PeerPacketEvent packet(int t, PeerId id, {int seq = 1, Vec2 p = Vec2.zero}) =>
        PeerPacketEvent(
          t,
          peerId: id,
          state: PeerState(
            sequence: seq,
            peerTime: t,
            position: p,
            positionSigma: 2.0,
            heading: 0,
            headingSigma: 0.2,
            stepCount: 0,
            motionState: MotionState.walking,
            capabilities: caps,
          ),
        );

    /// An engine that can place Bob: Bob's packets, plus a rendezvous to anchor
    /// the filter and put him at a known offset from us.
    Engine engineWithBob() {
      final e = Engine(selfCapabilities: caps);
      e.handle(packet(sec(1), bob));
      e.handle(UserActionEvent(sec(1), action: UserAction.rendezvous, peerId: bob));
      e.handle(packet(sec(2), bob, seq: 2, p: const Vec2(0, 20)));
      return e;
    }

    test('a friend forwarded by somebody we cannot place is dropped', () {
      final e = Engine(selfCapabilities: caps);
      e.handle(RelayedPeerEvent(
        sec(1),
        peerId: carol,
        viaPeerId: bob,
        sequence: 1,
        position: const Vec2(10, 0),
        sigmaM: 4,
      ));

      expect(e.relayedUnplaceable, 1);
      expect(e.relayedApplied, 0);
    });

    /// The composition. Bob is twenty metres north of us; Bob says Carol is ten
    /// metres east of *him*; so Carol is ten east and twenty north of us.
    test("the relay's frame becomes ours, and the offsets add", () {
      final e = engineWithBob();
      final bobFromUs = e.snapshot().peers[bob]!.position!;

      e.handle(RelayedPeerEvent(
        sec(3),
        peerId: carol,
        viaPeerId: bob,
        sequence: 1,
        position: const Vec2(10, 0),
        sigmaM: 4,
      ));

      expect(e.relayedApplied, 1);
      final carolFromUs = e.snapshot().peers[carol]!.position!;
      expect(carolFromUs.x, closeTo(bobFromUs.x + 10, 0.5));
      expect(carolFromUs.y, closeTo(bobFromUs.y, 0.5));
    });

    test('a relayed friend is drawn vaguer than the friend who relayed them',
        () {
      final e = engineWithBob();
      e.handle(RelayedPeerEvent(
        sec(3),
        peerId: carol,
        viaPeerId: bob,
        sequence: 1,
        position: const Vec2(10, 0),
        sigmaM: 4,
      ));

      final peers = e.snapshot().peers;
      expect(peers[carol]!.sigmaM, greaterThan(peers[bob]!.sigmaM!));
      expect(peers[carol]!.hops, 1);
    });

    test('a friend who walks into range stops being a rumour', () {
      final e = engineWithBob();
      e.handle(RelayedPeerEvent(
        sec(3),
        peerId: carol,
        viaPeerId: bob,
        sequence: 1,
        position: const Vec2(10, 0),
        sigmaM: 4,
      ));
      expect(e.snapshot().peers[carol]!.hops, 1);

      e.handle(packet(sec(4), carol));
      expect(e.snapshot().peers[carol]!.hops, 0);
    });

    test('a relayed position is kept out of the steps-only shadow filter', () {
      final e = engineWithBob();
      e.focusOn(carol);
      e.handle(RelayedPeerEvent(
        sec(3),
        peerId: carol,
        viaPeerId: bob,
        sequence: 1,
        position: const Vec2(10, 0),
        sigmaM: 4,
      ));

      // The shadow filter answers "what do the steps alone say". A relayed
      // position is somebody else's radio and three people's dead reckoning.
      expect(e.stepsOnly.anchored, isFalse);
    });

    /// The rotation is the half of the composition that no closed-loop test can
    /// see, so it gets a test that can. Bob's frame is turned a quarter turn
    /// from ours; the same vector he reports therefore has to land somewhere
    /// different on our screen than it would if the rotation were dropped.
    test("the relay's frame offset is applied, not ignored", () {
      final e = engineWithBob();
      e.focusOn(bob);

      // Turned directly rather than through a measurement. Walking together
      // would also work, but it pins the pair's separation to zero on the way —
      // and this test needs Bob somewhere other than on top of us.
      e.fusion.rotateFrameOffset(math.pi / 2);
      final theta = e.fusion.frameOffsetRad;
      expect(theta.abs(), greaterThan(0.5), reason: 'the setup must rotate Bob');

      final bobFromUs = e.fusion.relativePosition;
      e.handle(RelayedPeerEvent(
        sec(4),
        peerId: carol,
        viaPeerId: bob,
        sequence: 1,
        position: const Vec2(10, 0),
        sigmaM: 4,
      ));

      final carolFromUs = e.snapshot().peers[carol]!.position!;
      final offset = carolFromUs - bobFromUs;

      // Ten metres, still — a rotation does not change a length — but pointing
      // where Bob's east points in our frame, not where ours does.
      expect(offset.norm, closeTo(10, 1.5));
      final expected = const Vec2(10, 0).rotated(theta);
      expect(offset.x, closeTo(expected.x, 1.5));
      expect(offset.y, closeTo(expected.y, 1.5));
      // And the whole point: it is not simply ten metres east of Bob.
      expect(offset.x, isNot(closeTo(10, 1.5)));
    });
  });
}
