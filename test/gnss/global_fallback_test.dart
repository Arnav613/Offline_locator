import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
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
}) {
  final log = _walkWithSky();
  final engine = Engine(
    selfCapabilities: log.header.capabilities,
    config: EngineConfig(gnss: gnss),
  );

  var nextPeerFix = 0;
  for (final event in log.events) {
    engine.handle(event);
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
      expect(state.fusionDriftM, closeTo(100, 15));
      expect(state.relativePosition, state.globalRelative!.vectorLocal,
          reason: 'the displayed answer is still the measured one');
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
