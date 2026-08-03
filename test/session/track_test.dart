import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/session/track.dart';

TrackPoint _at(double x, double y, {int t = 0, MotionState motion = MotionState.walking}) =>
    TrackPoint(t: t, position: Vec2(x, y), heading: 0, motionState: motion);

void main() {
  group('TrackBuffer', () {
    test('keeps the first point and drops samples closer than the spacing', () {
      final track = TrackBuffer();

      track.add(_at(0, 0));
      track.add(_at(0, 0.1)); // inside the 0.25 m spacing
      track.add(_at(0, 0.2));
      track.add(_at(0, 0.3)); // far enough

      expect(track.length, 2);
      expect(track.points.first.position, const Vec2(0, 0));
      expect(track.points.last.position, const Vec2(0, 0.3));
    });

    test('a phone sitting still adds nothing at all', () {
      final track = TrackBuffer();
      for (var i = 0; i < 1000; i++) {
        track.add(_at(0, 0, t: i));
      }
      expect(track.length, 1);
      expect(track.lengthM, 0);
    });

    test('thinning halves the resolution but keeps both ends of the walk', () {
      final track = TrackBuffer(capacity: 8);

      // A straight metre-spaced line, long enough to force two thinnings.
      for (var i = 0; i <= 40; i++) {
        track.add(_at(0, i.toDouble(), t: i));
      }

      expect(track.length, lessThanOrEqualTo(8));
      expect(track.thinnings, greaterThan(0));
      // The start is what every metre of drift is measured from, so losing it
      // would be worse than losing detail everywhere.
      expect(track.points.first.position, const Vec2(0, 0));
      expect(track.points.last.position, const Vec2(0, 40));
      expect(track.spacingM, TrackBuffer.initialSpacingM * (1 << track.thinnings));
    });

    test('length is the distance walked, not the distance between survivors', () {
      final track = TrackBuffer(capacity: 8);
      for (var i = 0; i <= 40; i++) {
        track.add(_at(0, i.toDouble(), t: i));
      }
      expect(track.thinnings, greaterThan(0));
      expect(track.lengthM, closeTo(40, 1e-9));
    });

    test('length counts the path, not the displacement', () {
      final track = TrackBuffer();
      track.add(_at(0, 0));
      track.add(_at(0, 10));
      track.add(_at(0, 0)); // walked back over its own line

      expect(track.lengthM, closeTo(20, 1e-9));
      expect(track.points.last.position, const Vec2(0, 0));
    });

    test('classifies in-place footfalls apart from travel', () {
      expect(_at(0, 0, motion: MotionState.walking).displacing, isTrue);
      expect(_at(0, 0, motion: MotionState.stairs).displacing, isTrue);
      expect(_at(0, 0, motion: MotionState.inPlace).displacing, isFalse);
      expect(_at(0, 0, motion: MotionState.still).displacing, isFalse);
      expect(_at(0, 0, motion: MotionState.unknown).displacing, isFalse);
    });

    test('clear resets resolution as well as the points', () {
      final track = TrackBuffer(capacity: 8);
      for (var i = 0; i <= 40; i++) {
        track.add(_at(0, i.toDouble(), t: i));
      }
      track.clear();

      expect(track.isEmpty, isTrue);
      expect(track.lengthM, 0);
      expect(track.thinnings, 0);
      expect(track.spacingM, TrackBuffer.initialSpacingM);
    });
  });
}
