import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/fusion/source_selection.dart';
import 'package:offline_location/core/gnss/global_locator.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/truth/geo.dart';
import 'package:offline_location/core/types.dart';

/// Where [SyntheticConfig] puts its walks. The synthetic GPS track is generated
/// against a plane at this origin, so a peer placed relative to it is placed
/// relative to the walker.
const double kLat = 19.0760;
const double kLon = 72.8777;

final LocalTangentPlane kPlane = LocalTangentPlane.at(kLat, kLon);

Micros _sec(double s) => (s * kMicrosPerSecond).round();

PeerGpsEvent _peerAt(Vec2 enu, {required Micros t, double accuracyM = 5.0}) {
  final (lat, lon) = kPlane.unproject(enu);
  return PeerGpsEvent(t, latitude: lat, longitude: lon, accuracyM: accuracyM);
}

/// A closed loop walked under a clear sky, with a fix every second.
ParsedLog _walkWithSky() => LogPlayer.parse(SyntheticWalk.generate(
      SyntheticConfig.closedLoop(
        danceDuration: Duration.zero,
        gpsInterval: const Duration(seconds: 1),
      ),
    ).lines);

/// Runs the walk, dropping a peer fix in every [peerFixInterval].
///
/// The peer is parked at [peerEnu] and does not move, which is the easiest case
/// to state an answer for and the hardest one for dead reckoning to fake: the
/// pair never meet, so nothing ever anchors the relative filter.
Engine _run({
  Vec2 peerEnu = const Vec2(60, 80),
  Duration peerFixInterval = const Duration(seconds: 2),
  Duration peerFixesStopAfter = const Duration(days: 1),
  GnssConfig gnss = const GnssConfig(),
  Duration? rendezvousAt,
}) {
  final log = _walkWithSky();
  final engine = Engine(
    selfCapabilities: log.header.capabilities,
    config: EngineConfig(gnss: gnss),
  );

  var nextPeerFix = 0;
  var rendezvousDone = rendezvousAt == null;
  for (final event in log.events) {
    engine.handle(event);
    // Injected mid-replay rather than at the end, so the walk that follows it
    // is what re-grows the filter's uncertainty — which is the quantity under
    // test wherever this is used.
    if (!rendezvousDone && event.t >= rendezvousAt!.inMicroseconds) {
      engine.handle(UserActionEvent(event.t, action: UserAction.rendezvous));
      rendezvousDone = true;
    }
    if (event.t >= nextPeerFix && event.t <= peerFixesStopAfter.inMicroseconds) {
      engine.handle(_peerAt(peerEnu, t: event.t));
      nextPeerFix = event.t + peerFixInterval.inMicroseconds;
    }
  }
  return engine;
}

void main() {
  group('global fallback', () {
    test('a pair under a sky are located by satellite, not by dead reckoning',
        () {
      final state = _run().snapshot();

      expect(state.tier, RangingTier.global);
      expect(state.globalActive, isTrue);
      expect(state.relativePosition, isNotNull);

      // The walk closes the loop, so the walker ends where they started and the
      // peer is exactly 100 m away on the diagonal.
      expect(state.distanceM, closeTo(100, 12));
      expect(state.relativeSigmaM, lessThan(30));
    });

    test('the answer does not need the two phones to have ever met', () {
      // The relative filter has nothing: no rendezvous, no walk-together, no
      // UWB, no alignment. It is not anchored and says so — and the pair are
      // still located, which is the entire point of the fallback.
      final engine = _run();
      final state = engine.snapshot();

      expect(engine.isAligned, isFalse);
      expect(state.fusionRelativePosition, isNull,
          reason: 'the dead-reckoned solution is unanchored and admits it');
      expect(state.relativePosition, isNotNull);
    });

    test('it falls back to dead reckoning when the fixes stop', () {
      // The peer walks indoors a minute in. Everything the pair had before that
      // is still there; what they lose is the property that it stops growing.
      final engine = _run(peerFixesStopAfter: const Duration(seconds: 10));
      final state = engine.snapshot();

      expect(state.tier, isNot(RangingTier.global));
      expect(state.globalActive, isFalse);
      expect(state.stats.peerGpsFixes, greaterThan(0),
          reason: 'the fixes arrived; they simply stopped');
    });

    test('the kill switch leaves the engine exactly as it was', () {
      final off = _run(gnss: const GnssConfig(enabled: false)).snapshot();
      final on = _run().snapshot();

      expect(off.globalActive, isFalse);
      expect(off.tier, isNot(RangingTier.global));
      // Same walk, same filter, same dead-reckoned answer either way: the
      // global solution is computed alongside the estimate and never inside it.
      expect(off.selfPosition, on.selfPosition);
      expect(off.stepCount, on.stepCount);
      expect(off.fusionRelativePosition, on.fusionRelativePosition);
    });

    test('GPS steering the display never steers the truth track', () {
      // The comparison that scores dead reckoning has to stay independent of the
      // thing it scores. If the global solution ever fed back into the PDR chain
      // or the filter, every number in this comparison would be marking its own
      // homework.
      final withPeer = _run().snapshot();
      final withoutPeer =
          _run(peerFixesStopAfter: Duration.zero).snapshot();

      expect(withPeer.selfPosition, withoutPeer.selfPosition);
      expect(withPeer.selfHeading, withoutPeer.selfHeading);
      expect(withPeer.gpsComparison!.rigidFit.rmsM,
          withoutPeer.gpsComparison!.rigidFit.rmsM);
    });

    test('drift is measurable for free while both solutions exist', () {
      // Outdoors, with both answers in hand, the gap between them is accumulated
      // drift — no walk required to collect it.
      final engine = _run();
      // Anchor the filter so it has an opinion to compare against.
      engine.handle(UserActionEvent(engine.now, action: UserAction.rendezvous));
      final state = engine.snapshot();

      expect(state.fusionRelativePosition, isNotNull);
      expect(state.fusionDriftM, isNotNull);
      // A rendezvous puts the filter at zero separation; the pair are actually
      // 100 m apart, so the drift figure should say roughly that.
      //
      // Note the filter is *wrong* here and the drift figure is what says so.
      // It is kept alongside whatever is being displayed, always, precisely so
      // this comparison stays available no matter which source won.
      expect(state.fusionDriftM, closeTo(100, 15));
    });

    test('a fresh meetup outranks a satellite fix, and stops doing so', () {
      // The consequence of choosing by stated uncertainty rather than by a fixed
      // table, and the case that makes a fixed table wrong.
      //
      // Seconds after a rendezvous the filter is claiming half a metre, which no
      // consumer GNSS pair has ever matched — so it wins, and the old
      // all-or-nothing rule threw that away for a 10 m answer. It does not keep
      // winning: step error grows and satellite error does not, so the same two
      // sources swap places on their own, at the moment they actually cross,
      // without a threshold anywhere deciding it.
      final engine = _run();
      engine.handle(UserActionEvent(engine.now, action: UserAction.rendezvous));

      final justMet = engine.snapshot();
      expect(justMet.rangeSource, EstimateSource.steps,
          reason: 'half a metre beats any fix ever taken');
      expect(justMet.relativeSigmaM, lessThan(1.0));
      expect(justMet.globalRelative, isNotNull,
          reason: 'the fix is there; it simply lost');

      // The same meetup, but early in the walk, so the whole log is left to
      // re-grow the filter's uncertainty afterwards.
      final drifted = _run(rendezvousAt: Duration.zero).snapshot();
      expect(drifted.rangeSource, EstimateSource.satellites);
      expect(drifted.relativeSigmaM, lessThan(30));
    });

    test('a satellite fix outranks a UWB reading at a distance', () {
      // The headline reordering. UWB is centimetre-accurate in line of sight and
      // is still not the default, because at a venue the phone is in a pocket —
      // and a body absorbs the direct path, leaving the radio timing a
      // reflection and reporting a distance that is quietly, systematically
      // long. Satellites do not care how the phone is carried, so past the
      // close-range envelope they are the source that cannot fail silently.
      final engine = _run();
      engine.handle(UwbEvent(engine.now, distanceM: 90.0, azimuthRad: 0.2));

      final s = engine.snapshot();
      expect(s.rangeSource, EstimateSource.satellites,
          reason: '90 m is well outside uwbTrustDistanceM');
    });

    test('a healthy UWB reading takes over for the final approach', () {
      // The one exception, and the case it exists for: phone out, pointed at
      // the peer, the last few metres of actually finding someone. A 10 m
      // satellite figure is useless there and 30 cm is exactly what is wanted.
      final engine = _run();
      engine.handle(UwbEvent(engine.now, distanceM: 4.0, azimuthRad: 0.2));

      final s = engine.snapshot();
      expect(s.rangeSource, EstimateSource.uwb);
      expect(s.relativeSigmaM, lessThan(1.0));
    });

    test('a UWB reading from a pocket does not take over, close or not', () {
      // Same short distance, same everything — except the radio would not state
      // a direction, which is its own admission that the path was not clean.
      // The distance that comes with that admission is the one biased long, so
      // it is offered at what it is really worth and loses to the fix.
      final engine = _run();
      engine.handle(UwbEvent(engine.now, distanceM: 4.0));

      final s = engine.snapshot();
      expect(s.rangeSource, EstimateSource.satellites);
    });

    test('a peer whose receiver is hopeless is refused, not averaged in', () {
      final state = _run(gnss: const GnssConfig(maxAccuracyM: 20))
          .snapshot();
      expect(state.tier, RangingTier.global);

      final poor = _run(
        gnss: const GnssConfig(maxAccuracyM: 3),
      ).snapshot();
      expect(poor.tier, isNot(RangingTier.global),
          reason: 'both receivers claim 3 m, which does not clear a 3 m bar');
    });

    test('a stale peer fix expires rather than being drawn as current', () {
      final engine = _run(
        peerFixInterval: const Duration(seconds: 2),
        gnss: const GnssConfig(fixValidity: Duration(seconds: 5)),
      );
      expect(engine.snapshot().tier, RangingTier.global);

      // Nothing further arrives from either end. Time alone withdraws it.
      engine.handle(GpsEvent(
        engine.now + _sec(20),
        latitude: kLat,
        longitude: kLon,
        accuracyM: 5,
      ));
      expect(engine.snapshot().tier, isNot(RangingTier.global));
    });
  });
}
