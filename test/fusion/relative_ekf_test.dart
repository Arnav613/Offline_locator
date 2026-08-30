import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/fusion/fusion_config.dart';
import 'package:offline_location/core/fusion/relative_ekf.dart';
import 'package:offline_location/core/types.dart';

Micros _sec(double s) => (s * kMicrosPerSecond).round();

/// A displacement of [length] metres on [bearing], radians clockwise from north.
Vec2 _leg(double bearing, double length) =>
    Vec2(math.sin(bearing), math.cos(bearing)) * length;

/// The same physical vector as [inOurFrame], written down by a peer whose frame
/// is rotated from ours by [theta].
///
/// Inverts the filter's own convention rather than restating it: theta rotates
/// peer-frame vectors counter-clockwise into ours, so going the other way turns
/// clockwise. Deriving the fixture from the definition means a sign error in the
/// filter cannot be matched by the same sign error in the test.
Vec2 _asPeerRecordedIt(Vec2 inOurFrame, double theta) =>
    inOurFrame.rotated(-theta);

void main() {
  group('the prior', () {
    test('reports no anchor and an unusable sigma before any measurement', () {
      final f = RelativeEkf();
      expect(f.anchored, isFalse);
      expect(f.positionSigmaM, greaterThan(100.0));
      expect(f.frameOffsetSigmaRad, greaterThan(1.5));
      expect(f.frameOffsetConfident, isFalse);
    });

    test('prediction alone never anchors anything', () {
      final f = RelativeEkf();
      for (var i = 0; i < 50; i++) {
        f.predictSelf(_leg(0.3, 0.7), varianceM2: 0.05);
        f.predictPeer(_leg(1.2, 0.7), sigmaM: 0.2);
      }
      expect(f.anchored, isFalse,
          reason: 'dead reckoning on both ends says where they went, never '
              'where they are relative to each other');
      expect(f.positionSigmaM, greaterThan(100.0));
    });
  });

  group('prediction', () {
    test('our own step shortens the vector to the peer by exactly what we walked', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictSelf(const Vec2(3, 4), varianceM2: 0.01);

      expect(f.relativePosition.x, closeTo(-3, 1e-9));
      expect(f.relativePosition.y, closeTo(-4, 1e-9));
    });

    test('our own step does not touch the frame offset', () {
      // Our displacement is already in our own frame, so the rotation between
      // the frames cannot enter. This is half the reason the state is peer
      // relative to us rather than the other way round.
      final f = RelativeEkf();
      f.updateRendezvous(0);
      final before = f.frameOffsetSigmaRad;
      for (var i = 0; i < 100; i++) {
        f.predictSelf(_leg(0.2, 0.7), varianceM2: 0.05);
      }
      expect(f.frameOffsetSigmaRad, closeTo(before, 1e-12));
    });

    test("the peer's hop is rotated by the frame offset before it is applied", () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      // Force a known offset by observing it, so the rotation is not applied
      // against a theta of zero where every convention looks the same.
      f.updateWalkTogether(
        _sec(10),
        selfDelta: _leg(0, 20),
        peerDelta: _asPeerRecordedIt(_leg(0, 20), 0.5),
        headingSigmaRad: 0.01,
      );
      expect(f.frameOffsetRad, closeTo(0.5, 0.02));

      final before = f.relativePosition;
      f.predictPeer(_asPeerRecordedIt(_leg(0, 10), 0.5), sigmaM: 0.1);
      final moved = f.relativePosition - before;

      // The peer walked ten metres north *in the world*; whatever they wrote
      // down in their own frame, that is what the filter must apply in ours.
      expect(moved.x, closeTo(0, 0.3));
      expect(moved.y, closeTo(10, 0.3));
    });

    test('a long gap in peer contact is charged more uncertainty than a short one', () {
      // The frame offset has to be pinned first, or this measures the wrong
      // thing entirely: rotating a five-metre hop by an angle known only to
      // plus or minus pi contributes about fifteen metres of position
      // uncertainty on its own, which swamps the effect under test. That is
      // correct filter behaviour and is asserted separately below.
      double addedVariance(double dt) {
        final f = RelativeEkf();
        f.updateWalkTogether(
          0,
          selfDelta: _leg(0, 20),
          peerDelta: _leg(0, 20),
          headingSigmaRad: 0.001,
        );
        f.updateRendezvous(0);
        final before = f.positionSigmaM;
        f.predictPeer(_leg(0, 5), sigmaM: 0.2, dtSeconds: dt);
        final after = f.positionSigmaM;
        return after * after - before * before;
      }

      // Twelve times the ten-second ceiling, so twelve times the variance.
      expect(addedVariance(120) / addedVariance(1), closeTo(12.0, 0.5),
          reason: 'a peer out of contact for two minutes did not walk there in '
              'a straight line, and the filter must not price it as though '
              'they did');
    });

    test('an unknown frame offset makes the peer walking away expensive', () {
      // The other half of the same arithmetic, and the reason the pair are
      // prompted to walk together after they meet: until theta is known, every
      // metre the peer covers is a metre applied in an uncertain direction.
      final known = RelativeEkf();
      known.updateWalkTogether(
        0,
        selfDelta: _leg(0, 20),
        peerDelta: _leg(0, 20),
        headingSigmaRad: 0.02,
      );
      known.updateRendezvous(0);
      known.predictPeer(_leg(0, 30), sigmaM: 0.5);

      final unknown = RelativeEkf();
      unknown.updateRendezvous(0);
      unknown.predictPeer(_leg(0, 30), sigmaM: 0.5);

      expect(known.positionSigmaM, lessThan(2.0));
      expect(unknown.positionSigmaM, greaterThan(20.0));
    });

    test('a hop with no reported growth still costs something', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      final before = f.positionSigmaM;
      f.predictPeer(_leg(0, 5), sigmaM: 0);
      expect(f.positionSigmaM, greaterThan(before),
          reason: 'a step that the filter is certain about makes it certain of '
              'something it has no right to be');
    });
  });

  group('rendezvous', () {
    test('collapses the relative vector to arm-s length', () {
      final f = RelativeEkf(config: const FusionConfig());
      f.predictSelf(_leg(0, 100), varianceM2: 4);
      f.updateRendezvous(_sec(60));

      expect(f.anchored, isTrue);
      expect(f.relativePosition.norm, lessThan(0.01));
      expect(f.positionSigmaM, closeTo(0.5, 0.05));
    });

    test('does not pretend the pair are exactly co-located', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      expect(f.positionSigmaM, greaterThan(0.1),
          reason: 'told the distance is exactly zero, the filter would blame '
              'the frame offset for every residual it could not explain');
    });

    test('reveals nothing about north when both walked a closed loop', () {
      // The degenerate case, and the one worth pinning down: if both return to
      // where they started, the two frames were never compared and the offset
      // must come out untouched.
      final f = RelativeEkf();
      f.updateRendezvous(0);

      const theta = 0.6;
      // Exact quarter turns. Rounded ones leave the loop a few centimetres
      // open, and the filter — correctly — reads those centimetres as a real
      // comparison of the two frames and moves theta by about a degree. Which
      // is a nice demonstration that the mechanism is live, and useless as an
      // assertion that it stays quiet when it should.
      const quarter = math.pi / 2;
      final route = [
        _leg(0, 20),
        _leg(quarter, 20),
        _leg(2 * quarter, 20),
        _leg(-quarter, 20),
      ];
      for (final leg in route) {
        f.predictSelf(leg, varianceM2: 0.04);
        f.predictPeer(_asPeerRecordedIt(leg, theta), sigmaM: 0.2);
      }

      final sigmaBefore = f.frameOffsetSigmaRad;
      final offsetBefore = f.frameOffsetRad;
      f.updateRendezvous(_sec(120));

      expect(f.frameOffsetRad, closeTo(offsetBefore, 1e-6));
      expect(f.frameOffsetSigmaRad, closeTo(sigmaBefore, 1e-6));
    });

    test('observes north when both walked the same route to a new meeting point', () {
      // The claim [RelativeEkf.updateRendezvous] makes, stated as a test: two
      // people who part at one place and meet at another have recorded the same
      // physical displacement in two different frames, and the angle between
      // those records is the frame offset. Nothing measured it directly.
      const theta = 0.4;
      final f = RelativeEkf();
      f.updateRendezvous(0);

      var t = 0.0;
      for (var loop = 0; loop < 4; loop++) {
        // Out along one bearing and back along another, meeting again at a
        // different spot each time so the geometry is never degenerate.
        for (final leg in [_leg(0.0, 40), _leg(2.0, 30)]) {
          f.predictSelf(leg, varianceM2: 0.02);
          f.predictPeer(_asPeerRecordedIt(leg, theta), sigmaM: 0.15);
        }
        t += 60;
        f.updateRendezvous(_sec(t));
      }

      expect(f.frameOffsetRad, closeTo(theta, 0.05));
      expect(f.frameOffsetSigmaRad, lessThan(0.15));
      expect(f.frameOffsetConfident, isTrue);
    });
  });

  group('walking together', () {
    test('reads the frame offset off the angle between the two paths', () {
      for (final theta in [0.0, 0.4, -0.9, 2.5, -2.9]) {
        final f = RelativeEkf();
        f.updateRendezvous(0);
        final ok = f.updateWalkTogether(
          _sec(30),
          selfDelta: _leg(0.7, 25),
          peerDelta: _asPeerRecordedIt(_leg(0.7, 25), theta),
          headingSigmaRad: 0.02,
        );
        expect(ok, isTrue);
        expect(angleDiff(f.frameOffsetRad, theta).abs(), lessThan(0.02),
            reason: 'theta = $theta');
      }
    });

    test('refuses a window where nobody covered any ground', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      final before = f.frameOffsetRad;

      final ok = f.updateWalkTogether(
        _sec(30),
        selfDelta: _leg(0.7, 1.0),
        peerDelta: _leg(2.0, 1.0),
      );

      expect(ok, isFalse);
      expect(f.frameOffsetRad, before,
          reason: 'the angle between two short vectors is the angle between '
              'their errors, and it would arrive with the tight sigma of a '
              'deliberate measurement attached');
      expect(f.walkTogetherCount, 0);
    });

    test('tightens the frame offset from nothing to usable in one window', () {
      final f = RelativeEkf();
      expect(f.frameOffsetConfident, isFalse);
      f.updateWalkTogether(
        _sec(30),
        selfDelta: _leg(0, 20),
        peerDelta: _asPeerRecordedIt(_leg(0, 20), 1.1),
      );
      expect(f.frameOffsetConfident, isTrue);
      expect(f.anchored, isTrue);
    });
  });

  group('UWB one-way gate', () {
    // UWB used to be treated as ground truth and had no gate at all. It fails
    // exactly the way BLE does — an obstructed path can only ever be *longer*
    // than the direct one, because the receiver ends up timing a reflection —
    // so it is now gated the same way, and for the same reason.

    test('a reading that pulls the pair together is always believed', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 30), sigmaM: 0.5);

      // Far inside the pair's belief, and accepted anyway: nothing in the
      // physics manufactures a *short* time of flight.
      expect(f.updateUwbRange(_sec(10), 4.0), isTrue);
      expect(f.relativePosition.norm, lessThan(30));
    });

    test('a reading that pushes them apart must clear the gate', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 30), sigmaM: 0.2);

      // The pocket case: a body absorbs the direct path and the radio times a
      // bounce instead, so the number comes back metres long. With no gate this
      // arrived carrying a 30 cm sigma and simply moved the estimate.
      expect(f.updateUwbRange(_sec(10), 45.0), isFalse);
      expect(f.relativePosition.norm, closeTo(30, 0.01),
          reason: 'refused means nothing moved');
    });

    test('a small outward correction still gets through', () {
      // The gate must not pin a pair who are genuinely walking apart. The slack
      // is what separates "they moved" from "the path was blocked".
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 30), sigmaM: 0.2);
      expect(f.updateUwbRange(_sec(10), 30.5), isTrue);
    });

    test('nothing is gated before the filter has been anchored', () {
      // The prior is a thousand metres of "could be anywhere". No reading should
      // have to argue with that, so the gate stays out of the way until
      // something has tied the frames together.
      //
      // Note what has to happen first: a range update needs a direction to
      // project onto, and at the origin there is none, so the pair must have
      // moved before this path is reachable at all. Walking without ever
      // meeting is exactly that state — a position, and nothing anchoring it.
      final f = RelativeEkf();
      f.predictPeer(_leg(0, 30), sigmaM: 3.0);
      expect(f.anchored, isFalse);

      // Wildly outward, and accepted: with a prior this wide there is nothing
      // for it to contradict.
      expect(f.updateUwbRange(_sec(1), 300.0), isTrue);
      expect(f.anchored, isTrue);
    });
  });

  group('per-quantity uncertainty', () {
    test('distance and direction are reported separately', () {
      // The two are chosen independently downstream, so each has to state its
      // own uncertainty. A single positional sigma cannot serve both: it is a
      // length, and a bearing comparison needs an angle.
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 40), sigmaM: 2.0);

      expect(f.rangeSigmaM, isPositive);
      expect(f.rangeSigmaM.isFinite, isTrue);
      expect(f.bearingSigmaRad, isPositive);
      expect(f.bearingSigmaRad.isFinite, isTrue);
    });

    test('walking a long way straight out grows the two differently', () {
      // The reason the split matters. Walking in a straight line piles error
      // along the track much faster than across it, so the worst-axis figure
      // that sizes the cone overstates what is known about the *distance*.
      final f = RelativeEkf();
      f.updateRendezvous(0);
      for (var i = 0; i < 20; i++) {
        f.predictPeer(_leg(0, 5), sigmaM: 1.0);
      }
      expect(f.rangeSigmaM, lessThan(f.positionSigmaM));
    });

    test('the direction is unknown at zero separation and the distance is not',
        () {
      // Standing together the bearing genuinely has no answer — atan2(0, 0) is
      // not a direction. The distance, though, is the best-determined number
      // the filter ever produces, and refusing to state it would blank the
      // display at the one moment it is certainly right.
      final f = RelativeEkf();
      f.updateRendezvous(0);

      expect(f.bearingSigmaRad, double.infinity);
      expect(f.rangeSigmaM.isFinite, isTrue);
      expect(f.rangeSigmaM, lessThan(1.0));
    });
  });

  group('UWB', () {
    test('a range pulls the separation toward the measurement', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 30), sigmaM: 3.0);
      expect(f.relativePosition.norm, closeTo(30, 0.01));

      final ok = f.updateUwbRange(_sec(10), 24.0);
      expect(ok, isTrue);
      expect(f.relativePosition.norm, closeTo(24, 0.5));
    });

    test('a range says nothing about direction', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 30), sigmaM: 3.0);
      final bearingBefore = f.relativePosition.bearing;
      f.updateUwbRange(_sec(10), 24.0);
      expect(f.relativePosition.bearing, closeTo(bearingBefore, 1e-9));
    });

    test('a bearing swings the estimate onto the measured direction', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictPeer(_leg(0, 30), sigmaM: 5.0);

      final ok = f.updateUwbAzimuth(_sec(10), 0.5);
      expect(ok, isTrue);
      expect(f.relativePosition.bearing, closeTo(0.5, 0.05));
    });

    test('both are refused when the pair are practically touching', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      expect(f.updateUwbRange(_sec(1), 0.4), isFalse);
      expect(f.updateUwbAzimuth(_sec(1), 1.0), isFalse);
      expect(f.uwbUpdates, 0,
          reason: 'the bearing Jacobian goes as 1/distance, so at half a metre '
              'a tenth of a degree asks the filter to move further than the '
              'whole separation');
    });

    test('a bearing correction outlives the contact that produced it', () {
      // The reason the ranged tier is worth having at all. UWB is same-platform
      // only and intermittent, so its lasting value is not the live reading —
      // it is that constraining the direction of d while d is correlated with
      // theta improves theta, and theta is still there after UWB drops.
      const theta = 0.35;
      final f = RelativeEkf();
      f.updateRendezvous(0);

      final sigmaBefore = f.frameOffsetSigmaRad;
      for (var i = 0; i < 6; i++) {
        final leg = _leg(i * 1.0, 12);
        f.predictPeer(_asPeerRecordedIt(leg, theta), sigmaM: 0.2);
        // Where the peer truly is, as UWB would see it: the sum of the physical
        // legs so far, which the test tracks independently of the filter.
        var truth = Vec2.zero;
        for (var j = 0; j <= i; j++) {
          truth += _leg(j * 1.0, 12);
        }
        f.updateUwbRange(_sec(10.0 * i), truth.norm);
        f.updateUwbAzimuth(_sec(10.0 * i), truth.bearing);
      }

      expect(f.frameOffsetSigmaRad, lessThan(sigmaBefore / 3),
          reason: 'a correction that only helped while the radio was on would '
              'leave this untouched');
      expect(angleDiff(f.frameOffsetRad, theta).abs(), lessThan(0.2));
    });
  });

  group('frame drift', () {
    test('widens the frame offset with elapsed time and nothing else', () {
      final f = RelativeEkf();
      f.updateWalkTogether(
        0,
        selfDelta: _leg(0, 20),
        peerDelta: _leg(0, 20),
        headingSigmaRad: 0.05,
      );
      final tight = f.frameOffsetSigmaRad;
      final position = f.positionSigmaM;

      f.driftTo(0);
      f.driftTo(_sec(600));

      expect(f.frameOffsetSigmaRad, greaterThan(tight));
      expect(f.positionSigmaM, closeTo(position, 1e-9),
          reason: 'the two phones drifting apart in yaw is not, by itself, '
              'either of them moving');
    });

    test('charges each interval once however often it is called', () {
      double sigma(int calls) {
        final f = RelativeEkf();
        f.driftTo(0);
        for (var i = 1; i <= calls; i++) {
          f.driftTo(_sec(60.0 * i / calls));
        }
        return f.frameOffsetSigmaRad;
      }

      expect(sigma(1), closeTo(sigma(600), 1e-9),
          reason: 'the engine calls this on every event; a per-call charge '
              'would make uncertainty depend on the sensor rate');
    });

    test('time going backwards credits nothing back', () {
      final f = RelativeEkf();
      f.driftTo(0);
      f.driftTo(_sec(60));
      final after = f.frameOffsetSigmaRad;
      f.driftTo(_sec(30));
      expect(f.frameOffsetSigmaRad, closeTo(after, 1e-12));
    });
  });

  group('numerical health', () {
    test('the covariance stays symmetric and non-negative over a long session', () {
      final f = RelativeEkf();
      final rng = math.Random(20260802);
      var t = 0.0;

      for (var i = 0; i < 20000; i++) {
        t += 0.5;
        f.driftTo(_sec(t));
        f.predictSelf(_leg(rng.nextDouble() * 6.28, 0.7), varianceM2: 0.03);
        f.predictPeer(_leg(rng.nextDouble() * 6.28, 0.7), sigmaM: 0.15);
        if (i % 500 == 0) f.updateRendezvous(_sec(t));
        if (i % 137 == 0) f.updateUwbRange(_sec(t), rng.nextDouble() * 30);
      }

      for (var i = 0; i < 3; i++) {
        expect(f.covariance(i, i), greaterThanOrEqualTo(0));
        expect(f.covariance(i, i).isFinite, isTrue);
        for (var j = 0; j < 3; j++) {
          expect(f.covariance(i, j), closeTo(f.covariance(j, i), 1e-12),
              reason: 'the scalar update treats P*h^T and (h*P)^T as the same '
                  'vector, which stops being true the moment the halves drift');
        }
      }
      expect(f.frameOffsetRad.abs(), lessThanOrEqualTo(math.pi));
    });

    test('reset returns the filter to its prior', () {
      final f = RelativeEkf();
      f.updateRendezvous(0);
      f.predictSelf(_leg(1, 50), varianceM2: 1);
      f.reset();

      expect(f.anchored, isFalse);
      expect(f.relativePosition, Vec2.zero);
      expect(f.frameOffsetRad, 0);
      expect(f.rendezvousCount, 0);
      expect(f.positionSigmaM, greaterThan(100));
    });
  });

  group('BLE range', () {
    /// Puts the peer at a known place with a believable covariance, the way a
    /// rendezvous followed by a walk would, so the gates below are argued
    /// against a filter that has a real opinion rather than the 1000 m prior.
    RelativeEkf anchoredAt(double metres, {double sigmaM = 1.0}) {
      final f = RelativeEkf();
      f.updateRendezvous(_sec(0));
      f.predictSelf(_leg(math.pi, metres), varianceM2: sigmaM * sigmaM);
      return f;
    }

    test('pulls a drifted estimate in toward a nearer reading', () {
      final f = anchoredAt(10);
      final before = f.relativePosition.norm;
      expect(f.updateBleRange(_sec(1), 8.0, sigmaM: 3.0), isTrue);
      final after = f.relativePosition.norm;
      expect(after, lessThan(before));
      expect(after, greaterThan(8.0),
          reason: 'a 3 m sigma is a nudge, not a replacement');
      expect(f.lastUpdate, FusionUpdate.bleRange);
      expect(f.bleUpdates, 1);
    });

    test('moves the estimate less than a UWB reading at the same range', () {
      final ble = anchoredAt(10);
      final uwb = anchoredAt(10);
      ble.updateBleRange(_sec(1), 8.0, sigmaM: 3.0);
      uwb.updateUwbRange(_sec(1), 8.0);
      expect(
        (ble.relativePosition.norm - 10).abs(),
        lessThan((uwb.relativePosition.norm - 10).abs()),
        reason: 'signal strength must not out-vote time of flight',
      );
    });

    test('may pull the pair together but not push them apart', () {
      final f = anchoredAt(3);
      final before = f.relativePosition;
      expect(f.updateBleRange(_sec(1), 8.0, sigmaM: 3.0), isFalse,
          reason: 'bodies and pockets only ever attenuate, so a weak reading '
              'is evidence of an obstruction rather than of distance');
      expect(f.relativePosition.x, before.x);
      expect(f.relativePosition.y, before.y);
      expect(f.bleUpdates, 0);
    });

    test('refuses a reading the current belief calls impossible', () {
      final f = anchoredAt(40, sigmaM: 0.2);
      expect(f.updateBleRange(_sec(1), 0.5, sigmaM: 0.5), isFalse,
          reason: 'an unattended reset to zero from one reflected packet is '
              'the failure this whole design is arranged to avoid');
      expect(f.relativePosition.norm, greaterThan(30));
    });

    test('and it is the gate refusing, not the geometry', () {
      final f = anchoredAt(40, sigmaM: 0.2);
      final before = f.relativePosition.norm;
      expect(f.updateBleRange(_sec(1), 0.5, sigmaM: 0.5, gateSigmas: 1e9), isTrue);
      expect(f.relativePosition.norm, lessThan(before),
          reason: 'the same reading applies once the gate is opened, so it was '
              'the gate that refused it and not a degenerate Jacobian');
    });

    test('a touching-distance reading converges the vector to zero', () {
      final f = anchoredAt(6);
      expect(f.updateBleRange(_sec(1), 0.4, sigmaM: 0.4), isTrue);
      expect(f.lastUpdate, FusionUpdate.bleProximity);

      // One reading does not snap the estimate to zero, and should not: the
      // filter still carries a metre of its own uncertainty, so it blends. The
      // link samples every two seconds, and a pair who have found each other
      // stay found, so what matters is that the sequence converges.
      expect(f.relativePosition.norm, lessThan(6.0));
      for (var i = 2; i < 8; i++) {
        f.updateBleRange(_sec(i * 2.0), 0.4, sigmaM: 0.4);
      }
      expect(f.relativePosition.norm, lessThan(0.5),
          reason: 'this is the whole point: the phones are together again');
      expect(f.positionSigmaM, lessThan(0.5));
    });

    test('a touching-distance reading can anchor a filter nothing else has', () {
      final f = RelativeEkf();
      expect(f.anchored, isFalse);
      expect(f.updateBleRange(_sec(1), 0.3, sigmaM: 0.5), isTrue,
          reason: 'a session started with the phones side by side should not '
              'need a button press to know where the peer is');
      expect(f.anchored, isTrue);
      expect(f.positionSigmaM, lessThan(1.0));
    });

    test('a range update is refused at degenerate separation', () {
      final f = anchoredAt(0.5);
      expect(f.updateBleRange(_sec(1), 2.0, sigmaM: 1.0), isFalse);
    });

    test('stays numerically healthy under a long run of updates', () {
      final f = RelativeEkf();
      f.updateRendezvous(_sec(0));
      for (var i = 0; i < 1000; i++) {
        f.driftTo(_sec(i.toDouble()));
        f.predictPeer(_leg(i * 0.3, 0.7), sigmaM: 0.2, dtSeconds: 1);
        f.updateBleRange(_sec(i.toDouble()), 3.0, sigmaM: 1.5);
      }
      for (var i = 0; i < 3; i++) {
        for (var j = 0; j < 3; j++) {
          expect(f.covariance(i, j).isFinite, isTrue);
          expect(f.covariance(i, j), closeTo(f.covariance(j, i), 1e-12));
        }
        expect(f.covariance(i, i), greaterThanOrEqualTo(0));
      }
      expect(f.relativePosition.norm.isFinite, isTrue);
    });
  });

  group('re-expressing the filter in a rotated local frame', () {
    /// Aligning with one friend redefines this phone's north, and every other
    /// friend's estimate is written in that north. Nobody moves, so this is a
    /// change of coordinates and must behave like one.
    RelativeEkf anchored() {
      final f = RelativeEkf();
      f.driftTo(0);
      f.predictSelf(_leg(0, 10), varianceM2: 1.0);
      f.updateRendezvous(_sec(1));
      f.predictPeer(_leg(math.pi / 2, 20), sigmaM: 1.0, dtSeconds: 20);
      return f;
    }

    test('the relative vector turns with the axes and keeps its length', () {
      final f = anchored();
      final before = f.relativePosition;

      f.rotateFrameOffset(math.pi / 2);

      final after = f.relativePosition;
      // North turned ninety degrees clockwise, so every bearing measured in the
      // new frame is ninety degrees lower.
      expect(after.bearing, closeTo(wrapPi(before.bearing - math.pi / 2), 1e-9));
      expect(after.norm, closeTo(before.norm, 1e-9));
    });

    test('the frame offset absorbs exactly the turn', () {
      final f = anchored();
      final before = f.frameOffsetRad;
      f.rotateFrameOffset(0.7);
      expect(f.frameOffsetRad, closeTo(wrapPi(before + 0.7), 1e-9));
    });

    /// The point of transforming the covariance rather than resetting it. How
    /// uncertain the filter is cannot depend on which way the axes point, so
    /// every rotation-invariant summary of the covariance has to come out
    /// untouched. If [rotateFrameOffset] had the transform wrong — a swapped
    /// sign, a dropped cross-term — this is what would catch it, and nothing
    /// about the position or the offset would look wrong at all.
    test('how sure the filter is does not depend on where north points', () {
      final f = anchored();
      final sigma = f.positionSigmaM;
      final range = f.rangeSigmaM;
      final bearing = f.bearingSigmaRad;
      final offset = f.frameOffsetSigmaRad;

      f.rotateFrameOffset(1.1);

      expect(f.positionSigmaM, closeTo(sigma, 1e-9));
      expect(f.rangeSigmaM, closeTo(range, 1e-9));
      expect(f.bearingSigmaRad, closeTo(bearing, 1e-9));
      expect(f.frameOffsetSigmaRad, closeTo(offset, 1e-9));
    });

    test('rotating there and back leaves the filter where it started', () {
      final f = anchored();
      final position = f.relativePosition;
      final theta = f.frameOffsetRad;

      f.rotateFrameOffset(0.9);
      f.rotateFrameOffset(-0.9);

      expect(f.relativePosition.x, closeTo(position.x, 1e-9));
      expect(f.relativePosition.y, closeTo(position.y, 1e-9));
      expect(f.frameOffsetRad, closeTo(theta, 1e-9));
    });
  });
}
