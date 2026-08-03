import 'dart:math' as math;

import '../events.dart';
import '../types.dart';
import 'geo.dart';
import 'track_fit.dart';

/// One GNSS fix, paired with what the estimator believed at that same instant.
///
/// The pairing is the whole point, and it is why this is captured inside the
/// engine rather than reconstructed afterwards: at the moment a [GpsEvent] is
/// handled, the estimator's position is exactly contemporaneous with the fix.
/// Interpolating a saved trajectory to GPS timestamps after the fact would
/// introduce an error of its own into the thing being measured.
class GpsSample {
  final Micros t;

  /// True position, metres east/north of the first usable fix.
  final Vec2 truth;

  /// Dead-reckoned position at the same instant, in the estimator's own frame.
  final Vec2 estimate;

  /// The estimator's heading at that instant, radians in its own frame.
  final double estimateHeading;

  /// Horizontal accuracy the receiver claimed, metres.
  final double accuracyM;

  /// Course over ground, radians clockwise from true north. Null when the
  /// receiver considered itself stationary.
  final double? courseRad;

  final double? speedMps;

  /// Whether this fix was accurate enough to be fitted against. Poor fixes are
  /// kept — a gap in the truth track is itself worth seeing — but excluded from
  /// every number, because a 40 m urban-canyon fix would otherwise be scored as
  /// 40 m of dead-reckoning error.
  final bool usable;

  const GpsSample({
    required this.t,
    required this.truth,
    required this.estimate,
    required this.estimateHeading,
    required this.accuracyM,
    required this.usable,
    this.courseRad,
    this.speedMps,
  });
}

/// Rotation and error over one slice of the session.
class TrackWindow {
  final Micros start;
  final Micros end;
  final int n;

  /// Frame offset solved over this window alone. Compared window to window,
  /// this is where heading drift becomes visible as a *slope* rather than a
  /// single end-of-session number.
  final double rotationRad;

  final double rmsM;

  const TrackWindow({
    required this.start,
    required this.end,
    required this.n,
    required this.rotationRad,
    required this.rmsM,
  });

  Micros get centre => start + (end - start) ~/ 2;
}

/// The side-by-side: dead reckoning against GPS, reduced to the numbers that
/// say which stage was wrong.
///
/// Read it in this order:
///
///   1. [rigidFit] `rms` — how far off the estimator really was, once the
///      unknowable frame offset is removed.
///   2. [similarityFit] `rms` against it. If letting one constant move collapses
///      the residual, the step length is miscalibrated and [stepLengthFactor] is
///      the fix.
///   3. [headingDriftRadPerMin]. If this is large, heading is walking away and
///      no step length will save it.
///
/// [alongTrackRmsM] and [crossTrackRmsM] describe the *shape* of what is left,
/// and are read last and with the route in mind — see their own notes, because
/// the obvious reading of them is wrong on a closed loop.
class GpsComparison {
  /// Fixes received, including ones too poor to use.
  final int fixes;

  /// Fixes actually fitted against.
  final int used;

  final double medianAccuracyM;

  /// Rigid fit: rotation and translation only, step length taken at face value.
  /// Its residual is the honest total error.
  final TrackFit rigidFit;

  /// The same fit with step length allowed to scale. What remains is the error
  /// that a step-length recalibration would *not* fix.
  final TrackFit similarityFit;

  /// Residual component along the direction of travel.
  ///
  /// On a walk with one direction this is distance error and [crossTrackRmsM] is
  /// heading error, which is the useful split. **On a closed loop it is not**:
  /// shrinking a loop pulls every point toward its centre, and on the legs
  /// "toward the centre" is sideways to the way the walker was going, so a short
  /// stride reports as cross-track and looks exactly like a heading fault.
  ///
  /// Since nearly every recording taken so far is a closed loop, this pair is
  /// the last thing to read rather than the first. [similarityFit] against
  /// [rigidFit] separates the same two causes on any route.
  final double alongTrackRmsM;

  /// Residual component across the direction of travel. See [alongTrackRmsM]
  /// for why this is not simply "the heading error".
  final double crossTrackRmsM;

  /// Residual on the most recent usable fix, metres. The live "how wrong am I
  /// right now" number.
  final double currentErrorM;

  final double p95ErrorM;

  /// Ground truly covered, metres, measured over [stepLengthStride] hops rather
  /// than fix to fix — see `GpsTruth._pathLength` for why that is necessary.
  ///
  /// Still the weaker of the two step-length figures. It cuts corners, and it
  /// counts a walker who wandered back and forth as having covered the ground
  /// twice. [stepLengthFactor], which comes from the fit, is the number to act
  /// on; these two are here so the fit can be sanity-checked against something
  /// with an obvious physical meaning.
  final double truthDistanceM;

  /// The estimator's own odometer over the same fixes and the same stride, so
  /// the ratio against [truthDistanceM] is like for like.
  final double estimateDistanceM;

  /// Hop length the two distances were measured over, metres.
  final double stepLengthStride;

  final List<TrackWindow> windows;

  /// Rate the frame offset walks away at, radians per minute, from the slope of
  /// the per-window rotations. Null when there are too few windows to fit a line.
  ///
  /// This is the single most diagnostic number here. A constant offset is
  /// harmless — the frame's yaw origin was always arbitrary — but a *drifting*
  /// one is unbounded error, and it puts a figure on how long the estimate
  /// survives between rendezvous resets.
  final double? headingDriftRadPerMin;

  /// Circular mean of `estimator heading - true course`, radians, over fixes
  /// taken while genuinely moving.
  ///
  /// Directly comparable with [TrackFit.rotationRad], and deliberately so: the
  /// track fit measures the frame offset from *positions*, this measures it from
  /// *directions*, and the two agreeing is strong evidence both are right.
  ///
  /// Where they disagree, the difference is the carry angle — the phone pointing
  /// somewhere other than the way its owner is walking — which is otherwise one
  /// of the hardest quantities in the pipeline to observe.
  final double? courseOffsetRad;

  /// Agreement behind [courseOffsetRad], in [0, 1].
  final double courseOffsetConcentration;

  const GpsComparison({
    required this.fixes,
    required this.used,
    required this.medianAccuracyM,
    required this.rigidFit,
    required this.similarityFit,
    required this.alongTrackRmsM,
    required this.crossTrackRmsM,
    required this.currentErrorM,
    required this.p95ErrorM,
    required this.truthDistanceM,
    required this.estimateDistanceM,
    required this.stepLengthStride,
    required this.windows,
    required this.courseOffsetConcentration,
    this.headingDriftRadPerMin,
    this.courseOffsetRad,
  });

  /// Step-length correction factor implied by the fit. Multiply the estimator's
  /// step length by this.
  double get stepLengthFactor => similarityFit.scale;

  /// Error as a fraction of ground covered, which is the form drift is usually
  /// quoted in and the form that transfers between walks of different lengths.
  double? get errorPerMetre =>
      truthDistanceM < 1.0 ? null : rigidFit.rmsM / truthDistanceM;

  @override
  String toString() => 'GpsComparison(used=$used/$fixes, '
      'rms=${rigidFit.rmsM.toStringAsFixed(1)}m, '
      'scale=${similarityFit.scale.toStringAsFixed(3)}, '
      'drift=${headingDriftRadPerMin == null ? "?" : "${(headingDriftRadPerMin! * 180 / math.pi).toStringAsFixed(2)}deg/min"})';
}

/// Accumulates GPS fixes alongside the estimate, and scores one against the
/// other.
///
/// **Nothing here ever feeds back into the estimate.** GPS is recorded as a
/// parallel measurement and read only afterwards, so a session walked with a
/// clear sky produces exactly the same trajectory it would have produced
/// indoors. That is not a limitation to be lifted later — an estimator quietly
/// corrected by the reference it is being scored against cannot be scored at all.
class GpsTruth {
  /// Fixes claiming worse accuracy than this are kept but not fitted.
  ///
  /// 15 m is deliberately generous. A phone that has just come outdoors reports
  /// 30-60 m for the first few fixes and then converges; the threshold is there
  /// to drop those, not to demand survey quality.
  final double maxAccuracyM;

  /// Longest slice the per-window rotations — and so the heading drift rate —
  /// are solved over. A ceiling rather than a fixed size: a short walk is
  /// subdivided more finely so a slope can still be fitted. See `_windows`.
  ///
  /// Long enough to contain real displacement, short enough that drift within
  /// one window is small compared to drift across the session.
  final Duration windowSpan;

  /// Minimum spread a track must have before a rotation is solved from it.
  final double minSpreadM;

  /// Below this speed a GPS course is noise, not a direction, so it is left out
  /// of [GpsComparison.courseOffsetRad].
  final double minCourseSpeedMps;

  /// How much of a window's shape the fitted rotation must account for before
  /// that window is allowed into the drift regression. See [TrackFit.coherence].
  ///
  /// Exists because of what a dancefloor looks like to this code. Two minutes
  /// standing in one place gives a window of GNSS scatter several metres wide —
  /// wide enough to clear any spread threshold — paired with an estimate that is
  /// also going nowhere. A rotation solved from that is a uniformly random
  /// angle, and one of them is enough to send the drift slope anywhere: on the
  /// synthetic loop, a single such window turned +2 deg/min into -6 deg/min.
  final double minWindowCoherence;

  final List<GpsSample> _samples = [];
  LocalTangentPlane? _plane;
  GpsComparison? _cached;
  List<Vec2>? _cachedOverlay;

  GpsTruth({
    this.maxAccuracyM = 15.0,
    this.windowSpan = const Duration(seconds: 60),
    this.minSpreadM = 3.0,
    this.minCourseSpeedMps = 0.7,
    this.minWindowCoherence = 0.5,
  });

  /// Where the truth track's origin sits, once a first usable fix has arrived.
  LocalTangentPlane? get plane => _plane;

  List<GpsSample> get samples => List.unmodifiable(_samples);

  int get fixCount => _samples.length;

  int get usableCount {
    var n = 0;
    for (final s in _samples) {
      if (s.usable) n++;
    }
    return n;
  }

  GpsSample? get lastFix => _samples.isEmpty ? null : _samples.last;

  /// Records a fix against the estimator's contemporaneous state.
  void add(
    GpsEvent e, {
    required Vec2 estimate,
    required double estimateHeading,
  }) {
    final usable = e.accuracyM > 0 && e.accuracyM <= maxAccuracyM;

    // The origin is taken from the first *usable* fix, so the truth frame is not
    // anchored on the 50 m fix the receiver produced before it had settled.
    if (_plane == null && usable) {
      _plane = LocalTangentPlane.at(e.latitude, e.longitude);
    }
    final plane = _plane;
    if (plane == null) {
      // Nothing to project against yet. Kept as an unusable sample so the fix
      // count still reflects that the receiver was reporting.
      _samples.add(GpsSample(
        t: e.t,
        truth: Vec2.zero,
        estimate: estimate,
        estimateHeading: estimateHeading,
        accuracyM: e.accuracyM,
        courseRad: e.courseRad,
        speedMps: e.speedMps,
        usable: false,
      ));
      _cached = null;
    _cachedOverlay = null;
      return;
    }

    _samples.add(GpsSample(
      t: e.t,
      truth: plane.project(e.latitude, e.longitude),
      estimate: estimate,
      estimateHeading: estimateHeading,
      accuracyM: e.accuracyM,
      courseRad: e.courseRad,
      speedMps: e.speedMps,
      usable: usable,
    ));
    _cached = null;
    _cachedOverlay = null;
  }

  /// The side-by-side, or null while there is too little to say anything.
  ///
  /// Cached and invalidated by [add], so this stays cheap to read from a
  /// snapshot taken per sensor batch: the work happens once per fix, at 1 Hz,
  /// not once per snapshot.
  GpsComparison? get comparison => _cached ??= _compute();

  /// The truth track expressed in the estimator's own frame, oldest first, ready
  /// to draw straight over the trail.
  ///
  /// Uses the **rigid** fit — rotation and translation only. Allowing scale in
  /// would shrink or stretch the reference onto the estimate, which is precisely
  /// the error the overlay exists to show; the picture would then look correct
  /// no matter how badly step length was calibrated.
  ///
  /// Empty until there is a fit, and cached against the fix count so a painter
  /// can read it every frame.
  List<Vec2> get truthInEstimateFrame {
    final existing = _cachedOverlay;
    if (existing != null) return existing;
    final fit = comparison?.rigidFit;
    final overlay = fit == null
        ? const <Vec2>[]
        : [
            for (final s in _samples)
              if (s.usable) fit.unapply(s.truth),
          ];
    return _cachedOverlay = overlay;
  }

  GpsComparison? _compute() {
    final used = _samples.where((s) => s.usable).toList(growable: false);
    if (used.length < 2) return null;

    final estimates = [for (final s in used) s.estimate];
    final truths = [for (final s in used) s.truth];

    final rigid = TrackFit.solve(estimates, truths,
        fitScale: false, minSpreadM: minSpreadM);
    final similarity = TrackFit.solve(estimates, truths,
        fitScale: true, minSpreadM: minSpreadM);
    if (rigid == null || similarity == null) return null;

    // --- Accuracy -----------------------------------------------------------
    final accuracies = [for (final s in used) s.accuracyM]..sort();
    final medianAccuracy = accuracies[accuracies.length ~/ 2];

    // --- Residual split -----------------------------------------------------
    //
    // The shape of what is left, resolved onto the direction of travel. Read
    // last and with the route in mind — see [GpsComparison.alongTrackRmsM] for
    // why "across = heading, along = distance" is true on a straight walk and
    // false on a loop.
    var alongSq = 0.0, crossSq = 0.0;
    var splitCount = 0;
    final errors = <double>[];
    for (var i = 0; i < used.length; i++) {
      final r = rigid.residual(estimates[i], truths[i]);
      errors.add(r.norm);

      final travel = _travelDirection(truths, i, medianAccuracy);
      if (travel == null) continue;
      final along = r.x * travel.x + r.y * travel.y;
      // Perpendicular in the same handedness, so the sign of the cross-track
      // term stays meaningful if anyone ever wants it.
      final cross = r.x * travel.y - r.y * travel.x;
      alongSq += along * along;
      crossSq += cross * cross;
      splitCount++;
    }
    errors.sort();

    // --- Distances ----------------------------------------------------------
    //
    // Both tracks measured with the same decimation, so the ratio between them
    // means something. See [_pathLength] for why summing consecutive fixes does
    // not work.
    final stride = math.max(8.0, 4.0 * medianAccuracy);
    final truthDistance = _pathLength(truths, stride);
    final estimateDistance = _pathLength(estimates, stride);

    // --- Course against heading ---------------------------------------------
    final course = CircularAccumulator();
    for (final s in used) {
      final c = s.courseRad;
      final v = s.speedMps;
      if (c == null || v == null || v < minCourseSpeedMps) continue;
      // Estimator frame minus true north, matching TrackFit's rotation sign:
      // subtracting the rotation from a heading in the estimator's frame is
      // what makes it a true bearing.
      course.add(angleDiff(s.estimateHeading, c));
    }

    final windows = _windows(used, medianAccuracy);

    return GpsComparison(
      fixes: _samples.length,
      used: used.length,
      medianAccuracyM: medianAccuracy,
      rigidFit: rigid,
      similarityFit: similarity,
      alongTrackRmsM: splitCount == 0 ? 0 : math.sqrt(alongSq / splitCount),
      crossTrackRmsM: splitCount == 0 ? 0 : math.sqrt(crossSq / splitCount),
      currentErrorM: errors.isEmpty
          ? 0
          : rigid.residual(estimates.last, truths.last).norm,
      p95ErrorM: errors[((errors.length - 1) * 0.95).round()],
      truthDistanceM: truthDistance,
      estimateDistanceM: estimateDistance,
      windows: windows,
      headingDriftRadPerMin: _driftRate(windows),
      stepLengthStride: stride,
      courseOffsetRad: course.count >= 5 ? course.mean : null,
      courseOffsetConcentration: course.concentration,
    );
  }

  /// Distance along a track, measured only between points at least [strideM]
  /// apart.
  ///
  /// Summing consecutive fixes does not work, and fails in the direction that
  /// flatters nothing: independent scatter of sigma on every fix adds roughly
  /// `sqrt(2)*sigma` of spurious length to *every* segment, whether or not the
  /// walker moved. On the synthetic loop — 70 m of walking, two minutes of
  /// standing still, 176 fixes at 3 m — that summed to 950 m, of which 880 m was
  /// the receiver twitching in place.
  ///
  /// Decimating first fixes it, because the error is per-segment and decimation
  /// removes segments. Residual inflation is about `(sigma/strideM)^2`, so a
  /// stride of four sigma leaves a few percent — while a stride much longer than
  /// that starts cutting corners off the real path, which is the other way to be
  /// wrong. The same stride is applied to both tracks so their ratio stays fair.
  static double _pathLength(List<Vec2> points, double strideM) {
    if (points.length < 2) return 0;
    var total = 0.0;
    var anchor = points.first;
    for (var i = 1; i < points.length; i++) {
      final d = (points[i] - anchor).norm;
      if (d < strideM) continue;
      total += d;
      anchor = points[i];
    }
    return total;
  }

  /// Unit direction of travel at [i], from the neighbouring truth positions.
  /// Null where the walker was not going anywhere and there is no direction to
  /// resolve the residual onto.
  ///
  /// The baseline widens until the displacement across it clears the receiver's
  /// own scatter, rather than being fixed at the neighbouring fixes.
  ///
  /// It has to. Adjacent fixes at 1 Hz and walking pace are under 3 m apart,
  /// which is inside the noise of a 4 m fix, so a direction taken from them is
  /// mostly the direction of the error — and resolving the residual onto a
  /// random axis spreads a real cross-track error evenly across both components,
  /// hiding exactly what the split exists to show. Widening instead of rejecting
  /// keeps the measurement: the heading over ten seconds of walking is well
  /// determined even when the heading over one second is not.
  ///
  /// Capped, because a baseline long enough to span a corner reports the chord
  /// and calls a genuine turn a straight line.
  static const int _maxTravelHalfWidth = 8;

  Vec2? _travelDirection(List<Vec2> truths, int i, double accuracyM) {
    final needed = math.max(1.5, 1.5 * accuracyM);
    for (var half = 1; half <= _maxTravelHalfWidth; half++) {
      final lo = i - half < 0 ? 0 : i - half;
      final hi = i + half >= truths.length ? truths.length - 1 : i + half;
      if (lo == hi) break;
      final d = truths[hi] - truths[lo];
      final n = d.norm;
      if (n >= needed) return Vec2(d.x / n, d.y / n);
      // Both ends already clamped to the track, so widening further cannot help.
      if (lo == 0 && hi == truths.length - 1) break;
    }
    return null;
  }

  /// Windows the drift regression wants before it will fit a slope, with room
  /// to spare for the ones a stationary stretch will cost it.
  static const int _targetWindows = 6;

  /// Floor on the adaptive window. Below this a window stops containing enough
  /// walking to determine a rotation, and shrinking further trades a measurement
  /// for more instances of no measurement.
  static const Duration _minWindowSpan = Duration(seconds: 20);

  List<TrackWindow> _windows(List<GpsSample> used, double medianAccuracyM) {
    final windows = <TrackWindow>[];
    if (windowSpan <= Duration.zero || used.isEmpty) return windows;

    // [windowSpan] is a ceiling, not a fixed size. A short walk divided into
    // 60 s slices yields two or three, one of which is usually spent standing
    // still — and three is the minimum a slope can be fitted through, so the
    // drift rate, which is the most diagnostic number here, silently goes
    // missing on exactly the short walks a tester does first. Subdividing
    // further costs nothing on a long session, where the ceiling still applies.
    final total = used.last.t - used.first.t;
    final span = math.min(
      windowSpan.inMicroseconds,
      math.max(_minWindowSpan.inMicroseconds, total ~/ _targetWindows),
    );
    if (span <= 0) return windows;

    // A window has to cover more ground than the receiver's own scatter before
    // any shape in it is real. Scaled off the measured accuracy rather than
    // fixed, so a good fix under open sky is not held to the same bar as a
    // marginal one between buildings.
    final spread = math.max(minSpreadM, 2.0 * medianAccuracyM);

    var start = 0;
    while (start < used.length) {
      final t0 = used[start].t;
      var end = start;
      while (end < used.length && used[end].t - t0 < span) {
        end++;
      }
      if (end - start >= 2) {
        final slice = used.sublist(start, end);
        final fit = TrackFit.solve(
          [for (final s in slice) s.estimate],
          [for (final s in slice) s.truth],
          fitScale: false,
          minSpreadM: spread,
          minCoherence: minWindowCoherence,
        );
        // A window where the walker stood still yields no rotation, and is
        // skipped rather than filled with a guess. Skipping leaves a gap in the
        // series, which the drift regression handles by using real timestamps
        // rather than window indices.
        if (fit != null) {
          windows.add(TrackWindow(
            start: t0,
            end: slice.last.t,
            n: slice.length,
            rotationRad: fit.rotationRad,
            rmsM: fit.rmsM,
          ));
        }
      }
      if (end == start) end = start + 1;
      start = end;
    }
    return windows;
  }

  /// Least-squares slope of the per-window rotations against time.
  ///
  /// The series is unwrapped first. Without that, an offset crossing +-pi
  /// between two windows reads as a 360-degree jump and produces a drift rate
  /// off by orders of magnitude — the classic failure of differencing angles,
  /// and the reason [wrapPi] exists.
  double? _driftRate(List<TrackWindow> windows) {
    if (windows.length < 3) return null;

    var unwrapped = windows.first.rotationRad;
    final xs = <double>[];
    final ys = <double>[];
    for (var i = 0; i < windows.length; i++) {
      if (i > 0) {
        unwrapped += angleDiff(windows[i].rotationRad, windows[i - 1].rotationRad);
      }
      xs.add((windows[i].centre - windows.first.centre) / kMicrosPerSecond / 60.0);
      ys.add(unwrapped);
    }

    final n = xs.length;
    final xBar = xs.reduce((a, b) => a + b) / n;
    final yBar = ys.reduce((a, b) => a + b) / n;
    var num = 0.0, den = 0.0;
    for (var i = 0; i < n; i++) {
      final dx = xs[i] - xBar;
      num += dx * (ys[i] - yBar);
      den += dx * dx;
    }
    if (den < 1e-9) return null;
    return num / den;
  }
}
