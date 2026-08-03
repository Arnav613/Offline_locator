import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine_state.dart';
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
  RangingTier tier = RangingTier.linked,
  LinkState linkState = LinkState.connected,
  Micros now = 60000000,
  Micros? peerLastSeen,
  double? relativeAltitudeM,
}) =>
    EngineState(
      now: now,
      selfCapabilities: const DeviceCapabilities(platform: 'test'),
      selfPosition: Vec2.zero,
      selfHeading: selfHeading,
      selfHeadingSigma: selfHeadingSigma,
      relativePosition: relativePosition ?? const Vec2(0, 40), // 40 m due "north"
      relativeSigmaM: relativeSigmaM,
      tier: tier,
      linkState: linkState,
      peerLastSeen: peerLastSeen ?? now,
      relativeAltitudeM: relativeAltitudeM,
    );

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
}
