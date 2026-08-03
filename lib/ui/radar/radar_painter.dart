import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'radar_readout.dart';

/// Draws the direction to the peer, and how sure of it we are.
///
/// Every decision about *whether* to draw something has already been made in
/// [RadarReadout], which is a plain value and can be asserted in a test. This
/// class only draws. Keeping the judgement out of the paint call is what stops
/// "do not point when the heading is bad" from being a rule that lives in a
/// canvas method nobody can check.
///
/// ## The cone is the honest part
///
/// The wedge is the covariance, not decoration. It widens as uncertainty grows
/// relative to distance — being 8 m out at 50 m is a narrow cone; the same 8 m
/// at 10 m covers most of the room. Past a third of a turn the arrow is
/// withdrawn entirely and only the wedge is left, because an arrow that keeps
/// pointing confidently while the estimate rots is the single fastest way to
/// lose a user for good.
class RadarPainter extends CustomPainter {
  final RadarReadout readout;

  final Color accent;
  final Color dim;

  const RadarPainter({
    required this.readout,
    required this.accent,
    required this.dim,
  });

  bool get stale => readout.stale;

  @override
  void paint(Canvas canvas, Size size) {
    final centre = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 8;

    _paintRings(canvas, centre, radius);

    final bearing = readout.relativeBearing;
    if (bearing == null) {
      _paintUnknown(canvas, centre, radius);
      return;
    }

    _paintCone(canvas, centre, radius, bearing);
    if (readout.pointing) _paintArrow(canvas, centre, radius, bearing);

    // The user, at the centre, always.
    canvas.drawCircle(
      centre,
      5,
      Paint()..color = stale ? dim : accent,
    );
  }

  void _paintRings(Canvas canvas, Offset centre, double radius) {
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = dim.withValues(alpha: 0.25);
    for (final fraction in const [0.33, 0.66, 1.0]) {
      canvas.drawCircle(centre, radius * fraction, ring);
    }
  }

  /// The wedge, drawn from the centre outward.
  void _paintCone(Canvas canvas, Offset centre, double radius, double bearing) {
    final half = math.min(readout.coneHalfAngle, math.pi);
    final colour = stale ? dim : accent;

    // Canvas angles run clockwise from +x; ours run clockwise from "up", which
    // is -y. Hence the quarter turn.
    final start = bearing - half - math.pi / 2;
    final sweep = 2 * half;

    final path = Path()
      ..moveTo(centre.dx, centre.dy)
      ..arcTo(
        Rect.fromCircle(center: centre, radius: radius),
        start,
        sweep,
        false,
      )
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..shader = RadialGradient(
          colors: [
            colour.withValues(alpha: 0.30),
            colour.withValues(alpha: 0.04),
          ],
        ).createShader(Rect.fromCircle(center: centre, radius: radius)),
    );
  }

  void _paintArrow(Canvas canvas, Offset centre, double radius, double bearing) {
    final colour = stale ? dim : accent;
    final tip = centre + _polar(bearing, radius * 0.78);
    final left = centre + _polar(bearing + 2.6, radius * 0.26);
    final right = centre + _polar(bearing - 2.6, radius * 0.26);

    canvas.drawPath(
      Path()
        ..moveTo(tip.dx, tip.dy)
        ..lineTo(left.dx, left.dy)
        ..lineTo(centre.dx, centre.dy)
        ..lineTo(right.dx, right.dy)
        ..close(),
      Paint()..color = colour,
    );
  }

  /// No direction to give: either nothing has been heard from the peer, or our
  /// own heading is not worth pointing with. A full faint ring rather than an
  /// arrow — the shape itself says "somewhere around here".
  void _paintUnknown(Canvas canvas, Offset centre, double radius) {
    canvas.drawCircle(
      centre,
      radius * 0.55,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = dim.withValues(alpha: 0.5),
    );
  }

  /// Bearing (clockwise from up) to a canvas offset.
  Offset _polar(double bearing, double r) =>
      Offset(r * math.sin(bearing), -r * math.cos(bearing));

  @override
  bool shouldRepaint(RadarPainter old) =>
      old.readout.relativeBearing != readout.relativeBearing ||
      old.readout.coneHalfAngle != readout.coneHalfAngle ||
      old.readout.stale != readout.stale ||
      old.readout.pointing != readout.pointing ||
      old.accent != accent ||
      old.dim != dim;
}
