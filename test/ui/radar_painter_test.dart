import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ui/radar/radar_painter.dart';
import 'package:offline_location/ui/radar/radar_readout.dart';

/// Paints [readout] at a fixed size and returns without error, or fails.
///
/// The cases below are the degenerate ones — an infinite sigma, a half-turn
/// cone, no bearing at all — and every one of them is reachable in the first
/// seconds of a session, before anything has been heard from the peer. A
/// painter that throws on those takes the whole screen down at exactly the
/// moment the user opened it.
Future<void> _paint(WidgetTester tester, RadarReadout readout) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 300,
            height: 300,
            child: CustomPaint(
              painter: RadarPainter(
                readout: readout,
                accent: Colors.purpleAccent,
                dim: Colors.grey,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  expect(tester.takeException(), isNull);
}

RadarReadout _readout({
  double? relativeBearing = 0.0,
  double coneHalfAngle = 0.2,
  double? distanceM = 40,
  double sigmaM = 4,
  bool stale = false,
  bool pointing = true,
}) =>
    RadarReadout(
      relativeBearing: relativeBearing,
      coneHalfAngle: coneHalfAngle,
      distanceM: distanceM,
      sigmaM: sigmaM,
      stale: stale,
      pointing: pointing,
      caption: '',
    );

void main() {
  testWidgets('paints a confident, close estimate', (tester) async {
    await _paint(tester, _readout());
  });

  testWidgets('paints with nothing known yet', (tester) async {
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

  testWidgets('paints a half-turn cone without an arrow', (tester) async {
    await _paint(
      tester,
      _readout(coneHalfAngle: math.pi, pointing: false),
    );
  });

  testWidgets('paints a stale reading', (tester) async {
    await _paint(tester, _readout(stale: true, coneHalfAngle: 1.0));
  });

  testWidgets('paints a bearing behind the user', (tester) async {
    await _paint(tester, _readout(relativeBearing: -math.pi));
  });

  testWidgets('repaints when the bearing moves and not when it does not',
      (tester) async {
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
      accent: Colors.purpleAccent,
      dim: Colors.grey,
    );

    expect(base.shouldRepaint(base), isFalse);
    expect(
      RadarPainter(
        readout: _readout(relativeBearing: 1.0),
        accent: Colors.purpleAccent,
        dim: Colors.grey,
      ).shouldRepaint(base),
      isTrue,
    );
  });
}
