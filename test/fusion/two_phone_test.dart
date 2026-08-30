/// Two phones, two engines, and the wire format in between.
///
/// The one measurement the plan says to track from Phase 3 onward is the
/// relative vector error at the ten-minute mark on the BLE-only path. That
/// number can only be taken with two devices in a room, and the link has never
/// carried a real packet between two of them. What can be done here — and what
/// this file does — is run the identical code path against a pair of synthetic
/// walks whose true answer is known exactly, so that the number, whatever it
/// turns out to be on hardware, cannot silently regress in between.
///
/// ## How the two frames are made to disagree
///
/// Each phone's local frame has an arbitrary yaw origin, and the whole point of
/// the filter is that it does not know the rotation between them. The simulation
/// creates that rotation honestly rather than by rotating coordinates afterwards:
/// phone B's route is *scripted* in B's own frame with every leg heading shifted
/// by theta, so B's sensors, attitude quaternion and magnetometer are all
/// internally consistent with a phone that thinks north is somewhere else.
/// Nothing in either log knows the other exists.
library;

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ble/packet_codec.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/types.dart';

/// Rotation from B's frame into A's, radians counter-clockwise — the quantity
/// `EngineState.frameOffsetRad` is supposed to recover. Bearings run the other
/// way, so a bearing in B's frame is this much *larger* than the same physical
/// bearing in A's; that is why the leg headings below have it added.
const double kFrameOffset = 0.6;

const double _rad = math.pi / 180;

/// Legs walked by A, in the world frame, which is also A's frame.
///
/// A closes its loop and B does not, so the pair **end far apart**, and that is
/// deliberate. The obvious scripting — two closed loops, both back at the
/// origin — makes the whole exercise degenerate: both estimators return to their
/// own start, so subtracting the two reported positions gives nearly the right
/// answer *whatever* the frame offset is, and a filter that had learnt nothing
/// scores the same as one that had learnt everything. Measured on that version:
/// 1.29 m from naive subtraction and 1.29 m from the filter, identical to the
/// centimetre. Ending apart is what makes the rotation matter.
List<WalkLeg> _routeA() => [
      WalkLeg.walk(0, 120), // the leg they walk together
      WalkLeg.walk(90, 160),
      WalkLeg.walk(180, 120),
      WalkLeg.walk(270, 160),
    ];

/// The same, for B, written in B's own frame.
///
/// The first leg is the same physical walk as A's first leg — they set off side
/// by side — which is why its heading is A's plus the frame offset. After that
/// B goes its own way and stops, roughly 240 m from where A ends up. Path
/// lengths are matched so both recordings run out at the same moment.
List<WalkLeg> _routeB() {
  const shift = kFrameOffset / _rad;
  return [
    WalkLeg.walk(0 + shift, 120),
    WalkLeg.walk(270 + shift, 220),
    WalkLeg.walk(180 + shift, 220),
  ];
}

class _Pair {
  final Engine a;
  final Engine b;
  final Duration duration;
  final int packets;

  /// Where each phone truly ended, in its **own** frame, straight from the
  /// generator's answer key.
  final Vec2 trueEndA;
  final Vec2 trueEndB;

  const _Pair({
    required this.a,
    required this.b,
    required this.duration,
    required this.packets,
    required this.trueEndA,
    required this.trueEndB,
  });

  /// The answer: where B truly is relative to A, in A's frame.
  ///
  /// Derived from the frame offset the routes were *built* with rather than
  /// written down separately, so the fixture cannot drift away from the geometry
  /// it is supposed to describe.
  Vec2 get trueRelative => trueEndB.rotated(kFrameOffset) - trueEndA;

  /// What a phone would report if it naively subtracted the two dead-reckoned
  /// positions, ignoring the fact that they are in different frames. The
  /// mistake the relative filter exists to prevent.
  Vec2 get naiveRelative =>
      a.snapshot().peer!.position - a.snapshot().selfPosition;

  /// The same subtraction with the frame offset applied *exactly*, using the
  /// value the fixture was built with rather than the one the filter estimated.
  ///
  /// The ceiling. No filter can beat this without correcting the dead reckoning
  /// itself, which this one deliberately never does — so the gap between it and
  /// [fusedError] is the filter's entire contribution to the error, separated
  /// from the two odometers feeding it.
  Vec2 get perfectThetaRelative =>
      a.snapshot().peer!.position.rotated(kFrameOffset) -
      a.snapshot().selfPosition;

  double get fusedError => (a.snapshot().relativePosition! - trueRelative).norm;
  double get naiveError => (naiveRelative - trueRelative).norm;
  double get perfectThetaError => (perfectThetaRelative - trueRelative).norm;

  /// Each phone's own dead-reckoning error, against its own answer key.
  double get selfErrorA => (a.snapshot().selfPosition - trueEndA).norm;
  double get selfErrorB => (b.snapshot().selfPosition - trueEndB).norm;
}

/// Runs both walks through their own engines, exchanging state packets over the
/// real codec at [packetHz], and returns both engines at the end.
///
/// [rendezvousAt] fires "we're together" at each listed moment.
_Pair _runPair({
  List<Duration> rendezvousAt = const [Duration.zero],
  bool align = true,
  Duration alignAt = const Duration(seconds: 3),
  double packetHz = 2,
  bool exchangePackets = true,
  double headingDriftRadPerMin = 0,
  EngineConfig? config,
}) {
  final truthA = SyntheticWalk.generate(SyntheticConfig(
    seed: 11,
    legs: _routeA(),
    headingDriftRadPerMin: headingDriftRadPerMin,
  ));
  final truthB = SyntheticWalk.generate(SyntheticConfig(
    seed: 22,
    legs: _routeB(),
    headingDriftRadPerMin: headingDriftRadPerMin,
  ));

  final logA = LogPlayer.parse(truthA.lines);
  final logB = LogPlayer.parse(truthB.lines);

  final a = Engine(selfCapabilities: logA.header.capabilities, config: config);
  final b = Engine(selfCapabilities: logB.header.capabilities, config: config);

  // Both phones are told the link is up before anything else happens, at an
  // RSSI that reads as touching distance — they are standing next to each other
  // at the door.
  a.handle(const LinkEvent(0, state: LinkState.connected, rssi: -38));
  b.handle(const LinkEvent(0, state: LinkState.connected, rssi: -38));
  a.handle(const UserActionEvent(0, action: UserAction.sessionStart));
  b.handle(const UserActionEvent(0, action: UserAction.sessionStart));

  final actions = <(Micros, UserAction)>[
    for (final r in rendezvousAt) (r.inMicroseconds, UserAction.rendezvous),
    if (align) (alignAt.inMicroseconds, UserAction.align),
  ]..sort((x, y) => x.$1.compareTo(y.$1));

  final packetPeriod = (kMicrosPerSecond / packetHz).round();

  var ai = 0, bi = 0, acti = 0;
  var nextPacket = 0;
  var seq = 0;
  var packets = 0;
  var now = 0;

  /// Sends each phone's state to the other, through encode and decode, so that
  /// wire quantisation is part of the measurement rather than assumed away.
  void exchange(Micros t) {
    PeerPacketEvent packet(Engine from) {
      final s = from.snapshot();
      final wire = StatePacket.encode(PeerState(
        sequence: seq,
        peerTime: s.now,
        position: s.selfPosition,
        positionSigma: s.selfPositionSigma,
        heading: s.selfHeading,
        headingSigma: s.selfHeadingSigma,
        stepCount: s.stepCount,
        motionState: s.motionState,
        capabilities: s.selfCapabilities,
      ));
      return PeerPacketEvent(t, state: StatePacket.decode(wire));
    }

    final fromA = packet(a);
    final fromB = packet(b);
    b.handle(fromA);
    a.handle(fromB);
    seq++;
    packets++;
  }

  while (ai < logA.events.length || bi < logB.events.length) {
    final ta = ai < logA.events.length ? logA.events[ai].t : null;
    final tb = bi < logB.events.length ? logB.events[bi].t : null;
    final takeA = tb == null || (ta != null && ta <= tb);
    now = takeA ? ta! : tb;

    // User actions land first at their moment, so that a window
    // opened at t contains the steps taken at t.
    while (acti < actions.length && actions[acti].$1 <= now) {
      final (t, action) = actions[acti];
      a.handle(UserActionEvent(t, action: action));
      b.handle(UserActionEvent(t, action: action));
      acti++;
    }

    if (takeA) {
      a.handle(logA.events[ai++]);
    } else {
      b.handle(logB.events[bi++]);
    }

    if (exchangePackets && now >= nextPacket) {
      exchange(now);
      nextPacket = now + packetPeriod;
    }
  }

  return _Pair(
    a: a,
    b: b,
    duration: Duration(microseconds: now),
    packets: packets,
    trueEndA: truthA.trueEndPosition,
    trueEndB: truthB.trueEndPosition,
  );
}

void main() {
  group('the simulation itself', () {
    test('is long enough and separated enough to mean anything', () {
      final p = _runPair();
      expect(p.duration.inMinutes, greaterThanOrEqualTo(5),
          reason: 'a drift measurement over one minute measures nothing');
      expect(p.packets, greaterThan(500));

      // A's loop closes, so its own drift is readable directly and is small
      // enough not to be what the relative numbers below are measuring.
      expect(p.a.snapshot().selfPosition.norm, lessThan(8.0));

      expect(p.trueRelative.norm, greaterThan(150),
          reason: 'they have to end genuinely far apart, or the frame offset '
              'cannot show up in the answer at all');
    });

    test("neither phone's log knows the other exists", () {
      // Guards the thing that would quietly invalidate every number here: if the
      // two logs shared a frame, the offset would be zero and the filter would
      // look like it had solved a problem that was never posed.
      final p = _runPair(exchangePackets: false);
      expect(p.a.snapshot().peer, isNull);
      expect(p.b.snapshot().peer, isNull);
      expect(p.a.snapshot().stats.peerPackets, 0);
    });
  });

  group('the link', () {
    test('carries the peer through the real wire format', () {
      final p = _runPair();
      final s = p.a.snapshot();
      expect(s.peer, isNotNull);
      expect(s.tier, RangingTier.linked);
      expect(s.stats.peerPackets, greaterThan(500));
      expect(s.stats.peerDiscontinuities, 0,
          reason: 'every packet in a clean run should turn into a hop');
    });

    test('the peer reports a frame this phone cannot use directly', () {
      // The mistake the whole design exists to prevent, made visible. The peer's
      // position is a perfectly good number in a frame we have no access to, and
      // subtracting it from ours produces an answer that is wrong by the
      // rotation between them — badly wrong, and confidently so.
      //
      // Unaligned on purpose: aligning is precisely what gives the two phones a
      // frame they *can* share, so the mistake this guards against is only
      // available to a pair who never did it.
      final p = _runPair(align: false);
      final naiveError = (p.naiveRelative - p.trueRelative).norm;
      expect(naiveError, greaterThan(100),
          reason: 'a 0.6 rad rotation across 240 m of separation; got '
              '${naiveError.toStringAsFixed(1)} m');
    });
  });

  group('aligning', () {
    /// The correction that replaced walking together, and now the only thing
    /// that gives the pair a common frame at all.
    test('gives the two phones a frame they agree on', () {
      final aligned = _runPair();
      final not = _runPair(align: false);
      expect(aligned.fusedError, lessThan(not.fusedError),
          reason: 'aligned ${aligned.fusedError.toStringAsFixed(1)} m against '
              'unaligned ${not.fusedError.toStringAsFixed(1)} m');
      expect(aligned.a.snapshot().aligned, isTrue);
    });

    /// The gesture is worth nothing if it silently does not take, which is
    /// exactly what happens when it is made before the heading tracker has a
    /// yaw to adopt — `alignToSharedNorth` returns false and the pair carry on
    /// believing they share a north they never established.
    test('does not take before there is a heading to adopt', () {
      final p = _runPair(alignAt: Duration.zero);
      expect(p.a.snapshot().aligned, isFalse,
          reason: 'an alignment at t=0 has no attitude behind it yet');
    });
  });

  /// Nothing observes the frame offset any more.
  ///
  /// The walk-together window did, and it has been removed: shared north now
  /// comes only from `UserAction.align`, which sets each phone's own PDR frame
  /// while the two are held together rather than estimating the angle between
  /// them afterwards. What has to stay true is that the filter does not invent
  /// an offset it was never told — a confident wrong north points the user in
  /// the wrong direction with no cone to warn them.
  group('the frame offset', () {
    test('stays unknown, and says so, when nothing has established north', () {
      final p = _runPair(align: false);
      expect(p.a.snapshot().frameOffsetSigmaRad, greaterThan(0.6),
          reason: 'a rendezvous pins position and says nothing about north; '
              'reporting a confident offset here would be inventing one');
    });

    test('is no more certain on one phone than the other', () {
      // Both phones run the identical filter over their own sensors and the
      // packets they receive, with no state exchanged and no master. Neither
      // may end up more sure about north than the other.
      final p = _runPair(align: false);
      expect(
        (p.a.snapshot().frameOffsetSigmaRad -
                p.b.snapshot().frameOffsetSigmaRad)
            .abs(),
        lessThan(0.1),
      );
    });
  });

  group('the relative vector', () {
    test('points the right way after seven minutes apart', () {
      // Bearing is the half of the Phase 3 budget the filter actually controls,
      // and the half that matters more — "she is that way, 200 m" is useful
      // even when the 200 m is loose. Measured at 1.9 degrees over 242 m of
      // separation, against a budget of 30.
      final p = _runPair();
      final a = p.a.snapshot();
      final bearingError = angleDiff(a.bearingRad!, p.trueRelative.bearing).abs();

      expect(a.relativePosition, isNotNull);
      expect(bearingError, lessThan(30 * _rad),
          reason: 'bearing off by ${(bearingError / _rad).toStringAsFixed(1)} '
              'deg over ${p.trueRelative.norm.toStringAsFixed(0)} m');
    });

    test('is not itself what limits the answer', () {
      // The assertion that actually says whether the filter is any good, and it
      // needs the distance error taken apart to make sense of it.
      //
      // Measured: the filter is 38.3 m out over 242 m of separation, which is
      // nowhere near the plan's 5 m. Handed the exact frame offset instead of
      // its own estimate, it would be 38.2 m out — and B's own dead reckoning is
      // 38.7 m out on its own, over 560 m of walking. The whole error is the
      // peer's odometer. The filter contributes about a tenth of a metre.
      //
      // Which is also why B is 6.9% out where A is 0.2%: A walks a closed loop
      // and B does not. A loop hides step-length error by construction, an open
      // path shows all of it. Nothing here will improve until step length is
      // estimated rather than assumed.
      final p = _runPair();
      expect(p.fusedError - p.perfectThetaError, lessThan(2.0),
          reason: 'filter ${p.fusedError.toStringAsFixed(1)} m against a '
              'ceiling of ${p.perfectThetaError.toStringAsFixed(1)} m');
      expect(p.perfectThetaError, closeTo(p.selfErrorB, 0.25 * p.selfErrorB),
          reason: 'the residual should be the peer walking off, and nothing '
              'else: peer is ${p.selfErrorB.toStringAsFixed(1)} m out');
    });

    /// **This used to assert 4.1x, and the 4.1x was walk-together.**
    ///
    /// The old margin came almost entirely from the filter recovering the frame
    /// offset off the angle between two side-by-side paths. With that window
    /// removed, an aligned pair share a frame from the start — so subtracting
    /// the peer's reported position is no longer a mistake, and the filter's
    /// remaining edge over it is small, because both are then limited by the
    /// same dead reckoning. Measured at 33.6 m fused against 36.7 m naive.
    ///
    /// What is left is still worth having: the fused answer is never worse, it
    /// folds in radio range, and it carries an honest cone. But the headline
    /// ratio is gone, and loosening the old threshold to keep the test green
    /// would have hidden that. If the frame offset ever needs *estimating*
    /// again rather than gestured, this is the number that says so.
    test('is not beaten by naive subtraction once both have aligned', () {
      final p = _runPair();
      expect(p.fusedError, lessThanOrEqualTo(p.naiveError),
          reason: 'fused ${p.fusedError.toStringAsFixed(1)} m against naive '
              '${p.naiveError.toStringAsFixed(1)} m');
    });

    test('the uncertainty it reports actually covers the error it makes', () {
      // The failure that would matter most in a venue is not being wrong — dead
      // reckoning is always wrong — it is being wrong while claiming not to be.
      // A cone that excluded the peer's real position would send someone
      // confidently in the wrong direction, and they would not come back.
      final p = _runPair();
      expect(p.a.snapshot().relativeSigmaM, greaterThan(p.fusedError),
          reason: 'claims ${p.a.snapshot().relativeSigmaM.toStringAsFixed(1)} m, '
              'is ${p.fusedError.toStringAsFixed(1)} m out');
    });

    test('is reported by both phones as the same vector, reversed', () {
      // Both run the identical filter over their own sensors and the packets
      // they receive. No state is exchanged and there is no master, so the two
      // answers agreeing is a property that has to be checked rather than one
      // that is arranged.
      final p = _runPair();
      final fromA = p.a.snapshot().relativePosition!;
      final fromB = p.b.snapshot().relativePosition!;

      // B's answer is in B's frame; rotating it into A's is what the offset is
      // for. Then it should be A's answer with the sign flipped.
      final bInAsFrame = fromB.rotated(p.a.snapshot().frameOffsetRad);
      final disagreement = (fromA + bInAsFrame).norm;
      expect(disagreement, lessThan(0.25 * p.trueRelative.norm),
          reason: 'A says $fromA, B says $fromB, disagreeing by '
              '${disagreement.toStringAsFixed(1)} m');
    });

    test('is refused outright until something anchors it', () {
      final p = _runPair(rendezvousAt: const []);
      final a = p.a.snapshot();
      expect(a.relativePosition, isNull,
          reason: 'the pair exchanged hundreds of packets and never once '
              'established where either of them was relative to the other');
      expect(a.distanceM, isNull);
      expect(a.uncertaintyConeRad, closeTo(math.pi, 1e-9));
    });

    test('grows more uncertain the longer since the pair last met', () {
      final once = _runPair(rendezvousAt: const [Duration.zero]);
      final often = _runPair(rendezvousAt: const [
        Duration.zero,
        Duration(minutes: 2),
        Duration(minutes: 4),
        Duration(minutes: 6),
      ]);

      expect(often.a.snapshot().relativeSigmaM,
          lessThan(once.a.snapshot().relativeSigmaM),
          reason: 'drift is bounded by time since the last meetup, which is the '
              'premise the whole design rests on');
      expect(often.a.snapshot().stats.rendezvousResets, greaterThan(1));
    });
  });

  group('what the pair are told to do', () {
    test('never proposes a reset during a walk, however close they are', () {
      // Both routes are continuous walking at touching-distance RSSI, so the
      // only condition keeping the prompt down is the still requirement — and
      // it has to be enough on its own. A prompt that fires while the pair are
      // walking past each other would reset the estimate to a separation they
      // do not have. The detector's own file covers the accepting cases; the
      // synthetic never stands still, so this is the half it can test.
      final p = _runPair(rendezvousAt: const []);
      expect(p.a.rendezvous.proposalCount, 0);
      expect(p.a.snapshot().rendezvousProposed, isFalse);
      expect(p.a.snapshot().stats.rendezvousResets, 0);
    });

    test('a session that never syncs ends up asking for one', () {
      final p = _runPair(rendezvousAt: const [Duration.zero]);
      expect(p.a.snapshot().syncNudge, isTrue,
          reason: 'with no idea which way the peer is going, uncertainty past '
              'the nudge threshold is the honest state to be in');
    });

    test('finding each other again puts the estimate back to zero', () {
      // The whole point of the feature, end to end on the synthetic pair: they
      // walk apart, the frames drift, and then they stand together with a
      // touching-distance link — and the estimate comes back on its own.
      final p = _runPair(rendezvousAt: const [Duration.zero]);
      final apart = p.a.snapshot().distanceM;
      expect(apart, isNotNull);
      expect(apart!, greaterThan(5.0),
          reason: 'they have to actually be apart for the reunion to mean '
              'anything');

      // Both phones sitting still next to each other, exactly as
      // `RendezvousDetector` requires, for longer than its five-second hold.
      var t = p.a.now;
      for (var i = 0; i < 1200; i++) {
        t += 10000;
        p.a.handle(ImuEvent(t, accel: const Vec3(0, 0, 9.81), gyro: Vec3.zero));
        if (i % 50 == 0) {
          p.a.handle(PeerPacketEvent(
            t,
            state: PeerState(
              sequence: 10000 + i,
              peerTime: t,
              position: p.b.snapshot().selfPosition,
              positionSigma: 2.0,
              heading: 0,
              headingSigma: 0.2,
              stepCount: 0,
              motionState: MotionState.still,
              capabilities: const DeviceCapabilities(platform: 'android'),
            ),
          ));
          p.a.handle(LinkEvent(t, state: LinkState.connected, rssi: -40));
        }
      }

      final s = p.a.snapshot();
      expect(s.lastAutoTogether, isNotNull,
          reason: 'nobody tapped anything; the radio and the still detector '
              'agreed the pair had met');
      expect(s.distanceM!, lessThan(1.0));
      expect(s.stats.autoTogetherResets, 1);
    });
  });
}
