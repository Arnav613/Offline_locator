import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';

const _caps = DeviceCapabilities(platform: 'android');

final _bob = PeerId('bob');
final _carol = PeerId('carol');

Engine _engine() => Engine(selfCapabilities: _caps);

int _sec(double s) => (s * kMicrosPerSecond).round();

/// A phone facing [heading] radians clockwise from the reference frame's north.
///
/// Negated in the z term for the same reason [HeadingTracker] negates raw yaw:
/// the quaternion counts counter-clockwise about the vertical, every bearing in
/// this project counts clockwise.
Quat _facing(double heading) =>
    Quat(math.cos(heading / 2), 0, 0, math.sin(-heading / 2));

PeerPacketEvent _packet(
  int t,
  PeerId id, {
  int seq = 1,
  Vec2 position = Vec2.zero,
}) =>
    PeerPacketEvent(
      t,
      peerId: id,
      state: PeerState(
        sequence: seq,
        peerTime: t,
        position: position,
        positionSigma: 2.0,
        heading: 0,
        headingSigma: 0.2,
        stepCount: 0,
        motionState: MotionState.walking,
        capabilities: _caps,
      ),
    );

void main() {
  group('tracks', () {
    test('a session with no group runs one track, under the solo id', () {
      final e = _engine();
      expect(e.peerIds, [PeerId.solo]);
      expect(e.snapshot().peers.keys, [PeerId.solo]);
    });

    test('a friend is known from the first event that names them', () {
      final e = _engine();
      e.handle(_packet(_sec(1), _bob));
      e.handle(_packet(_sec(2), _carol));

      expect(e.peerIds, containsAll([_bob, _carol]));
      expect(e.snapshot().peers.length, 3); // solo, bob, carol
    });

    test('the flat fields describe whoever is focused, and follow the focus',
        () {
      final e = _engine();
      e.handle(_packet(_sec(1), _bob, position: const Vec2(10, 0)));
      e.handle(_packet(_sec(2), _carol, position: const Vec2(0, 40)));

      e.focusOn(_bob);
      expect(e.snapshot().peer!.position, const Vec2(10, 0));

      e.focusOn(_carol);
      expect(e.snapshot().peer!.position, const Vec2(0, 40));
    });

    test("one friend's packets never reach another's filter", () {
      final e = _engine();
      e.handle(_packet(_sec(1), _bob, seq: 1));
      e.handle(_packet(_sec(2), _bob, seq: 2, position: const Vec2(5, 0)));

      final peers = e.snapshot().peers;
      expect(peers[_bob]!.lastSeen, _sec(2));
      // Carol has never been heard from, so she has no track at all — not a
      // track that has quietly absorbed Bob's movement.
      expect(peers.containsKey(_carol), isFalse);
    });
  });

  group('alignment redefines this phone, not one relationship', () {
    /// Aligning with one friend adopts a new local north, and every *other*
    /// friend's estimate is expressed in that north. This is the multi-peer form
    /// of the mirrored-frame bug: nobody has moved, so nothing on screen may
    /// move, and no closed-loop test can see the failure because closure error
    /// is invariant under a rotation.
    test("a second alignment does not swing the first friend's frame offset",
        () {
      final e = _engine();

      // Face north, hear from both friends, align with Bob.
      e.handle(AttitudeEvent(_sec(1), attitude: _facing(0)));
      e.handle(_packet(_sec(1), _bob));
      e.handle(_packet(_sec(1), _carol));
      e.handle(UserActionEvent(_sec(2), action: UserAction.align, peerId: _bob));

      e.focusOn(_carol);
      final carolBefore = e.snapshot().frameOffsetRad;

      // Now turn ninety degrees and align with Carol. That redefines north.
      e.handle(AttitudeEvent(_sec(3), attitude: _facing(math.pi / 2)));
      e.handle(
          UserActionEvent(_sec(4), action: UserAction.align, peerId: _carol));

      // Carol's offset is now zero by construction — that is what the gesture
      // asserts. Bob's must have turned with the frame, by the same ninety
      // degrees, because Bob did not move and every bearing in the new frame is
      // ninety degrees lower than it was in the old one.
      expect(e.snapshot().frameOffsetRad, closeTo(0, 1e-9));

      e.focusOn(_bob);
      final bobAfter = e.snapshot().frameOffsetRad;
      expect(bobAfter, closeTo(math.pi / 2, 1e-6));

      // And Carol's own offset before this alignment was the aligned zero, so
      // the test is measuring a real change rather than two zeroes agreeing.
      expect(carolBefore, isNot(closeTo(bobAfter, 1e-3)));
    });

    test('one alignment anywhere in the group aligns the phone', () {
      final e = _engine();
      e.handle(AttitudeEvent(_sec(1), attitude: _facing(0)));
      e.handle(_packet(_sec(1), _bob));
      expect(e.isAligned, isFalse);

      e.handle(UserActionEvent(_sec(2), action: UserAction.align, peerId: _bob));
      expect(e.isAligned, isTrue);
    });
  });

  group('logs recorded before groups existed', () {
    test('a peer event with no identifier replays as the solo friend', () {
      final decoded = Event.fromJson({
        't': 1000,
        'e': 'link',
        's': 'connected',
        'r': -60,
      });
      expect((decoded as LinkEvent).peerId, PeerId.solo);
    });

    test('a solo event writes no identifier at all', () {
      const e = LinkEvent(1000, state: LinkState.connected);
      expect(e.toJson().containsKey('p'), isFalse);
    });

    test('a named friend survives a round trip', () {
      final e = _packet(1000, _bob);
      final back = Event.fromJson(e.toJson()) as PeerPacketEvent;
      expect(back.peerId, _bob);
    });
  });
}
