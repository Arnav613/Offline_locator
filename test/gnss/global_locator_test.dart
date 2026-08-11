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

/// Deterministic scatter, so a test that pins a residual pins the same one on
/// every machine. `Random` without a seed would make these flaky and `Random`
/// with one would still be an opaque sequence; this is neither.
/// Stepped by the golden angle so the sequence does not close on itself over
/// the sample counts these tests use.
double _wobble(int i, double amplitude) => amplitude * math.sin(i * 2.399963);

/// The same walk as [_walk], but with the *fixes* scattered about the truth
/// while the dead-reckoned estimate stays on it.
///
/// That asymmetry is the whole point: it is the shape of a receiver that is
/// wrong and a step counter that is right, which is precisely the regime
/// [GlobalLocator.selfResidualM] exists to detect and the claimed accuracy
/// cannot.
Micros _noisyWalk(
  GlobalLocator locator, {
  required double scatterM,
  double claimedAccuracyM = 4.0,
  int fixes = 31,
  double legM = 60,
  Micros start = 0,
}) {
  var t = start;
  final half = (fixes - 1) ~/ 2;
  for (var i = 0; i < fixes; i++) {
    final along = i <= half ? i : fixes - 1 - i;
    final f = along / half;
    final truth = Vec2(legM * f, legM * f * 0.6);
    final seen = Vec2(
      truth.x + _wobble(i, scatterM),
      truth.y + _wobble(i + 7, scatterM),
    );
    locator.addSelf(
      _fixAt(seen, t: t, accuracyM: claimedAccuracyM),
      estimate: truth,
    );
    t += _sec(1);
  }
  return t - _sec(1);
}

/// Feeds [count] peer fixes travelling at [velocity] metres per second from
/// [from], scattered by [scatterM], and returns the time of the last one.
///
/// [stepSeconds] is deliberately below a second. Twelve fixes are needed before
/// the peer's wander can be measured at all
/// ([GnssConfig.minResidualPoints]), and at one-second spacing that whole
/// stream outlives the ten-second [GnssConfig.fixValidity] window our *own*
/// last fix sits in — so the pair would never be solvable at the moment the
/// measurement finally became available.
Micros _peerTrack(
  GlobalLocator locator, {
  required Micros start,
  Vec2 from = const Vec2(0, 0),
  Vec2 velocity = const Vec2(0, 0),
  double scatterM = 0,
  double accuracyM = 5.0,
  int count = 12,
  double stepSeconds = 0.5,
}) {
  var t = start;
  for (var i = 0; i < count; i++) {
    final elapsed = i * stepSeconds;
    final base = Vec2(
      from.x + velocity.x * elapsed,
      from.y + velocity.y * elapsed,
    );
    final seen = Vec2(
      base.x + _wobble(i, scatterM),
      base.y + _wobble(i + 3, scatterM),
    );
    locator.addPeer(_peerFixAt(seen, t: t, accuracyM: accuracyM));
    t += _sec(stepSeconds);
  }
  return t - _sec(stepSeconds);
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
      expect(fix.vectorLocal!.x, closeTo(expected.x, 3.0));
      expect(fix.vectorLocal!.y, closeTo(expected.y, 3.0));
      // Rotating changes the direction and never the separation.
      expect(fix.vectorLocal!.norm, closeTo(fix.vectorEnu.norm, 1e-9));
    });

    test('states the separation even when the frame rotation is unknown', () {
      // A phone that has not moved gives the fit no shape to work from, and the
      // rotation is what turns a true-north vector into a drawable one. It is
      // *not* what makes the two phones a certain distance apart.
      //
      // This used to refuse outright, and refusing threw away the half of the
      // answer that was never in doubt — at the exact moment it was most likely
      // to be wanted, since standing still is when people look at the screen.
      // The direction is still withheld: an arrow drawn against an unknown
      // rotation points somewhere arbitrary, which is worse than no arrow.
      final locator = GlobalLocator();
      var t = 0;
      for (var i = 0; i < 40; i++) {
        locator.addSelf(_fixAt(const Vec2(0, 0), t: t), estimate: Vec2.zero);
        t += _sec(1);
      }
      locator.addPeer(_peerFixAt(const Vec2(30, 40), t: t));

      expect(locator.frameRotationRad, isNull);

      final fix = locator.solve(t);
      expect(fix, isNotNull);
      expect(fix!.distanceM, closeTo(50, 1e-6));
      expect(fix.hasBearing, isFalse);
      expect(fix.vectorLocal, isNull,
          reason: 'no rotation means no drawable direction');
      expect(fix.frameRotationRad, isNull);
      // The separation sigma is the two receivers' accuracies in quadrature and
      // nothing else — it never contained a rotation cost, so it is exactly what
      // it would have been with the rotation solved.
      expect(fix.separationSigmaM, closeTo(math.sqrt(5 * 5 + 5 * 5), 1e-6));
      expect(fix.sigmaM, closeTo(fix.separationSigmaM, 1e-9),
          reason: 'with no rotation there is no rotation cost to add');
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
              math.pow(100 * fix.frameRotationSigmaRad!, 2)),
          1e-6,
        ),
      );
      expect(fix.worstAccuracyM, 8);
      // And the separation figure carries none of it. A frame error swings where
      // the peer is drawn; it does not move them further away.
      expect(fix.separationSigmaM, closeTo(positionPart, 1e-9));
      expect(fix.separationSigmaM, lessThan(fix.sigmaM));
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

  group('measured accuracy', () {
    test('a clean receiver is measured as clean', () {
      final locator = GlobalLocator();
      _walk(locator, frameRotationRad: 0);
      expect(locator.selfResidualM, isNotNull);
      expect(locator.selfResidualM, lessThan(1.0),
          reason: 'the walk and the fixes are the same track by construction');
    });

    test('nothing is claimed about either receiver before it has been watched',
        () {
      final locator = GlobalLocator();
      expect(locator.selfResidualM, isNull);
      expect(locator.peerResidualM, isNull);

      // One peer fix is a position, not a sample of a distribution.
      _peerTrack(locator, start: 0, count: 3);
      expect(locator.peerResidualM, isNull,
          reason: 'a handful of fixes cannot establish how much one wanders');
    });

    test('a receiver claiming better than it behaves is taken at its behaviour',
        () {
      // The CoreLocation case that started this: a fix stream wandering about
      // fifteen metres while reporting four. Believing the claim is what let two
      // phones on a table report thirty metres apart with a confident sigma.
      final locator = GlobalLocator();
      final t = _noisyWalk(locator, scatterM: 15, claimedAccuracyM: 4);

      expect(locator.selfResidualM, greaterThan(6),
          reason: 'the scatter is visible against our own track');

      final last = _peerTrack(locator, start: t + _sec(1), from: const Vec2(0, 30));
      final fix = locator.solve(last)!;

      expect(fix.separationSigmaM, greaterThan(math.sqrt(4 * 4 + 5 * 5)),
          reason: 'the claimed pair of accuracies would have understated this');
      expect(fix.worstAccuracyM, greaterThan(4),
          reason: 'the headline follows the measurement, not the claim');
    });

    test('a measurement is never allowed to flatter a receiver', () {
      // A tight fix cloud can still be biased, and the bias is invisible from
      // this phone. So the measurement may raise the effective accuracy and must
      // never lower it below what the receiver itself admitted to.
      final locator = GlobalLocator();
      // Long enough that the frame fit actually runs: TrackFit demands an RMS
      // spread of `2 * claimed accuracy`, so a high claim needs a real walk
      // behind it before there is any measurement to compare the claim to.
      final t = _walk(locator,
          frameRotationRad: 0, accuracyM: 12, legM: 120);
      locator.addPeer(_peerFixAt(const Vec2(0, 40), t: t, accuracyM: 12));

      final fix = locator.solve(t)!;
      expect(fix.separationSigmaM, closeTo(math.sqrt(12 * 12 + 12 * 12), 1e-9),
          reason: 'a residual near zero leaves the claimed figures standing');
    });

    test('a walking peer is not mistaken for a noisy one', () {
      // The trap in measuring the peer: they have no dead-reckoned track here,
      // only positions, and positions move because people walk. Raw dispersion
      // about a centroid would read a brisk straight line as a hopeless
      // receiver and refuse the source exactly when it is working.
      final still = GlobalLocator();
      _walk(still, frameRotationRad: 0);
      _peerTrack(still, start: _sec(31), scatterM: 0);

      final walking = GlobalLocator();
      _walk(walking, frameRotationRad: 0);
      _peerTrack(walking,
          start: _sec(31), velocity: const Vec2(1.4, 0.4), scatterM: 0);

      expect(walking.peerResidualM, closeTo(still.peerResidualM!, 0.01),
          reason: 'steady motion is removed by the fit, not counted as noise');
      expect(walking.peerResidualM, lessThan(0.5));
    });

    test("a peer's scatter is measured even while they are moving", () {
      final locator = GlobalLocator();
      _walk(locator, frameRotationRad: 0);
      _peerTrack(locator,
          start: _sec(31), velocity: const Vec2(1.4, 0.4), scatterM: 9);

      expect(locator.peerResidualM, greaterThan(3),
          reason: 'the wobble survives the detrending that removes the walk');
    });
  });

  group('common-mode credit', () {
    test('two quiet receivers are allowed to share their error', () {
      final locator = GlobalLocator();
      final t = _walk(locator,
          frameRotationRad: 0, accuracyM: 10, legM: 120);
      final last = _peerTrack(locator,
          start: t + _sec(1), from: const Vec2(0, 40), accuracyM: 10);

      final fix = locator.solve(last)!;
      final independent = math.sqrt(10 * 10 + 10 * 10);
      expect(fix.separationSigmaM, lessThan(independent),
          reason: 'under a shared sky the difference beats either position');
    });

    test('the credit is withheld until both ends have been watched', () {
      // Our end measured and quiet, the peer's never sampled. Unmeasured is not
      // the same as good, and assuming it is would shrink the sigma on the
      // strength of a receiver nobody has looked at.
      final locator = GlobalLocator();
      final t = _walk(locator,
          frameRotationRad: 0, accuracyM: 10, legM: 120);
      locator.addPeer(_peerFixAt(const Vec2(0, 40), t: t, accuracyM: 10));

      final fix = locator.solve(t)!;
      expect(fix.separationSigmaM, closeTo(math.sqrt(10 * 10 + 10 * 10), 1e-9),
          reason: 'one measured end earns nothing');
    });

    test('a wandering receiver forfeits the credit for both of them', () {
      // The indoor case. Multipath is a property of the wall each phone is
      // standing next to, so it does not cancel — and treating it as though it
      // did would shrink the stated uncertainty precisely where it is least
      // deserved.
      final locator = GlobalLocator();
      final t = _noisyWalk(locator,
          scatterM: 15, claimedAccuracyM: 10, legM: 140);
      final last = _peerTrack(locator,
          start: t + _sec(1), from: const Vec2(0, 40), accuracyM: 10);

      final self = locator.selfResidualM!;
      final fix = locator.solve(last)!;
      expect(fix.separationSigmaM,
          closeTo(math.sqrt(self * self + 10 * 10), 1e-6),
          reason: 'plain quadrature, with no cancellation assumed');
    });
  });
}
