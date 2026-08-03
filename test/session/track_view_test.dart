import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/session/track.dart';
import 'package:offline_location/ui/debug/track_view.dart';

/// The painter runs on the phone during the measurement walk, so the states it
/// must survive are the awkward ones: nothing recorded yet, one point, a session
/// that has not moved, and an uncertainty that is still infinite.
Future<void> _pump(
  WidgetTester tester, {
  required List<TrackPoint> points,
  Vec2 position = Vec2.zero,
  double sigmaM = 0,
  double? travelHeading,
  List<Vec2> marks = const [],
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: TrackView(
        points: points,
        position: position,
        heading: 0.5,
        travelHeading: travelHeading,
        sigmaM: sigmaM,
        marks: marks,
        now: 1000000,
      ),
    ),
  ));
  await tester.pump();
}

List<TrackPoint> _line(int count) => [
      for (var i = 0; i < count; i++)
        TrackPoint(
          t: i * 1000000,
          position: Vec2(0, i.toDouble()),
          heading: 0,
          motionState: i.isEven ? MotionState.walking : MotionState.inPlace,
        ),
    ];

void main() {
  testWidgets('paints with nothing recorded yet', (tester) async {
    await _pump(tester, points: const []);
    expect(tester.takeException(), isNull);
    expect(find.byType(TrackView), findsOneWidget);
  });

  testWidgets('paints a single point without a zero-span window', (tester) async {
    await _pump(tester, points: _line(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('paints a trail with an infinite sigma', (tester) async {
    await _pump(
      tester,
      points: _line(50),
      position: const Vec2(0, 49),
      sigmaM: double.infinity,
      marks: const [Vec2.zero, Vec2(0, 49)],
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('paints both arrows when a travel heading is supplied', (tester) async {
    await _pump(tester, points: _line(10), travelHeading: 1.2, sigmaM: 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets('toggles between fit and follow', (tester) async {
    await _pump(tester, points: _line(50), position: const Vec2(0, 49));

    expect(find.byIcon(Icons.my_location), findsOneWidget);
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pump();

    expect(find.byIcon(Icons.fit_screen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
