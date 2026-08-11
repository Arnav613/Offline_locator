import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine_state.dart';
import 'package:offline_location/core/fusion/source_selection.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/ui/radar/radar_readout.dart';

/// A state with a good, close, confidently-held estimate, which each test then
/// spoils in exactly one way.
EngineState _good({
  Vec2? relativePosition,
  double selfHeading = 0,
  double selfHeadingSigma = 0.1,
  double relativeSigmaM = 3,
  double? relativeBearingSigmaRad,
  RangingTier tier = RangingTier.linked,
  LinkState linkState = LinkState.connected,
  Micros now = 60000000,
  Micros? peerLastSeen,
  double? relativeAltitudeM,
  EstimateSource? rangeSource = EstimateSource.steps,
  EstimateSource? bearingSource = EstimateSource.steps,
}) {
  final p = relativePosition ?? const Vec2(0, 40); // 40 m due "north"
  return EngineState(
    now: now,
    selfCapabilities: const DeviceCapabilities(platform: 'test'),
    selfPosition: Vec2.zero,
    selfHeading: selfHeading,
    selfHeadingSigma: selfHeadingSigma,
    relativePosition: p,
    relativeSigmaM: relativeSigmaM,
    // The two halves are selected independently now, so a hand-built state has
    // to supply them rather than letting them be inferred from the vector.
    // Defaulted to agree with it, which is what a real snapshot would produce.
    relativeRangeM: p.norm,
    relativeBearingRad: p.bearing,
    relativeBearingSigmaRad: relativeBearingSigmaRad ??
        (p.norm > 0 ? math.atan2(relativeSigmaM, p.norm) : math.pi),
    rangeSource: rangeSource,
    bearingSource: bearingSource,
    tier: tier,
    linkState: linkState,
    peerLastSeen: peerLastSeen ?? now,
    relativeAltitudeM: relativeAltitudeM,
  );
}

void main() {
  group('RadarReadout', () {
    test('points at the peer, relative to the way the phone is facing', () {
      // Peer due "north" in our local frame, phone facing 90 deg round from
      // that: the peer is 90 deg to the *left*, so the arrow points -pi/2.
      final readout = RadarReadout.from(
        _good(relativePosition: const Vec2(0, 40), selfHeading: math.pi / 2),
        peerName: 'Arnav',
      );

      expect(readout.pointing, isTrue);
      expect(readout.relativeBearing, closeTo(-math.pi / 2, 1e-9));
    });

    test('a bearing needing a wrap comes back inside (-pi, pi]', () {
      final readout = RadarReadout.from(
        _good(
          relativePosition: Vec2(math.sin(-2.9) * 40, math.cos(-2.9) * 40),
          selfHeading: 2.9,
        ),
        peerName: 'Arnav',
      );

      expect(readout.relativeBearing!.abs(), lessThanOrEqualTo(math.pi));
      // -2.9 - 2.9 = -5.8, which wraps to +0.483. An unwrapped difference here
      // would point the arrow almost exactly backwards.
      expect(readout.relativeBearing, closeTo(0.4832, 1e-3));
    });

    test('rounds the distance off the vector, not off a packet', () {
      final readout = RadarReadout.from(
        _good(relativePosition: const Vec2(3, 4)),
        peerName: 'Arnav',
      );
      expect(readout.distanceM, closeTo(5, 1e-9));
    });

    group('refuses to point', () {
      test('when our own heading is not trustworthy', () {
        // The relative estimate is fine. Our own facing is not, and the arrow
        // is drawn relative to that — so an arrow here would be confidently
        // wrong for a reason the user cannot see.
        final readout = RadarReadout.from(
          _good(selfHeadingSigma: 1.2),
          peerName: 'Arnav',
        );

        expect(readout.pointing, isFalse);
        expect(readout.caption, contains('Walk a few steps'));
      });

      test('when the heading sigma is infinite — nothing has fixed it yet', () {
        final readout = RadarReadout.from(
          _good(selfHeadingSigma: double.infinity),
          peerName: 'Arnav',
        );
        expect(readout.pointing, isFalse);
      });

      test('when the cone has grown past a third of a turn', () {
        // 40 m away with 80 m of uncertainty: the wedge covers most of the
        // room and calling it a direction is a stretch.
        final readout = RadarReadout.from(
          _good(relativeSigmaM: 80),
          peerName: 'Arnav',
        );

        expect(readout.coneHalfAngle,
            greaterThanOrEqualTo(RadarReadout.maxUsefulConeRad));
        expect(readout.pointing, isFalse);
        expect(readout.caption, contains('vague'));
      });

      test('when there is no peer estimate at all', () {
        final readout = RadarReadout.from(
          EngineState(
            now: 0,
            selfCapabilities: const DeviceCapabilities(platform: 'test'),
            selfHeadingSigma: 0.1,
          ),
          peerName: 'Arnav',
        );

        expect(readout.pointing, isFalse);
        expect(readout.relativeBearing, isNull);
        expect(readout.distanceM, isNull);
      });
    });

    group('the cone', () {
      test('narrows as the same error is spread over more distance', () {
        double cone(double distance) => RadarReadout.from(
              _good(relativePosition: Vec2(0, distance), relativeSigmaM: 8),
              peerName: 'Arnav',
            ).coneHalfAngle;

        // 8 m out at 50 m is a narrow wedge; the same 8 m at 10 m is most of
        // the room. This is the whole reason the cone is drawn from the
        // covariance rather than from a fixed angle.
        expect(cone(50), lessThan(cone(10)));
      });

      test('opens to a full half-turn when the peer is on top of us', () {
        final readout = RadarReadout.from(
          _good(relativePosition: const Vec2(0.1, 0)),
          peerName: 'Arnav',
        );
        expect(readout.coneHalfAngle, closeTo(math.pi, 1e-9));
        expect(readout.pointing, isFalse);
      });
    });

    group('captions', () {
      test('say we are looking, before anything has been heard', () {
        final readout = RadarReadout.from(
          EngineState(
            now: 0,
            selfCapabilities: const DeviceCapabilities(platform: 'test'),
            linkState: LinkState.scanning,
          ),
          peerName: 'Arnav',
        );
        expect(readout.caption, contains('Looking for Arnav'));
      });

      test('distinguish connected-but-silent from not connected', () {
        final readout = RadarReadout.from(
          EngineState(
            now: 0,
            selfCapabilities: const DeviceCapabilities(platform: 'test'),
            linkState: LinkState.connected,
          ),
          peerName: 'Arnav',
        );
        expect(readout.caption, contains('Waiting'));
      });

      test('date the reading once the link has gone', () {
        final readout = RadarReadout.from(
          _good(
            tier: RangingTier.stale,
            now: 300000000,
            peerLastSeen: 180000000,
          ),
          peerName: 'Arnav',
        );

        expect(readout.stale, isTrue);
        expect(readout.caption, contains('2 min'));
        expect(readout.caption, contains('was then'));
      });

      test('quote the sigma when everything is working', () {
        final readout =
            RadarReadout.from(_good(relativeSigmaM: 4.4), peerName: 'Arnav');
        expect(readout.caption, 'Give or take 4 m.');
      });

      test('claim satellites only when satellites are drawing the arrow', () {
        // A regression. This used to key on "a fix exists" rather than "a fix is
        // the source", so it promised the arrow does not drift while UWB — or
        // dead reckoning — was actually drawing it.
        final viaUwb = RadarReadout.from(
          _good(
            rangeSource: EstimateSource.uwb,
            bearingSource: EstimateSource.uwb,
          ),
          peerName: 'Arnav',
        );
        expect(viaUwb.caption, isNot(contains('satellites')));

        final viaSatellites = RadarReadout.from(
          _good(
            rangeSource: EstimateSource.satellites,
            bearingSource: EstimateSource.satellites,
          ),
          peerName: 'Arnav',
        );
        expect(viaSatellites.caption, contains('does not drift'));
      });

      test('own up to the mixed case rather than overclaiming', () {
        // Satellites measuring the gap while footsteps still supply the arrow.
        // Common, and neither "this does not drift" nor silence is honest.
        final readout = RadarReadout.from(
          _good(
            rangeSource: EstimateSource.satellites,
            bearingSource: EstimateSource.steps,
          ),
          peerName: 'Arnav',
        );
        expect(readout.caption, contains('distance is from satellites'));
        expect(readout.caption, isNot(contains('does not drift')));
      });

      test('report a distance that has no direction behind it', () {
        // A pair standing still under a sky: the separation is known and the
        // rotation onto this phone's frame is not, because it is fitted from
        // walking. Saying nothing here was the old behaviour and it threw away
        // the half of the answer that was never in doubt.
        final readout = RadarReadout.from(
          EngineState(
            now: 0,
            selfCapabilities: const DeviceCapabilities(platform: 'test'),
            selfHeadingSigma: 0.1,
            linkState: LinkState.connected,
            relativeRangeM: 42,
            relativeSigmaM: 7,
            rangeSource: EstimateSource.satellites,
          ),
          peerName: 'Arnav',
        );

        expect(readout.distanceM, 42);
        expect(readout.pointing, isFalse);
        expect(readout.relativeBearing, isNull);
        expect(readout.caption, contains('which way'));
      });
    });

    test('carries relative altitude through only when there is one', () {
      expect(RadarReadout.from(_good(), peerName: 'A').relativeAltitudeM, isNull);
      expect(
        RadarReadout.from(_good(relativeAltitudeM: -3.2), peerName: 'A')
            .relativeAltitudeM,
        closeTo(-3.2, 1e-9),
      );
    });

    group('formatAge', () {
      test('is coarse on purpose', () {
        expect(RadarReadout.formatAge(const Duration(seconds: 12)), '12s');
        expect(RadarReadout.formatAge(const Duration(minutes: 7)), '7 min');
        expect(RadarReadout.formatAge(const Duration(hours: 2)), '2h');
      });
    });

    group('having found each other', () {
      test('says so instead of showing a zero', () {
        final r = RadarReadout.from(
          _good(relativePosition: const Vec2(0.2, 0.1)),
          peerName: 'Arnav',
        );
        expect(r.together, isTrue);
        expect(r.caption, contains('found each other'));
      });

      test('stops pointing, because half a metre has no direction', () {
        final r = RadarReadout.from(
          _good(relativePosition: const Vec2(0.2, 0.1)),
          peerName: 'Arnav',
        );
        expect(r.pointing, isFalse,
            reason: 'an arrow drawn over an arm\'s length is noise aimed '
                'confidently, and it is aimed at someone standing right there');
      });

      test('is not claimed from a stale estimate', () {
        final r = RadarReadout.from(
          _good(
            relativePosition: const Vec2(0.2, 0.1),
            tier: RangingTier.stale,
          ),
          peerName: 'Arnav',
        );
        expect(r.together, isFalse,
            reason: 'a remembered zero is where they were, not where they are');
      });

      test('is not claimed a couple of metres out', () {
        final r = RadarReadout.from(
          _good(relativePosition: const Vec2(0, 2)),
          peerName: 'Arnav',
        );
        expect(r.together, isFalse);
      });
    });
  });

  group('forSource', () {
    RadarReadout read(
      RelativeSolution solution, {
      required EstimateSource source,
      double selfHeadingSigma = 0.1,
      double selfHeading = 0,
    }) =>
        RadarReadout.forSource(
          _good(
            selfHeading: selfHeading,
            selfHeadingSigma: selfHeadingSigma,
          ),
          solution,
          source: source,
          peerName: 'Arnav',
        );

    test('reads the source, not the fused answer around it', () {
      // _good() carries a 40 m fused estimate. A panel showing this source must
      // show *its* 12 m, or the comparison is showing the same number five
      // times over.
      final r = read(
        const RelativeSolution(
          range: RangeCandidate(EstimateSource.radio, 12, 2),
        ),
        source: EstimateSource.radio,
      );
      expect(r.distanceM, 12);
      expect(r.sigmaM, 2);
    });

    group('Bluetooth', () {
      test('never points, however good its distance', () {
        // Structural rather than policy: signal strength produces no bearing
        // candidate anywhere in the engine, so there is nothing here that could
        // grow an arrow even at touching range with a tiny sigma.
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.radio, 8, 0.5),
          ),
          source: EstimateSource.radio,
        );
        expect(r.pointing, isFalse);
        expect(r.relativeBearing, isNull);
        expect(r.caption, contains('never has an arrow'));
      });

      test('says so rather than looking broken when it is silent', () {
        final r = read(RelativeSolution.none, source: EstimateSource.radio);
        expect(r.distanceM, isNull);
        expect(r.caption, contains('steady'));
      });
    });

    group('satellites', () {
      test('a distance with no bearing draws no arrow', () {
        // The standing-still case: a pair under a sky know their separation and
        // cannot orient it until one of them walks.
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.satellites, 55, 7),
          ),
          source: EstimateSource.satellites,
        );
        expect(r.distanceM, 55);
        expect(r.pointing, isFalse);
        expect(r.caption, contains('walk'));
      });

      test('an arrow is labelled as borrowing its direction from the steps',
          () {
        // The claim this exists to prevent: GlobalLocator fits the rotation
        // onto our local frame from the PDR track, so the arrow on a "GPS only"
        // page is a satellite separation drawn in a frame footsteps defined.
        // Reading it as drift-free would be wrong about the half that drifts.
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.satellites, 55, 7),
            bearing: BearingCandidate(EstimateSource.satellites, 0.4, 0.15),
          ),
          source: EstimateSource.satellites,
        );
        expect(r.pointing, isTrue);
        expect(r.caption, contains('borrowed'));
        expect(r.caption, contains('step'));
      });
    });

    group('steps', () {
      test('unanchored, it asks for a rendezvous by name', () {
        final r = read(RelativeSolution.none, source: EstimateSource.steps);
        expect(r.distanceM, isNull);
        expect(r.caption, contains('rendezvous'));
        expect(r.caption, contains('Arnav'));
      });

      test('anchored, it admits the number is growing', () {
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.steps, 30, 6),
            bearing: BearingCandidate(EstimateSource.steps, 0.2, 0.2),
          ),
          source: EstimateSource.steps,
        );
        expect(r.pointing, isTrue);
        expect(r.caption, contains('growing'));
      });
    });

    test('our own bad heading withholds every arrow, whatever the source', () {
      // Worth separating from the source's own troubles. The estimate may be
      // perfectly good and the arrow still unjustified, because the arrow is
      // drawn relative to a facing this phone is not sure of.
      final r = read(
        const RelativeSolution(
          range: RangeCandidate(EstimateSource.uwb, 4, 0.3),
          bearing: BearingCandidate(EstimateSource.uwb, 0.1, 0.05),
        ),
        source: EstimateSource.uwb,
        selfHeadingSigma: double.infinity,
      );
      expect(r.pointing, isFalse);
      expect(r.caption, contains('which way it is facing'));
    });

    test('the bearing is relative to the way the phone is facing', () {
      // Same convention as [RadarReadout.from]: peer due local north, phone
      // turned a quarter turn, so the peer is 90 deg to the left.
      final r = read(
        const RelativeSolution(
          range: RangeCandidate(EstimateSource.uwb, 4, 0.3),
          bearing: BearingCandidate(EstimateSource.uwb, 0, 0.05),
        ),
        source: EstimateSource.uwb,
        selfHeading: math.pi / 2,
      );
      expect(r.relativeBearing, closeTo(-math.pi / 2, 1e-9));
    });

    test('a cone too wide to point along is refused, not narrowed', () {
      final r = read(
        const RelativeSolution(
          range: RangeCandidate(EstimateSource.steps, 30, 6),
          bearing: BearingCandidate(EstimateSource.steps, 0.2, 1.4),
        ),
        source: EstimateSource.steps,
      );
      expect(r.pointing, isFalse);
      expect(r.coneHalfAngle, closeTo(1.4, 1e-9));
      expect(r.caption, contains('too '));
    });

    test('at arm\'s length it reports arrival rather than a zero', () {
      final r = read(
        const RelativeSolution(
          range: RangeCandidate(EstimateSource.radio, 0.3, 0.4),
        ),
        source: EstimateSource.radio,
      );
      expect(r.together, isTrue);
      expect(r.pointing, isFalse);
    });

    test('a panel is never stale, because it never shows a memory', () {
      // Staleness is a fact about the link. These pages show what a source says
      // now or nothing at all, so there is no last-known value to mark as old.
      final r = read(RelativeSolution.none, source: EstimateSource.uwb);
      expect(r.stale, isFalse);
    });

    group('a separation smaller than its own uncertainty', () {
      test('is flagged rather than quoted as a distance', () {
        // The reported case, exactly: two phones side by side indoors, two
        // twenty-metre fixes landing thirty metres apart. Nothing is broken —
        // the pair is simply not distinguishable from touching at that quality,
        // and thirty is the middle of a range that includes zero.
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.satellites, 30, 28),
          ),
          source: EstimateSource.satellites,
        );
        expect(r.indistinct, isTrue);
        expect(r.distanceM, 30, reason: 'the measurement is kept, not rewritten');
        expect(r.caption, contains('within 58 m'));
        expect(r.caption, contains('apart from touching'));
      });

      test('a confident source is left alone', () {
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.satellites, 30, 6),
          ),
          source: EstimateSource.satellites,
        );
        expect(r.indistinct, isFalse);
        expect(r.caption, isNot(contains('within')));
      });

      test('is judged on this source alone, never on the fused sigma', () {
        // _good() carries a 3 m fused sigma. Borrowing it here would let a
        // confident neighbour make a hopeless source look decisive, which is
        // the one thing the comparison view exists to prevent.
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.satellites, 30, 28),
          ),
          source: EstimateSource.satellites,
        );
        expect(r.indistinct, isTrue);
      });

      test('does not displace having actually arrived', () {
        // At half a metre the pair have found each other. "Within 3 m" would be
        // a retreat from an answer that is right, and `together` is a claim
        // this deliberately is not.
        final r = read(
          const RelativeSolution(
            range: RangeCandidate(EstimateSource.radio, 0.3, 3),
          ),
          source: EstimateSource.radio,
        );
        expect(r.together, isTrue);
        expect(r.indistinct, isFalse);
      });
    });
  });

  group('the fused readout when the separation is not distinguishable', () {
    test('carries the flag through to the dial', () {
      final r = RadarReadout.from(
        _good(relativePosition: const Vec2(0, 20), relativeSigmaM: 30),
        peerName: 'Arnav',
      );
      expect(r.indistinct, isTrue);
      expect(r.boundM, 50, reason: 'the bound is what the dial will show');
    });

    test('survives the smoothing pass the painter applies', () {
      // withDisplayValues swaps in interpolated numbers for drawing only. If the
      // flag were dropped there, the dial would flip between "within 30 m" and a
      // bare number on alternate frames.
      final r = RadarReadout.from(
        _good(relativePosition: const Vec2(0, 20), relativeSigmaM: 30),
        peerName: 'Arnav',
      ).withDisplayValues(relativeBearing: 0.1, distanceM: 19.5);
      expect(r.indistinct, isTrue);
    });

    test('an ordinary estimate is untouched', () {
      expect(RadarReadout.from(_good(), peerName: 'Arnav').indistinct, isFalse);
    });
  });
}
