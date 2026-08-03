import 'dart:collection';

import '../core/model.dart';
import '../core/types.dart';

/// One sample of the estimated trajectory, kept for drawing and nothing else.
///
/// Never fed back into the engine. The recording on disk remains the source of
/// truth for any analysis; this is the on-screen line and is allowed to be lossy.
class TrackPoint {
  final Micros t;
  final Vec2 position;
  final double heading;
  final MotionState motionState;

  const TrackPoint({
    required this.t,
    required this.position,
    required this.heading,
    required this.motionState,
  });

  /// Whether this sample was taken while actually going somewhere. Drawn in a
  /// different colour, because a stretch of dancing that leaks displacement is
  /// the failure the test walk is designed to provoke and it should be visible
  /// on the line rather than only in the step counters.
  bool get displacing =>
      motionState == MotionState.walking || motionState == MotionState.stairs;
}

/// The live trail: a distance-decimated history of where the estimator thinks it
/// has been.
///
/// Two properties matter and they pull against each other. The whole walk must
/// stay on screen — a ring buffer that drops the beginning would throw away the
/// first mark, which is the half of the closed-loop measurement everything is
/// scored against — and the list must stay small enough to re-stroke at the
/// batch rate. So the buffer never forgets a *region*: when it fills, it halves
/// its own resolution and doubles the spacing, which keeps the shape of the
/// entire session at steadily coarser detail instead of keeping recent detail
/// and losing the start.
class TrackBuffer {
  /// Distance between kept samples when the buffer is empty, metres. A quarter
  /// of a metre puts roughly three points in a stride, which is enough for a
  /// corner to look like a corner.
  static const double initialSpacingM = 0.25;

  /// Points held before resolution is halved. At the initial spacing this is a
  /// kilometre of walking, and every halving doubles the reach.
  final int capacity;

  final List<TrackPoint> _points = [];
  double _spacingM = initialSpacingM;
  int _thinnings = 0;
  double _lengthM = 0;

  TrackBuffer({this.capacity = 4000}) : assert(capacity >= 4);

  /// The trail, oldest first. A view, not a copy: cheap to hand to a painter on
  /// every frame, and must not be mutated by the caller.
  List<TrackPoint> get points => UnmodifiableListView(_points);

  int get length => _points.length;
  bool get isEmpty => _points.isEmpty;

  /// Current decimation distance, metres. Grows as the session outlives the
  /// buffer's capacity.
  double get spacingM => _spacingM;

  /// How many times resolution has been halved. Surfaced so a very long session
  /// can say so rather than quietly drawing a coarser line.
  int get thinnings => _thinnings;

  TrackPoint? get last => _points.isEmpty ? null : _points.last;

  /// Distance along the drawn line, metres. Accumulated as points arrive rather
  /// than measured off the survivors, so thinning does not shorten the walk.
  ///
  /// This is the estimator's odometer, not the walker's: it counts every metre
  /// the estimate moved, including metres it invented while standing still.
  double get lengthM => _lengthM;

  /// Offers a sample. Kept only if it is far enough from the previous one, so a
  /// phone sitting on a table adds nothing at all.
  void add(TrackPoint point) {
    final previous = _points.isEmpty ? null : _points.last;
    if (previous != null) {
      final moved = (point.position - previous.position).norm;
      if (moved < _spacingM) return;
      _lengthM += moved;
    }
    _points.add(point);
    if (_points.length > capacity) _thin();
  }

  /// Drops every second point and doubles the spacing, keeping both ends.
  void _thin() {
    var write = 0;
    for (var read = 0; read < _points.length; read++) {
      if (read.isEven || read == _points.length - 1) {
        _points[write++] = _points[read];
      }
    }
    _points.length = write;
    _spacingM *= 2;
    _thinnings++;
  }

  void clear() {
    _points.clear();
    _spacingM = initialSpacingM;
    _thinnings = 0;
    _lengthM = 0;
  }
}
