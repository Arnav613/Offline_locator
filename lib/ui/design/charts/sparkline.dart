import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../palette.dart';
import '../tokens.dart';
import 'series.dart';

/// A line, no axes, no labels — the shape of a signal and nothing else.
///
/// Sits inline in a [MetricRow] or a [StatTile]. The value beside it says where
/// the signal is now; this says where it has been, which is the question a
/// single number can never answer and the reason the old debug screen required
/// you to sit and watch it.
class Sparkline extends StatelessWidget {
  final TimeSeries series;
  final Color? color;

  /// Only the last this-many seconds. Null draws everything held.
  final double? windowSeconds;

  /// Fills under the line. Reads better for magnitudes (rate, step count) than
  /// for signed quantities, where the fill implies a baseline at the bottom of
  /// the chart rather than at zero.
  final bool filled;

  /// Marks the newest point with a dot, so a stalled series is visibly stalled
  /// rather than looking like a line that happens to end.
  final bool showLast;

  const Sparkline({
    super.key,
    required this.series,
    this.color,
    this.windowSeconds,
    this.filled = false,
    this.showLast = true,
  });

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      size: Size.infinite,
      painter: _SparklinePainter(
        series: series,
        color: color ?? context.appColors.seriesEstimate,
        windowSeconds: windowSeconds,
        filled: filled,
        showLast: showLast,
        // Read here rather than in paint(): a painter must not touch
        // BuildContext, and shouldRepaint has to be able to see a theme change
        // as a plain field difference.
        revision: series.length,
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  final TimeSeries series;
  final Color color;
  final double? windowSeconds;
  final bool filled;
  final bool showLast;
  final int revision;

  const _SparklinePainter({
    required this.series,
    required this.color,
    required this.windowSeconds,
    required this.filled,
    required this.showLast,
    required this.revision,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final pts = series.points;
    // One point is not a line. Drawing it as a dot would suggest a measurement
    // where there is only a first sample.
    if (pts.length < 2) return;

    final lastT = pts.last.t;
    final fromT =
        windowSeconds == null ? pts.first.t : lastT - windowSeconds!;
    final visible = pts.where((p) => p.t >= fromT).toList();
    if (visible.length < 2) return;

    final r = series.range(fromT: fromT);
    final spanT = math.max(lastT - visible.first.t, 1e-6);
    final spanV = math.max(r.max - r.min, 1e-9);

    Offset at(SeriesPoint p) => Offset(
          ((p.t - visible.first.t) / spanT) * size.width,
          size.height - ((p.value - r.min) / spanV) * size.height,
        );

    final path = Path()..moveTo(at(visible.first).dx, at(visible.first).dy);
    for (final p in visible.skip(1)) {
      final o = at(p);
      path.lineTo(o.dx, o.dy);
    }

    if (filled) {
      final fill = Path.from(path)
        ..lineTo(size.width, size.height)
        ..lineTo(0, size.height)
        ..close();
      canvas.drawPath(
        fill,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: 0.28), color.withValues(alpha: 0)],
          ).createShader(Offset.zero & size),
      );
    }

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = Strokes.thin
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = color,
    );

    if (showLast) {
      canvas.drawCircle(at(visible.last), 2.5, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_SparklinePainter old) =>
      old.revision != revision ||
      old.color != color ||
      old.windowSeconds != windowSeconds ||
      old.filled != filled ||
      old.showLast != showLast;
}
