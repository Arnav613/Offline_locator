import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/fusion/source_selection.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/truth/geo.dart';
import 'package:offline_location/core/types.dart';

/// The synthetic walk's origin, same as the GNSS fallback tests use.
const double kLat = 19.0760;
const double kLon = 72.8777;

final LocalTangentPlane kPlane = LocalTangentPlane.at(kLat, kLon);

PeerGpsEvent _peerAt(Vec2 enu, {required Micros t, double accuracyM = 5.0}) {
  final (lat, lon) = kPlane.unproject(enu);
  return PeerGpsEvent(t, latitude: lat, longitude: lon, accuracyM: accuracyM);
}

ParsedLog _walk({Duration gpsInterval = const Duration(seconds: 1)}) =>
    LogPlayer.parse(SyntheticWalk.generate(
      SyntheticConfig.closedLoop(
        danceDuration: Duration.zero,
        gpsInterval: gpsInterval,
      ),
    ).lines);

/// Replays the walk, optionally dripping in the extra sources under test.
///
/// Every knob here is something that must NOT reach the step-only filter, plus
/// the one thing that must: [rendezvousAt].
Engine _run({
  Vec2? peerEnu,
  Duration peerFixInterval = const Duration(seconds: 2),
  Duration? rendezvousAt,
  /// Whether to align early. Without it this phone never resolves its own
  /// facing on a synthetic walk, and *no* source can offer a bearing — the
  /// arrow is drawn relative to our heading, so an unknown heading withholds
  /// every direction in the app, not just this one's.
  Duration? alignAt,
  // A steady strong signal, which is what makes the BLE estimator willing to
  // state a range at all — and, held long enough while both phones are still,
  // is also what trips the automatic together-detection.
  int? rssi,
  double? uwbDistanceM,
  double? uwbAzimuthRad,
  Duration uwbInterval = const Duration(seconds: 1),
  EngineConfig config = const EngineConfig(),
}) {
  final log = _walk();
  final engine = Engine(
    selfCapabilities: log.header.capabilities,
    config: config,
  );

  var nextPeerFix = 0;
  var nextUwb = 0;
  var nextLink = 0;
  var rendezvousDone = rendezvousAt == null;
  var alignDone = alignAt == null;

  for (final event in log.events) {
    engine.handle(event);

    if (!alignDone && event.t >= alignAt!.inMicroseconds) {
      engine.handle(UserActionEvent(event.t, action: UserAction.align));
      alignDone = true;
    }
    if (!rendezvousDone && event.t >= rendezvousAt!.inMicroseconds) {
      engine.handle(UserActionEvent(event.t, action: UserAction.rendezvous));
      rendezvousDone = true;
    }
    if (rssi != null && event.t >= nextLink) {
      engine.handle(
          LinkEvent(event.t, state: LinkState.connected, rssi: rssi));
      nextLink = event.t + const Duration(milliseconds: 200).inMicroseconds;
    }
    if (peerEnu != null && event.t >= nextPeerFix) {
      engine.handle(_peerAt(peerEnu, t: event.t));
      nextPeerFix = event.t + peerFixInterval.inMicroseconds;
    }
    if (uwbDistanceM != null && event.t >= nextUwb) {
      engine.handle(UwbEvent(event.t,
          distanceM: uwbDistanceM, azimuthRad: uwbAzimuthRad));
      nextUwb = event.t + uwbInterval.inMicroseconds;
    }
  }
  return engine;
}

RelativeSolution _view(Engine e, EstimateSource s) =>
    e.snapshot().sourceViews[s]!;

void main() {
  group('source views', () {
    test('every source has an entry, present or not', () {
      final views = _run().snapshot().sourceViews;

      // Absence is expressed as an empty solution, never as a missing key, so a
      // comparison view can draw an honestly blank panel for a radio this phone
      // does not have rather than silently dropping the page.
      expect(views.keys, containsAll(EstimateSource.values));
      expect(views[EstimateSource.uwb]!.isEmpty, isTrue);
      expect(views[EstimateSource.satellites]!.isEmpty, isTrue);
    });

    test('the fused answer is unchanged by any of this', () {
      // The views are computed alongside the selection and never inside it. If
      // this ever fails, the diagnostic has started steering the thing it is
      // supposed to be observing.
      final withViews = _run(peerEnu: const Vec2(60, 80)).snapshot();

      expect(withViews.rangeSource, EstimateSource.satellites);
      expect(withViews.distanceM, closeTo(100, 12));
    });
  });

  group('the steps view is genuinely step-only', () {
    test('it says nothing until the user anchors it', () {
      // Not a failure and not a wait. Steps measure change, and change from an
      // unknown start is still unknown — so an unanchored filter declines.
      final engine = _run();

      expect(_view(engine, EstimateSource.steps).isEmpty, isTrue);
      expect(engine.stepsOnly.anchored, isFalse);
    });

    test('a press of the rendezvous button starts it', () {
      final engine = _run(rendezvousAt: const Duration(seconds: 20));

      expect(engine.stepsOnly.anchored, isTrue);
      expect(_view(engine, EstimateSource.steps).range, isNotNull);
      expect(_view(engine, EstimateSource.steps).bearing, isNotNull);
    });

    test('Bluetooth does not move it', () {
      // The whole reason the shadow filter exists. `fusion` takes BLE range
      // corrections, so reading it as "steps" would be comparing Bluetooth
      // against itself and concluding the two agree.
      const at = Duration(seconds: 20);
      final quiet = _run(rendezvousAt: at);
      final loud = _run(rendezvousAt: at, rssi: -45);

      expect(loud.snapshot().bleRangeM, isNotNull,
          reason: 'the radio did state a distance, so there was something to '
              'leak in the first place');

      expect(
        _view(loud, EstimateSource.steps).rangeM,
        _view(quiet, EstimateSource.steps).rangeM,
      );
      expect(
        _view(loud, EstimateSource.steps).bearingRad,
        _view(quiet, EstimateSource.steps).bearingRad,
      );
    });

    test('the automatic together-detection does not move it either', () {
      // The subtle one. `_applyAutoTogether` is triggered by signal strength
      // and corrects `fusion` through `updateBleRange`; feeding it to the
      // shadow filter would put the radio back in through the anchor, where it
      // would be much harder to notice than a range update.
      const at = Duration(seconds: 20);
      final off = _run(
        rendezvousAt: at,
        rssi: -35,
        config: const EngineConfig(autoRendezvousEnabled: false),
      );
      final on = _run(rendezvousAt: at, rssi: -35);

      expect(
        _view(on, EstimateSource.steps).rangeM,
        _view(off, EstimateSource.steps).rangeM,
      );
    });

    test('UWB does not move it', () {
      const at = Duration(seconds: 20);
      final without = _run(rendezvousAt: at);
      final with_ = _run(rendezvousAt: at, uwbDistanceM: 4.0, uwbAzimuthRad: 0.3);

      expect(with_.snapshot().stats.uwbFixes, greaterThan(0));
      expect(
        _view(with_, EstimateSource.steps).rangeM,
        _view(without, EstimateSource.steps).rangeM,
      );
    });

    test('but footsteps do', () {
      // The negative tests above would all pass on a filter that was simply
      // dead. This is the one that says it is alive: dead reckoning away from a
      // rendezvous grows both the separation and its uncertainty.
      final early = _run(rendezvousAt: const Duration(seconds: 10));
      final view = _view(early, EstimateSource.steps);

      expect(view.rangeM, greaterThan(0));
      expect(view.rangeSigmaM, greaterThan(0));
      expect(view.rangeSigmaM, lessThan(double.infinity));
    });
  });

  group('the radio view', () {
    test('offers a distance and never a direction', () {
      // Structural, not policy: signal strength carries no bearing anywhere in
      // the engine, so no page built on it can grow an arrow.
      final engine = _run(rssi: -50);
      final view = _view(engine, EstimateSource.radio);

      expect(view.range, isNotNull);
      expect(view.bearing, isNull);
      expect(view.bearingSigmaRad, closeTo(3.14159, 0.01),
          reason: 'half a turn either way is the honest description of "no '
              'idea", and it makes the cone cover everything');
    });

    test('it is silent when the link is', () {
      expect(_view(_run(), EstimateSource.radio).isEmpty, isTrue);
    });
  });

  group('the isolated views drop the cross-source vetoes', () {
    // An unhealthy reading: far outside the trust distance, so the fused path
    // rightly makes it stand aside for the satellite pair.
    const unhealthy = 40.0;

    test('UWB still speaks while satellites are working', () {
      final engine = _run(
        peerEnu: const Vec2(60, 80),
        uwbDistanceM: unhealthy,
        uwbAzimuthRad: 0.2,
        alignAt: const Duration(seconds: 5),
      );
      final state = engine.snapshot();
      expect(state.headingConfident, isTrue,
          reason: 'otherwise no source could offer a bearing and this would be '
              'testing the wrong thing');

      // The veto still applies where it matters: an unhealthy reading does not
      // get to carry the distance on the screen while a satellite pair exists.
      // Which source wins instead is not the point and is deliberately not
      // asserted — the same UWB events also anchor `fusion`, so the step
      // candidate is in play too, and pinning that here would be testing the
      // selector rather than the veto.
      expect(state.rangeSource, isNot(EstimateSource.uwb));

      // The panel is not. A page that blanks because a *different* sensor is
      // working cannot show the disagreement it exists to show.
      final view = state.sourceViews[EstimateSource.uwb]!;
      expect(view.rangeM, unhealthy);
      expect(view.bearing, isNotNull);
    });

    test('and prices itself honestly rather than flatteringly', () {
      final blocked = _run(uwbDistanceM: unhealthy).snapshot();
      final clean = _run(uwbDistanceM: 3.0, uwbAzimuthRad: 0.1).snapshot();

      // Dropping the veto is not the same as dropping the scepticism. An
      // unresolved azimuth is the radio's own verdict that it did not time the
      // direct path, and the sigma has to carry that.
      expect(
        blocked.sourceViews[EstimateSource.uwb]!.rangeSigmaM,
        greaterThan(clean.sourceViews[EstimateSource.uwb]!.rangeSigmaM),
      );
    });
  });

  group('the satellite view', () {
    test('is a distance with no direction until someone walks', () {
      // A pair standing still under a sky know their separation perfectly well
      // and cannot orient it: the rotation onto our local frame is fitted from
      // walking. Two fixes and nothing else is exactly that case.
      final log = _walk();
      final engine = Engine(selfCapabilities: log.header.capabilities);
      engine.handle(GpsEvent(0,
          latitude: kLat, longitude: kLon, accuracyM: 5.0));
      engine.handle(_peerAt(const Vec2(30, 40), t: 0));

      final view = _view(engine, EstimateSource.satellites);
      expect(view.rangeM, closeTo(50, 15));
      expect(view.bearing, isNull);
    });
  });
}
