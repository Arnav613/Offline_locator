import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine_state.dart';
import 'package:offline_location/core/fusion/source_selection.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/session/app_settings.dart';
import 'package:offline_location/ui/design/design.dart';
import 'package:offline_location/ui/radar/radar_readout.dart';
import 'package:offline_location/ui/radar/source_pager.dart';

EngineState _state({
  Map<EstimateSource, RelativeSolution> sourceViews = const {},
  double selfHeadingSigma = 0.1,
}) =>
    EngineState(
      now: 60000000,
      selfCapabilities: const DeviceCapabilities(platform: 'test'),
      selfPosition: Vec2.zero,
      selfHeading: 0,
      selfHeadingSigma: selfHeadingSigma,
      relativePosition: const Vec2(0, 40),
      relativeSigmaM: 3,
      relativeRangeM: 40,
      relativeBearingRad: 0,
      relativeBearingSigmaRad: 0.1,
      rangeSource: EstimateSource.steps,
      bearingSource: EstimateSource.steps,
      sourceViews: sourceViews,
      tier: RangingTier.linked,
      linkState: LinkState.connected,
      peerLastSeen: 60000000,
    );

const RadarReadout _fused = RadarReadout(
  relativeBearing: 0.3,
  coneHalfAngle: 0.2,
  distanceM: 40,
  sigmaM: 3,
  stale: false,
  pointing: true,
  caption: 'fused caption',
);

/// A full house: every source saying something different, which is the case the
/// screen exists for and the one most likely to break a layout.
const Map<EstimateSource, RelativeSolution> _allSpeaking = {
  EstimateSource.uwb: RelativeSolution(
    range: RangeCandidate(EstimateSource.uwb, 4.2, 0.3),
    bearing: BearingCandidate(EstimateSource.uwb, 0.5, 0.08),
  ),
  EstimateSource.satellites: RelativeSolution(
    range: RangeCandidate(EstimateSource.satellites, 55, 7),
  ),
  EstimateSource.radio: RelativeSolution(
    range: RangeCandidate(EstimateSource.radio, 9.5, 3),
  ),
  EstimateSource.steps: RelativeSolution(
    range: RangeCandidate(EstimateSource.steps, 31, 6),
    bearing: BearingCandidate(EstimateSource.steps, 0.2, 0.3),
  ),
};

Future<void> _pump(
  WidgetTester tester, {
  Map<EstimateSource, RelativeSolution> views = _allSpeaking,
  bool dark = true,
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(MaterialApp(
    theme: dark ? AppTheme.dark() : AppTheme.light(),
    home: Scaffold(
      body: SourcePager(
        state: _state(sourceViews: views),
        fusedReadout: _fused,
        settings: const AppSettings(),
        peerName: 'Arnav',
        sweep: 0.3,
      ),
    ),
  ));
  await tester.pump();
  expect(tester.takeException(), isNull);
}

void main() {
  group('SourcePager', () {
    test('the fused page comes first', () {
      // A diagnostic that opens on a diagnostic is a screen whose job — finding
      // someone — has been demoted behind a swipe.
      expect(SourcePager.pages.first, isNull);
      expect(SourcePager.pages.length, 5);
      expect(SourcePager.pages.whereType<EstimateSource>().toSet(),
          EstimateSource.values.toSet());
    });

    testWidgets('renders every source, in both themes', (tester) async {
      await _pump(tester, dark: true);
      expect(find.text('All sensors'), findsOneWidget);

      await _pump(tester, dark: false);
      expect(find.text('All sensors'), findsOneWidget);
    });

    testWidgets('shows the fused caption on the first page, unsmoothed nowhere',
        (tester) async {
      await _pump(tester);
      expect(find.text('fused caption'), findsOneWidget);
      // The RAW marker belongs to the source pages, so it must not be on the
      // one page that *is* the real screen.
      expect(find.text('RAW — unsmoothed'), findsNothing);
    });

    testWidgets('swipes through to each source page', (tester) async {
      await _pump(tester);

      for (final expected in [
        'GPS only',
        'Steps only',
        'Bluetooth only',
        'Ultra-wideband only',
      ]) {
        await tester.drag(find.byType(PageView), const Offset(-390, 0));
        await tester.pumpAndSettle();
        expect(find.text(expected), findsOneWidget,
            reason: 'page order is fused, GPS, steps, Bluetooth, UWB');
        expect(find.text('RAW — unsmoothed'), findsOneWidget);
      }
    });

    testWidgets('a source with nothing to say gets a blank page, not a gap',
        (tester) async {
      // The UWB case on hardware that has none: the page is still there and
      // says why, rather than the pager quietly having four pages on one phone
      // and five on another.
      await _pump(tester, views: const {});

      for (var i = 0; i < 4; i++) {
        await tester.drag(find.byType(PageView), const Offset(-390, 0));
        await tester.pumpAndSettle();
      }
      expect(find.text('Ultra-wideband only'), findsOneWidget);
      expect(find.textContaining('No ultra-wideband'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('survives a small screen', (tester) async {
      await _pump(tester, size: const Size(320, 568));
    });

    testWidgets('survives degenerate numbers', (tester) async {
      await _pump(tester, views: const {
        EstimateSource.radio: RelativeSolution(
          range: RangeCandidate(EstimateSource.radio, 0, 0.5),
        ),
        EstimateSource.steps: RelativeSolution(
          range: RangeCandidate(EstimateSource.steps, 99999, 40000),
          bearing:
              BearingCandidate(EstimateSource.steps, math.pi, math.pi),
        ),
      });
      for (var i = 0; i < 4; i++) {
        await tester.drag(find.byType(PageView), const Offset(-390, 0));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
    });
  });
}
