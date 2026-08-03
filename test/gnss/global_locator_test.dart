import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/gnss/global_locator.dart';
import 'package:offline_location/core/truth/geo.dart';
import 'package:offline_location/core/types.dart';

/// Mumbai, where the walks are recorded. Latitude matters: a degree of longitude
/// is 105 km here and 111 km at the equator, so a projection bug shows up as an
/// east-west scale error and would be invisible on a walk at zero latitude.
const double kLat = 19.0760;
const double kLon = 72.8777;

final LocalTangentPlane kPlane = LocalTangentPlane.at(kLat, kLon);

Micros _sec(double s) => (s * kMicrosPerSecond).round();

/// A GPS event at a point [enu] metres east/north of the origin.
GpsEvent _fixAt(Vec2 enu, {required Micros t, double accuracyM = 5.0}) {
  final (lat, lon) = kPlane.unproject(enu);
  return GpsEvent(t, latitude: lat, longitude: lon, accuracyM: accuracyM);
}

PeerGpsEvent _peerFixAt(
  Vec2 enu, {
  required Micros t,
  double accuracyM = 5.0,
  Micros ageMicros = 0,
}) {
  final (lat, lon) = kPlane.unproject(enu);
  return PeerGpsEvent(t,
      latitude: lat,
      longitude: lon,
      accuracyM: accuracyM,
      ageMicros: ageMicros);
}

/// Walks [locator] north-east and back, feeding it our fixes alongside the
/// dead-reckoned position the estimator would have held at the same instant.
///
/// [frameRotationRad] is the rotation between the estimator's arbitrary local
/// north and true north — the quantity the locator has to recover before any
/// bearing it produces can be drawn. Positive means the local frame is rotated
/// counter-clockwise of the real one.
///
/// The estimate is generated *from* the truth by the inverse rotation, so the
/// walk is exactly consistent and any residual is the fit's own.
Micros _walk(
  GlobalLocator locator, {
  required double frameRotationRad,
  int fixes = 31,
  double legM = 40,
  Micros start = 0,
  double accuracyM = 5.0,
}) {
  var t = start;
  // Odd count, so the walk ends exactly where it began and the caller can state
  // the separation from the peer's position alone.
  final half = (fixes - 1) ~/ 2;
  for (var i = 0; i < fixes; i++) {
    // Out and back, so the track has real extent in both axes.
    final along = i <= half ? i : fixes - 1 - i;
    final f = along / half;
    final enu = Vec2(legM * f, legM * f * 0.6);
    final estimate = enu.rotated(-frameRotationRad);
    locator.addSelf(_fixAt(enu, t: t, accuracyM: accuracyM), estimate: estimate);
    t += _sec(1);
  }
  return t - _sec(1);
}

void main() {
  group('GlobalLocator', () {
    test('has nothing to say before both phones have reported', () {
      final locator = GlobalLocator();
      expect(locator.solve(0), isNull);

      final t = _walk(locator, frameRotationRad: 0);
      expect(locator.solve(t), isNull,
          reason: 'our own fixes locate us, not the pair');
    });

    test('measures the separation between two receivers', () {
      final locator = GlobalLocator();
      final t = _walk(locator, frameRotationRad: 0);
      // We finish back at the origin; the peer is 30 m east and 40 m north.
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));

      final fix = locator.solve(t)!;
      expect(fix.vectorEnu.x, closeTo(30, 0.1));
      expect(fix.vectorEnu.y, closeTo(40, 0.1));
      expect(fix.distanceM, closeTo(50, 0.2));
      // atan2(30, 40) — clockwise from north, as every bearing here is.
      expect(fix.trueBearingRad, closeTo(math.atan2(30, 40), 0.01));
    });

    test('rotates the answer into the local frame the arrow is drawn in', () {
      // The screen knows only our own heading, in a frame whose north is
      // arbitrary. A true-north vector is undrawable until this rotation is
      // known — which is the whole reason the locator fits it.
      const rotation = 0.7;
      final locator = GlobalLocator();
      final t = _walk(locator, frameRotationRad: rotation);
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));

      final fix = locator.solve(t)!;
      expect(fix.frameRotationRad, closeTo(rotation, 0.15));

      final expected = const Vec2(30, 40).rotated(-rotation);
      expect(fix.vectorLocal.x, closeTo(expected.x, 3.0));
      expect(fix.vectorLocal.y, closeTo(expected.y, 3.0));
      // Rotating changes the direction and never the separation.
      expect(fix.vectorLocal.norm, closeTo(fix.vectorEnu.norm, 1e-9));
    });

    test('refuses to answer until the local frame rotation is known', () {
      // A phone that has not moved gives a fit no shape to work from. The
      // separation would still be perfectly good — and an arrow drawn against an
      // unknown frame rotation points somewhere arbitrary, which is worse than
      // no arrow.
      final locator = GlobalLocator();
      var t = 0;
      for (var i = 0; i < 40; i++) {
        locator.addSelf(_fixAt(const Vec2(0, 0), t: t), estimate: Vec2.zero);
        t += _sec(1);
      }
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));

      expect(locator.frameRotationRad, isNull);
      expect(locator.solve(t), isNull);
    });

    test('keeps a known rotation when a later window has no walk in it', () {
      // Standing still is exactly when a user looks at the screen. Dropping the
      // whole tier because the last three minutes contained no fit would take
      // the answer away at the worst moment.
      final locator = GlobalLocator();
      var t = _walk(locator, frameRotationRad: 0.4);
      final rotation = locator.frameRotationRad;
      expect(rotation, isNotNull);

      for (var i = 0; i < 10; i++) {
        t += _sec(1);
        locator.addSelf(_fixAt(const Vec2(24, 14.4), t: t),
            estimate: const Vec2(24, 14.4).rotated(-0.4));
      }

      expect(locator.frameRotationRad, closeTo(rotation!, 0.2));
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));
      expect(locator.solve(t), isNotNull);
    });

    test('a stale fix on either end withdraws the answer', () {
      final locator = GlobalLocator(
        config: const GnssConfig(fixValidity: Duration(seconds: 10)),
      );
      final t = _walk(locator, frameRotationRad: 0);
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));

      expect(locator.solve(t + _sec(9)), isNotNull);
      expect(locator.solve(t + _sec(11)), isNull,
          reason: 'at walking pace 11 s is 13 m, which is the fix error over '
              'again — the position has stopped standing for where they are');
    });

    test('the age the peer stamped is what makes their fix stale', () {
      final locator = GlobalLocator(
        config: const GnssConfig(fixValidity: Duration(seconds: 10)),
      );
      final t = _walk(locator, frameRotationRad: 0);

      // Arrived now, but taken half a minute ago on the peer's phone. Their
      // clock is useless to us; the age is not.
      locator.addPeer(
          _peerFixAt(const Vec2(30, 40), t: t, ageMicros: _sec(30)));
      expect(locator.solve(t), isNull);
    });

    test('a fix too poor to use is counted and otherwise ignored', () {
      final locator = GlobalLocator(
        config: const GnssConfig(maxAccuracyM: 20),
      );
      final t = _walk(locator, frameRotationRad: 0);
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t, accuracyM: 60));

      expect(locator.peerFixCount, 1);
      expect(locator.solve(t), isNull);
    });

    test('sigma is the two receivers plus what the frame costs at range', () {
      final locator = GlobalLocator();
      final t = _walk(locator, frameRotationRad: 0, accuracyM: 6);
      locator.addPeer(_peerFixAt(const Vec2(0, 100), t: t, accuracyM: 8));

      final fix = locator.solve(t)!;
      final positionPart = math.sqrt(6 * 6 + 8 * 8);
      expect(fix.sigmaM, greaterThan(positionPart));
      // A bearing error is metres in proportion to the distance, so at 100 m the
      // frame's own uncertainty dominates two good fixes.
      expect(
        fix.sigmaM,
        closeTo(
          math.sqrt(positionPart * positionPart +
              math.pow(100 * fix.frameRotationSigmaRad, 2)),
          1e-6,
        ),
      );
      expect(fix.worstAccuracyM, 8);
    });

    test('never claims the frame is known better than a few degrees', () {
      final locator = GlobalLocator();
      final t = _walk(locator, frameRotationRad: 0.2, accuracyM: 1.0);
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));

      expect(locator.solve(t)!.frameRotationSigmaRad,
          greaterThanOrEqualTo(const GnssConfig().minFrameSigmaRad));
    });

    test('switched off, it produces nothing at all', () {
      final locator = GlobalLocator(config: const GnssConfig(enabled: false));
      final t = _walk(locator, frameRotationRad: 0);
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));
      expect(locator.solve(t), isNull);
    });

    test('a peer fix arriving before any of ours is dropped, not stored', () {
      // Without a plane of our own there is no frame to project them into, and
      // this app only ever reports a relationship.
      final locator = GlobalLocator();
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: 0));
      expect(locator.lastPeerFix, isNull);

      final t = _walk(locator, frameRotationRad: 0, start: _sec(1));
      expect(locator.solve(t), isNull);
    });
  });
}
