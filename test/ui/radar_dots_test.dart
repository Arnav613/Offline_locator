import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine_state.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/ui/radar/radar_painter.dart';
import 'package:offline_location/ui/radar/radar_readout.dart';

const _caps = DeviceCapabilities(platform: 'android');

final _bob = PeerId('bob');
final _carol = PeerId('carol');

EngineState _state({
  Map<PeerId, PeerSolution> peers = const {},
  double selfHeading = 0,
}) =>
    EngineState(
      now: 0,
      selfCapabilities: _caps,
      selfHeading: selfHeading,
      peers: peers,
    );

PeerSolution _solution(
  PeerId id, {
  double? bearingRad = 0,
  double? rangeM = 20,
  double? sigmaM = 4,
  int hops = 0,
  RangingTier tier = RangingTier.linked,
}) =>
    PeerSolution(
      id: id,
      position: bearingRad == null || rangeM == null
          ? null
          : Vec2(math.sin(bearingRad) * rangeM, math.cos(bearingRad) * rangeM),
      sigmaM: sigmaM,
      rangeM: rangeM,
      bearingRad: bearingRad,
      tier: tier,
      hops: hops,
    );

RadarReadout _readout({double? distanceM = 20}) => RadarReadout(
      relativeBearing: 0,
      coneHalfAngle: 0.2,
      distanceM: distanceM,
      sigmaM: 3,
      stale: false,
      pointing: true,
      caption: '',
      together: false,
      indistinct: false,
    );

Future<void> _paint(
  WidgetTester tester,
  List<RadarDot> others, {
  RadarReadout? readout,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 300,
            height: 300,
            child: CustomPaint(
              painter: RadarPainter(
                readout: readout ?? _readout(),
                accent: Colors.purpleAccent,
                dim: Colors.grey,
                others: others,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  expect(tester.takeException(), isNull);
}

void main() {
  group('turning a snapshot into dots', () {
    test('a pairwise session produces the one friend it has', () {
      final dots = RadarDot.from(
        _state(peers: {PeerId.solo: _solution(PeerId.solo)}),
        focus: PeerId.solo,
      );
      expect(dots, hasLength(1));
      expect(dots.single.focused, isTrue);
    });

    test('a bearing is turned into one relative to the way we are facing', () {
      // Neither the bearing to a friend nor our own heading is a real-world
      // direction. Only the difference between them is drawable on a dial that
      // does not know where north is.
      final dots = RadarDot.from(
        _state(
          peers: {_bob: _solution(_bob, bearingRad: math.pi / 2)},
          selfHeading: math.pi / 2,
        ),
      );
      expect(dots.single.relativeBearing, closeTo(0, 1e-9));
    });

    /// A distance with no direction is not a point, and putting it at an
    /// arbitrary bearing invents the one number a user acts on.
    test('a friend with no direction is not drawable', () {
      final dots = RadarDot.from(
        _state(peers: {_bob: _solution(_bob, bearingRad: null)}),
      );
      expect(dots.single.drawable, isFalse);
    });

    test('a friend with no distance is not drawable either', () {
      final dots = RadarDot.from(
        _state(peers: {_bob: _solution(_bob, rangeM: null)}),
      );
      expect(dots.single.drawable, isFalse);
    });

    test('a relayed friend says so; a direct one does not', () {
      final dots = RadarDot.from(
        _state(peers: {
          _bob: _solution(_bob),
          _carol: _solution(_carol, hops: 2),
        }),
      );
      final byId = {for (final d in dots) d.id: d};
      expect(byId[_bob]!.relayed, isFalse);
      expect(byId[_carol]!.relayed, isTrue);
      expect(byId[_carol]!.hops, 2);
    });

    test('a name is used when the roster has one, and a fallback when not', () {
      final dots = RadarDot.from(
        _state(peers: {_bob: _solution(_bob), _carol: _solution(_carol)}),
        names: {_bob: 'Bob'},
        fallbackName: 'a friend',
      );
      final byId = {for (final d in dots) d.id: d};
      expect(byId[_bob]!.name, 'Bob');
      // Better on a dial than a hex id.
      expect(byId[_carol]!.name, 'a friend');
    });

    test('a lost friend is marked stale', () {
      final dots = RadarDot.from(
        _state(peers: {_bob: _solution(_bob, tier: RangingTier.lost)}),
      );
      expect(dots.single.stale, isTrue);
    });
  });

  group('painting several friends', () {
    testWidgets('an empty list paints the pairwise dial unchanged',
        (tester) async {
      await _paint(tester, const []);
    });

    testWidgets('friends at wildly different distances all paint',
        (tester) async {
      await _paint(tester, [
        RadarDot(
          id: _bob,
          name: 'Bob',
          relativeBearing: 0,
          distanceM: 5,
          sigmaM: 2,
        ),
        RadarDot(
          id: _carol,
          name: 'Carol',
          relativeBearing: math.pi,
          distanceM: 400,
          sigmaM: 60,
          hops: 3,
        ),
      ]);
    });

    /// Reachable within the first seconds of a group session, before anything
    /// has anchored. A painter that throws here takes the screen down at the
    /// moment the user opened it.
    testWidgets('an unplaceable friend and an infinite sigma both paint',
        (tester) async {
      await _paint(tester, [
        RadarDot(
          id: _bob,
          name: 'Bob',
          relativeBearing: null,
          distanceM: null,
          sigmaM: double.infinity,
        ),
        RadarDot(
          id: _carol,
          name: 'Carol',
          relativeBearing: 0,
          distanceM: 10,
          sigmaM: double.infinity,
        ),
      ]);
    });

    testWidgets('a dial with no distance of its own still paints friends',
        (tester) async {
      await _paint(
        tester,
        [
          RadarDot(
            id: _bob,
            name: 'Bob',
            relativeBearing: 1,
            distanceM: 30,
            sigmaM: 5,
          ),
        ],
        readout: _readout(distanceM: null),
      );
    });
  });

  group('repainting', () {
    RadarPainter painter(List<RadarDot> others) => RadarPainter(
          readout: _readout(),
          accent: Colors.purpleAccent,
          dim: Colors.grey,
          others: others,
        );

    RadarDot dot({double distanceM = 10, int hops = 0}) => RadarDot(
          id: _bob,
          name: 'Bob',
          relativeBearing: 0,
          distanceM: distanceM,
          sigmaM: 2,
          hops: hops,
        );

    /// The dots are rebuilt from a fresh snapshot every frame, so comparing by
    /// identity would repaint the dial continuously and defeat the point of
    /// having a shouldRepaint at all.
    test('an identical set of dots does not force a repaint', () {
      expect(painter([dot()]).shouldRepaint(painter([dot()])), isFalse);
    });

    test('a friend who moved forces a repaint', () {
      expect(
        painter([dot(distanceM: 20)]).shouldRepaint(painter([dot()])),
        isTrue,
      );
    });

    test('a friend who became a relay forces a repaint', () {
      expect(painter([dot(hops: 1)]).shouldRepaint(painter([dot()])), isTrue);
    });

    test('a friend arriving or leaving forces a repaint', () {
      expect(painter([dot()]).shouldRepaint(painter(const [])), isTrue);
    });
  });
}
