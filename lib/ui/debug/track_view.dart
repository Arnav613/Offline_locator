import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/types.dart';
import '../../session/track.dart';
import '../design/design.dart';

/// The estimated trajectory, drawn live.
///
/// Numbers on the debug screen say *how far* the estimate has wandered; they
/// cannot say *how*. A line can: a heading that is slowly rotating draws a loop
/// that fails to close in a characteristic curl, a stuck magnetometer draws
/// straight legs at the wrong angles, and displacement leaking out of a stretch
/// of dancing draws a fuzzy ball where the walker was standing still. All three
/// produce the same single drift figure, and they need completely different
/// fixes.
///
/// Everything here is drawn in the session-local frame — metres east and north
/// of the session origin, +y up the screen. Nothing is rotated to face the
/// walker, because a view that turns with the phone hides exactly the rotation
/// this screen exists to expose.
class TrackView extends StatefulWidget {
  /// The trail, oldest first.
  final List<TrackPoint> points;

  /// Where the estimator thinks it is right now. Drawn as the head of the line,
  /// live, rather than waiting for the next decimated trail point.
  final Vec2 position;

  /// Device heading, radians clockwise from the frame's north.
  final double heading;

  /// Direction of travel, when the carry offset is known — that is, [heading]
  /// plus the misalignment estimate. Drawn as the solid arrow, with [heading]
  /// behind it in outline, so the two can be seen disagreeing.
  final double? travelHeading;

  /// One-sigma positional uncertainty, metres. Drawn as a circle so the line is
  /// read with its own error bar attached.
  final double sigmaM;

  /// Ground-truth marks, in the order they were dropped, at the position the
  /// estimator believed at the time.
  final List<Vec2> marks;

  /// The GNSS track, already rotated and shifted into this frame, oldest first.
  ///
  /// Empty unless the walk was under a sky. Comparing it to [points] by eye is
  /// the fastest diagnostic on this screen and the reason the overlay exists:
  /// two lines that stay parallel but drift apart are a step-length error, two
  /// that fan open from a common start are a heading error, and a line that
  /// balloons where the other stands still is displacement leaking out of
  /// footfalls that went nowhere. The single drift figure is the same for all
  /// three.
  ///
  /// The caller does the transform because only it knows the fit — and because
  /// the *rigid* fit is the one to use. Letting scale into the overlay would
  /// stretch the truth onto the estimate and hide the very error being looked for.
  final List<Vec2> truthPoints;

  /// Engine time of [position]. Used only to pick out the recent tail.
  final Micros now;

  final double height;

  const TrackView({
    super.key,
    required this.points,
    required this.position,
    required this.heading,
    required this.now,
    this.travelHeading,
    this.sigmaM = 0,
    this.marks = const [],
    this.truthPoints = const [],
    this.height = 300,
  });

  @override
  State<TrackView> createState() => _TrackViewState();
}

class _TrackViewState extends State<TrackView> {
  /// Follow mode keeps a fixed-scale window centred on the walker; fit mode
  /// keeps the whole session in frame.
  ///
  /// Fit is the default because the measurement is about the shape of the whole
  /// walk. Follow exists for the other job this view does — glancing at the
  /// phone mid-walk to see whether the last few metres went the way you did.
  bool _follow = false;

  /// Multiplier on the automatic scale, and a translation in screen pixels.
  ///
  /// Layered on top of fit/follow rather than replacing them: the automatic
  /// framing is right the large majority of the time, and what was missing was
  /// the ability to go and look at one corner of a walk without losing it. Both
  /// reset whenever the framing mode changes, because a pan that made sense
  /// over the whole session means nothing in a 40 m follow window.
  double _zoom = 1;
  Offset _pan = Offset.zero;

  /// Zoom at the start of the current pinch, so the gesture is relative.
  double _zoomStart = 1;
  Offset _panStart = Offset.zero;

  bool get _adjusted => _zoom != 1 || _pan != Offset.zero;

  void _reset() {
    setState(() {
      _zoom = 1;
      _pan = Offset.zero;
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Stack(
      children: [
        SizedBox(
          height: widget.height,
          width: double.infinity,
          child: ClipRect(
            child: GestureDetector(
              onScaleStart: (_) {
                _zoomStart = _zoom;
                _panStart = _pan;
              },
              onScaleUpdate: (d) => setState(() {
                // Clamped hard at both ends. Below 1:1 the fitted view already
                // holds everything, and past 40x a metre fills the screen and
                // the grid stops being able to label itself.
                _zoom = (_zoomStart * d.scale).clamp(1.0, 40.0);
                _pan = _panStart + d.focalPointDelta;
              }),
              child: CustomPaint(
                painter: _TrackPainter(
                  points: widget.points,
                  position: widget.position,
                  heading: widget.heading,
                  travelHeading: widget.travelHeading,
                  sigmaM: widget.sigmaM,
                  marks: widget.marks,
                  truthPoints: widget.truthPoints,
                  now: widget.now,
                  follow: _follow,
                  zoom: _zoom,
                  pan: _pan,
                  scheme: scheme,
                  colors: context.appColors,
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 4,
          right: 4,
          child: Row(
            children: [
              if (_adjusted)
                IconButton.filledTonal(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Back to the automatic view',
                  onPressed: _reset,
                  icon: const Icon(Icons.zoom_out_map, size: 18),
                ),
              const SizedBox(width: 4),
              IconButton.filledTonal(
                visualDensity: VisualDensity.compact,
                tooltip: _follow ? 'Fit the whole walk' : 'Follow me at 40 m',
                onPressed: () => setState(() {
                  _follow = !_follow;
                  _zoom = 1;
                  _pan = Offset.zero;
                }),
                icon: Icon(
                    _follow ? Icons.fit_screen : Icons.my_location, size: 18),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _TrackPainter extends CustomPainter {
  final List<TrackPoint> points;
  final Vec2 position;
  final double heading;
  final double? travelHeading;
  final double sigmaM;
  final List<Vec2> marks;
  final List<Vec2> truthPoints;
  final Micros now;
  final bool follow;

  /// Manual multiplier on the fitted scale, and a screen-space translation.
  /// Both are 1 / zero when the view is following its automatic framing.
  final double zoom;
  final Offset pan;

  final ColorScheme scheme;

  /// Semantic roles, so the three series here are drawn in the same colours the
  /// charts use for the same meanings. These used to be `Colors.orangeAccent`
  /// and friends, which ignore the theme entirely — the GPS band in particular
  /// was near-invisible against a light surface.
  final AppColors colors;

  /// Span of the follow window, metres. Wide enough to hold a couple of legs of
  /// a walk, tight enough that a single stride is visible.
  static const double _followSpanM = 40;

  /// Smallest span the fitted view will zoom to. Without a floor, a session that
  /// has not moved yet fills the canvas with a metre of sensor noise and looks
  /// like a catastrophe.
  static const double _minSpanM = 8;

  /// How much of the trail is drawn as the bright "recent" tail.
  static const Duration _tail = Duration(seconds: 20);

  const _TrackPainter({
    required this.points,
    required this.position,
    required this.heading,
    required this.travelHeading,
    required this.sigmaM,
    required this.marks,
    required this.truthPoints,
    required this.now,
    required this.follow,
    required this.zoom,
    required this.pan,
    required this.scheme,
    required this.colors,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    // --- World window ---------------------------------------------------
    double minX = position.x, maxX = position.x;
    double minY = position.y, maxY = position.y;

    if (follow) {
      minX -= _followSpanM / 2;
      maxX += _followSpanM / 2;
      minY -= _followSpanM / 2;
      maxY += _followSpanM / 2;
    } else {
      for (final p in points) {
        minX = math.min(minX, p.position.x);
        maxX = math.max(maxX, p.position.x);
        minY = math.min(minY, p.position.y);
        maxY = math.max(maxY, p.position.y);
      }
      for (final m in marks) {
        minX = math.min(minX, m.x);
        maxX = math.max(maxX, m.x);
        minY = math.min(minY, m.y);
        maxY = math.max(maxY, m.y);
      }
      // The truth track has to be inside the window too. If the estimate has
      // wandered off, the gap between the two lines is the entire point of the
      // picture, and framing only the estimate would crop it out.
      for (final p in truthPoints) {
        minX = math.min(minX, p.x);
        maxX = math.max(maxX, p.x);
        minY = math.min(minY, p.y);
        maxY = math.max(maxY, p.y);
      }
      final pad = math.max((maxX - minX), (maxY - minY)) * 0.10 + 1.0;
      minX -= pad;
      maxX += pad;
      minY -= pad;
      maxY += pad;
    }

    final centreX = (minX + maxX) / 2;
    final centreY = (minY + maxY) / 2;
    final worldW = math.max(maxX - minX, _minSpanM);
    final worldH = math.max(maxY - minY, _minSpanM);
    // The manual zoom multiplies the fitted scale; the manual pan is applied in
    // screen space afterwards, so dragging moves the picture by exactly the
    // number of pixels the finger moved regardless of how far it is zoomed in.
    final scale =
        math.min(size.width / worldW, size.height / worldH) * zoom;

    Offset toScreen(Vec2 p) => Offset(
          size.width / 2 + (p.x - centreX) * scale + pan.dx,
          size.height / 2 - (p.y - centreY) * scale + pan.dy,
        );

    // Visible world extent after the aspect fit, which is wider than the
    // requested window on one axis. The grid has to cover that, not the window
    // — plus however far the view has been panned, or the grid stops at the
    // edge of where the automatic framing would have been and the panned-to
    // area is left bare.
    final halfW = size.width / 2 / scale + pan.dx.abs() / scale;
    final halfH = size.height / 2 / scale + pan.dy.abs() / scale;

    _paintGrid(canvas, size, toScreen,
        left: centreX - halfW,
        right: centreX + halfW,
        bottom: centreY - halfH,
        top: centreY + halfH);

    // Under the estimate, so that where they agree the estimate is what you see
    // and where they disagree the truth shows out from behind it.
    _paintTruth(canvas, toScreen);
    _paintTrail(canvas, toScreen);
    _paintMarks(canvas, toScreen);
    _paintHead(canvas, toScreen, scale);
    _paintArrowLegend(canvas);
    _paintScaleBar(canvas, size, scale, math.max(halfW * 2, halfH * 2));

    if (points.isEmpty && marks.isEmpty && truthPoints.isEmpty) {
      _label(
        canvas,
        'walk a few steps — the line follows the estimate',
        Offset(size.width / 2, size.height - 26),
        color: scheme.onSurface.withValues(alpha: 0.5),
        centred: true,
      );
    }
  }

  void _paintGrid(
    Canvas canvas,
    Size size,
    Offset Function(Vec2) toScreen, {
    required double left,
    required double right,
    required double bottom,
    required double top,
  }) {
    var step = _niceStep(math.max(right - left, top - bottom) / 4);
    // Cheap insurance against a degenerate window asking for ten thousand lines.
    while ((right - left) / step > 40 || (top - bottom) / step > 40) {
      step *= 2;
    }

    final grid = Paint()
      ..color = scheme.onSurface.withValues(alpha: 0.07)
      ..strokeWidth = 1;
    final axis = Paint()
      ..color = scheme.onSurface.withValues(alpha: 0.20)
      ..strokeWidth = 1;

    for (var x = (left / step).ceil() * step; x <= right; x += step) {
      final sx = toScreen(Vec2(x, bottom)).dx;
      canvas.drawLine(
          Offset(sx, 0), Offset(sx, size.height), x == 0 ? axis : grid);
    }
    for (var y = (bottom / step).ceil() * step; y <= top; y += step) {
      final sy = toScreen(Vec2(left, y)).dy;
      canvas.drawLine(
          Offset(0, sy), Offset(size.width, sy), y == 0 ? axis : grid);
    }

    // North is up by construction, and saying so is what stops the view being
    // mistaken for a phone-relative radar.
    _label(canvas, 'N ↑  ${_metres(step)} grid', const Offset(8, 8),
        color: scheme.onSurface.withValues(alpha: 0.45));
  }

  void _paintTrail(Canvas canvas, Offset Function(Vec2) toScreen) {
    if (points.isEmpty) return;

    final travelled = Path();
    final stationary = Path();
    final tail = Path();
    final tailFrom = now - _tail.inMicroseconds;

    bool? lastDisplacing;
    var tailStarted = false;

    for (var i = 1; i < points.length; i++) {
      final a = toScreen(points[i - 1].position);
      final b = toScreen(points[i].position);
      final displacing = points[i].displacing;

      final path = displacing ? travelled : stationary;
      if (lastDisplacing != displacing) path.moveTo(a.dx, a.dy);
      path.lineTo(b.dx, b.dy);
      lastDisplacing = displacing;

      if (points[i].t >= tailFrom) {
        if (!tailStarted) {
          tail.moveTo(a.dx, a.dy);
          tailStarted = true;
        }
        tail.lineTo(b.dx, b.dy);
      }
    }

    // The live segment: from the last decimated point to where the estimator is
    // this instant, so the head of the line moves between trail samples.
    final head = toScreen(position);
    final lastPoint = toScreen(points.last.position);
    if (!tailStarted) tail.moveTo(lastPoint.dx, lastPoint.dy);
    tail.lineTo(head.dx, head.dy);

    Paint stroke(double width, Color color) => Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = width
      ..color = color;

    canvas.drawPath(
        travelled, stroke(2.5, scheme.primary.withValues(alpha: 0.45)));
    // Footfalls that went nowhere. Drawn apart from the walk because a knot of
    // this colour is displacement leaking out of dancing, and that is a
    // different bug from a heading that drifted.
    canvas.drawPath(
        stationary, stroke(2.5, colors.seriesPeer.withValues(alpha: 0.55)));
    canvas.drawPath(tail, stroke(3.0, scheme.primary));

    // Where the session began, which is the anchor every metre of drift is
    // measured from.
    canvas.drawCircle(
      toScreen(points.first.position),
      4,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = scheme.onSurface.withValues(alpha: 0.55),
    );
  }

  /// The GNSS track, as a broad soft band behind the estimate.
  ///
  /// Deliberately not drawn as a crisp line. Every point on it carries several
  /// metres of its own error, and a hairline would invite reading a two-metre
  /// separation as a two-metre mistake when it is within the noise of the
  /// reference. The band is drawn at roughly the width of that uncertainty, so
  /// the estimate staying inside it means "not distinguishable from correct".
  void _paintTruth(Canvas canvas, Offset Function(Vec2) toScreen) {
    if (truthPoints.length < 2) return;

    final path = Path()
      ..moveTo(toScreen(truthPoints.first).dx, toScreen(truthPoints.first).dy);
    for (var i = 1; i < truthPoints.length; i++) {
      final p = toScreen(truthPoints[i]);
      path.lineTo(p.dx, p.dy);
    }

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 7
        ..color = colors.seriesTruth.withValues(alpha: 0.22),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 1.5
        ..color = colors.seriesTruth.withValues(alpha: 0.75),
    );
  }

  void _paintMarks(Canvas canvas, Offset Function(Vec2) toScreen) {
    for (var i = 0; i < marks.length; i++) {
      final at = toScreen(marks[i]);
      canvas.drawCircle(at, 5, Paint()..color = colors.statusOk);
      canvas.drawCircle(
        at,
        5,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          // Fixed, not themed: this is a halo that has to separate the marker
          // from whatever is under it, and what is under it is the track.
          ..color = Colors.black.withValues(alpha: 0.55),
      );
      _label(canvas, '${i + 1}', at + const Offset(0, -20),
          color: colors.statusOk, centred: true, bold: true);
    }
  }

  void _paintHead(Canvas canvas, Offset Function(Vec2) toScreen, double scale) {
    final head = toScreen(position);

    // The error bar around the dot. Drawn first so the arrows sit on top of it.
    if (sigmaM.isFinite && sigmaM > 0.1) {
      final r = sigmaM * scale;
      canvas.drawCircle(head, r, Paint()..color = scheme.primary.withValues(alpha: 0.10));
      canvas.drawCircle(
        head,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = scheme.primary.withValues(alpha: 0.30),
      );
    }

    // Filled is whichever heading the line is actually being extended along;
    // outline is the other one, drawn only when there are two to compare. With
    // no [travelHeading] the device heading is what moved the estimate, so it
    // takes the filled arrow rather than implying a comparison nobody made.
    //
    // The two can now point *opposite* ways, which they could not before the
    // carry angle went directional — a phone carried facing backwards is a
    // 180-degree offset, and it is a real carriage rather than a fault. So the
    // travel arrow is drawn longer and the legend names both, because two bare
    // arrows at odds with each other are otherwise unreadable.
    final travel = travelHeading;
    if (travel == null) {
      _arrow(canvas, head, heading, 26, scheme.primary, filled: true);
    } else {
      _arrow(canvas, head, heading, 22,
          scheme.onSurface.withValues(alpha: 0.45), filled: false);
      _arrow(canvas, head, travel, 34, scheme.primary, filled: true);
    }

    canvas.drawCircle(head, 6.5, Paint()..color = scheme.primary);
    canvas.drawCircle(
      head,
      6.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = scheme.surface,
    );
  }

  /// Names the two arrows, but only while there are two.
  ///
  /// Worth the pixels because the pair is now genuinely ambiguous to read: once
  /// the carry angle covers the full circle the solid and outline arrows can sit
  /// at any angle to each other including dead opposite, and "which one is the
  /// way I am walking" stops being guessable from the picture. With one arrow
  /// there is nothing to confuse and the legend stays out of the way.
  void _paintArrowLegend(Canvas canvas) {
    if (travelHeading == null) return;

    const y = 26.0;
    _legendArrow(canvas, const Offset(12, y + 4), scheme.primary, filled: true);
    _label(canvas, 'walking', const Offset(28, y - 2),
        color: scheme.onSurface.withValues(alpha: 0.75));
    _legendArrow(canvas, const Offset(84, y + 4),
        scheme.onSurface.withValues(alpha: 0.45),
        filled: false);
    _label(canvas, 'phone points', const Offset(100, y - 2),
        color: scheme.onSurface.withValues(alpha: 0.45));
  }

  void _legendArrow(Canvas canvas, Offset at, Color color,
      {required bool filled}) {
    // Drawn pointing up, which is the direction the reader is already reading
    // the grid in, so the swatch says "arrow" and not "an arrow going that way".
    _arrow(canvas, at + const Offset(0, 5), 0, 11, color,
        filled: filled, headSize: 5.5);
  }

  void _arrow(Canvas canvas, Offset from, double bearing, double length,
      Color color, {required bool filled, double headSize = 9.0}) {
    // Bearings are clockwise from the frame's north, and north is up the screen.
    final dir = Offset(math.sin(bearing), -math.cos(bearing));
    final tip = from + dir * length;

    canvas.drawLine(
      from,
      tip,
      Paint()
        ..color = color
        ..strokeWidth = filled ? 2.5 : 1.5
        ..strokeCap = StrokeCap.round,
    );

    final left = _rotate(dir, 2.6) * headSize;
    final right = _rotate(dir, -2.6) * headSize;
    final headPath = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(tip.dx + left.dx, tip.dy + left.dy)
      ..lineTo(tip.dx + right.dx, tip.dy + right.dy)
      ..close();
    canvas.drawPath(
      headPath,
      Paint()
        ..color = color
        ..style = filled ? PaintingStyle.fill : PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  void _paintScaleBar(Canvas canvas, Size size, double scale, double span) {
    final metres = _niceStep(span / 4);
    final px = metres * scale;
    if (px < 12 || px > size.width - 24) return;

    final y = size.height - 16;
    final x0 = 12.0;
    final paint = Paint()
      ..color = scheme.onSurface.withValues(alpha: 0.55)
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.square;

    canvas.drawLine(Offset(x0, y), Offset(x0 + px, y), paint);
    canvas.drawLine(Offset(x0, y - 4), Offset(x0, y + 4), paint);
    canvas.drawLine(Offset(x0 + px, y - 4), Offset(x0 + px, y + 4), paint);
    _label(canvas, _metres(metres), Offset(x0, y - 20),
        color: scheme.onSurface.withValues(alpha: 0.55));
  }

  void _label(
    Canvas canvas,
    String text,
    Offset at, {
    required Color color,
    bool centred = false,
    bool bold = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(canvas, centred ? at - Offset(painter.width / 2, 0) : at);
  }

  static String _metres(double m) =>
      m >= 1 ? '${m.toStringAsFixed(0)} m' : '${(m * 100).toStringAsFixed(0)} cm';

  static Offset _rotate(Offset o, double radians) {
    final c = math.cos(radians);
    final s = math.sin(radians);
    return Offset(o.dx * c - o.dy * s, o.dx * s + o.dy * c);
  }

  /// Rounds up to the next 1, 2 or 5 times a power of ten, so grid lines land on
  /// numbers a person can count in their head while walking.
  static double _niceStep(double raw) {
    if (!raw.isFinite || raw <= 0) return 1;
    final decade = math.pow(10, (math.log(raw) / math.ln10).floor()).toDouble();
    final f = raw / decade;
    final multiple = f < 1.5
        ? 1.0
        : f < 3.5
            ? 2.0
            : f < 7.5
                ? 5.0
                : 10.0;
    return multiple * decade;
  }

  @override
  bool shouldRepaint(_TrackPainter old) =>
      // The trail list is mutated in place, so its length is what changes.
      old.points.length != points.length ||
      old.position != position ||
      old.heading != heading ||
      old.travelHeading != travelHeading ||
      old.sigmaM != sigmaM ||
      old.marks.length != marks.length ||
      old.truthPoints.length != truthPoints.length ||
      old.now != now ||
      old.follow != follow ||
      old.zoom != zoom ||
      old.pan != pan ||
      old.scheme != scheme ||
      old.colors != colors;
}
