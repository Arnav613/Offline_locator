import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/session/app_settings.dart';
import 'package:offline_location/ui/design/design.dart';
import 'package:offline_location/ui/radar/radar_painter.dart';
import 'package:offline_location/ui/radar/radar_readout.dart';

/// The states the enriched dial has to survive.
///
/// [radar_painter_test.dart] covers the original degenerate cases and must keep
/// passing unchanged; this covers what was added — the scaled rings, the peer
/// node, the sweep and the arrival flare — and the display-value substitution
/// the screen uses to animate between snapshots.
RadarReadout _readout({
  double? relativeBearing = 0.6,
  double coneHalfAngle = 0.25,
  double? distanceM = 42,
  double sigmaM = 5,
  bool stale = false,
  bool pointing = true,
  bool together = false,
}) =>
    RadarReadout(
      relativeBearing: relativeBearing,
      coneHalfAngle: coneHalfAngle,
      distanceM: distanceM,
      sigmaM: sigmaM,
      stale: stale,
      pointing: pointing,
      caption: '',
      together: together,
    );

Future<void> _paint(
  WidgetTester tester,
  RadarReadout readout, {
  double sweep = 0.3,
  double arrival = 0,
  bool dark = true,
}) async {
  final theme = dark ? AppTheme.dark() : AppTheme.light();
  await tester.pumpWidget(MaterialApp(
    theme: theme,
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: 320,
          height: 320,
          child: CustomPaint(
            painter: RadarPainter(
              readout: readout,
              accent: theme.colorScheme.primary,
              dim: theme.hintColor,
              peer: (dark ? AppColors.dark : AppColors.light).seriesPeer,
              sweep: sweep,
              arrival: arrival,
              labelStyle: AppTextStyles.numericSmall,
              formatDistance: (m) => '${m.round()} m',
            ),
          ),
        ),
      ),
    ),
  ));
  expect(tester.takeException(), isNull);
}

void main() {
  group('painting', () {
    testWidgets('a confident estimate, in both themes', (tester) async {
      await _paint(tester, _readout(), dark: true);
      await _paint(tester, _readout(), dark: false);
    });

    testWidgets('the arrival flare, at every phase', (tester) async {
      for (final arrival in [0.0, 0.25, 0.5, 0.99]) {
        await _paint(
          tester,
          _readout(distanceM: 0.3, together: true, pointing: false),
          arrival: arrival,
        );
      }
    });

    testWidgets('the sweep, all the way round', (tester) async {
      for (var i = 0; i <= 8; i++) {
        await _paint(tester, _readout(), sweep: i / 8);
      }
    });

    testWidgets('a peer further away than any ring scale covers',
        (tester) async {
      // Past the largest step the scale table offers, the rings go unlabelled
      // and the peer node is not drawn — rather than being pinned to the rim,
      // which would read as a measurement.
      await _paint(tester, _readout(distanceM: 5000, sigmaM: 400));
    });

    testWidgets('a sigma wider than the dial', (tester) async {
      await _paint(tester, _readout(distanceM: 10, sigmaM: 400));
    });

    testWidgets('a stale reading draws no sweep', (tester) async {
      await _paint(tester, _readout(stale: true), sweep: 0.5);
    });

    testWidgets('no labels when there is nothing to scale against',
        (tester) async {
      await _paint(
        tester,
        _readout(
          relativeBearing: null,
          distanceM: null,
          sigmaM: double.infinity,
          coneHalfAngle: math.pi,
          pointing: false,
        ),
      );
    });
  });

  group('shouldRepaint', () {
    const base = RadarPainter(
      readout: RadarReadout(
        relativeBearing: 0,
        coneHalfAngle: 0.2,
        distanceM: 40,
        sigmaM: 4,
        stale: false,
        pointing: true,
        caption: '',
      ),
      accent: Colors.purple,
      dim: Colors.grey,
    );

    test('is false against itself', () {
      expect(base.shouldRepaint(base), isFalse);
    });

    test('is true when the sweep advances', () {
      // Without this the sweep would be computed every frame and drawn once.
      expect(
        const RadarPainter(
          readout: RadarReadout(
            relativeBearing: 0,
            coneHalfAngle: 0.2,
            distanceM: 40,
            sigmaM: 4,
            stale: false,
            pointing: true,
            caption: '',
          ),
          accent: Colors.purple,
          dim: Colors.grey,
          sweep: 0.5,
        ).shouldRepaint(base),
        isTrue,
      );
    });

    test('is true when only the distance moved', () {
      // The distance positions the peer node now, so a change to it has to
      // repaint even though the bearing and cone are unchanged.
      expect(
        RadarPainter(
          readout: _readout(relativeBearing: 0, coneHalfAngle: 0.2, distanceM: 80),
          accent: Colors.purple,
          dim: Colors.grey,
        ).shouldRepaint(base),
        isTrue,
      );
    });
  });

  group('withDisplayValues', () {
    test('swaps only the two animated values', () {
      final real = _readout(distanceM: 40, relativeBearing: 1.0);
      final shown =
          real.withDisplayValues(relativeBearing: 0.5, distanceM: 30);

      expect(shown.relativeBearing, 0.5);
      expect(shown.distanceM, 30);
      // Everything that encodes a *judgement* must come from the real estimate,
      // or the app could decide to draw an arrow off an interpolated number the
      // estimator never produced.
      expect(shown.pointing, real.pointing);
      expect(shown.together, real.together);
      expect(shown.stale, real.stale);
      expect(shown.sigmaM, real.sigmaM);
      expect(shown.coneHalfAngle, real.coneHalfAngle);
      expect(shown.caption, real.caption);
    });

    test('can express "there is no bearing"', () {
      // A plain copyWith with `??` could not, and would silently keep the last
      // known bearing after the peer was lost.
      final shown = _readout()
          .withDisplayValues(relativeBearing: null, distanceM: null);
      expect(shown.relativeBearing, isNull);
      expect(shown.distanceM, isNull);
    });
  });

  group('distance formatting', () {
    test('metric shows no decimals', () {
      // The honest resolution is metres at best; a tenth of a metre on a number
      // carrying ten metres of uncertainty is trust the app has not earned.
      expect(formatDistance(12.7, imperial: false), '13 m');
      expect(splitDistance(12.7, imperial: false).value, '13');
      expect(splitDistance(12.7, imperial: false).unit, 'm');
    });

    test('imperial switches unit rather than growing digits', () {
      expect(splitDistance(1, imperial: true).unit, 'ft');
      expect(splitDistance(1000, imperial: true).unit, 'mi');
    });
  });
}
