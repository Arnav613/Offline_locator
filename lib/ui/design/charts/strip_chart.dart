import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../palette.dart';
import '../text_styles.dart';
import '../theme.dart';
import '../tokens.dart';
import 'series.dart';

/// One series and how to draw it.
class ChartSeries {
  final TimeSeries data;
  final Color color;

  /// Shades ±sigma around the line, where the points carry one.
  ///
  /// This is the thing that makes a fusion plot readable: a BLE range estimate
  /// without its band is a confident-looking line, and the band is the entire
  /// difference between "we know it is 12 m" and "it is somewhere between 4 and
  /// 20".
  final bool showBand;

  /// Draws faintly and behind. For a raw signal under its filtered version.
  final bool subdued;

  /// Steps between points instead of interpolating. Correct for quantities that
  /// genuinely hold a value until the next update — a packet count, a discrete
  /// mode — where a sloped line would imply intermediate values that never
  /// existed.
  final bool stepped;

  const ChartSeries({
    required this.data,
    required this.color,
    this.showBand = false,
    this.subdued = false,
    this.stepped = false,
  });
}

/// A scrolling time-series plot with a shared time axis.
///
/// The core of the rebuilt developer surface. Everything it draws was already
/// computed by the engine and already shown as a number; the change is that a
/// number tells you the present and a plot tells you the trajectory, and almost
/// every question worth asking about an estimator — is it converging, did that
/// correction help, is the drift linear — is a question about trajectory.
///
/// Time runs left to right, oldest to newest, and the window is fixed by
/// [windowSeconds] so the newest sample is always hard against the right edge.
/// That makes "now" a stable place to look instead of a moving target.
class StripChart extends StatelessWidget {
  final List<ChartSeries> series;

  /// Marked as vertical rules with a label. Corrections, dropouts, mode
  /// changes.
  final List<SeriesEvent> events;

  /// Width of the visible window, seconds.
  final double windowSeconds;

  final double height;

  /// Horizontal reference, if the signal has a meaningful zero or threshold.
  final double? referenceValue;
  final String? referenceLabel;

  /// Pins the vertical axis instead of letting it follow the data.
  ///
  /// Worth doing for signals with a known physical range — RSSI, a heading —
  /// because an auto-scaling axis makes noise around a stable value look like
  /// violent swings.
  final double? minY;
  final double? maxY;

  /// Seconds since session start for the right-hand edge. Passing this rather
  /// than reading a clock keeps the widget replayable: the same recording
  /// produces the same picture.
  final double now;

  /// Draws a scrub line and reports the time under the finger.
  final double? scrubT;
  final ValueChanged<double?>? onScrub;

  const StripChart({
    super.key,
    required this.series,
    required this.now,
    this.events = const [],
    this.windowSeconds = 120,
    this.height = 140,
    this.referenceValue,
    this.referenceLabel,
    this.minY,
    this.maxY,
    this.scrubT,
    this.onScrub,
  });

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final painter = _StripChartPainter(
      series: series,
      events: events,
      windowSeconds: windowSeconds,
      referenceValue: referenceValue,
      referenceLabel: referenceLabel,
      minY: minY,
      maxY: maxY,
      now: now,
      scrubT: scrubT,
      grid: colors.chartGrid,
      axis: colors.chartAxis,
      muted: context.mutedColor,
      eventColor: colors.seriesEvent,
      bandColor: colors.seriesBand,
      revision: series.fold(0, (a, s) => a + s.data.length),
    );

    final chart = ClipRRect(
      borderRadius: BorderRadius.circular(Radii.xs),
      child: Container(
        height: height,
        color: colors.chartSurface,
        child: CustomPaint(size: Size.infinite, painter: painter),
      ),
    );

    if (onScrub == null) return chart;

    // Scrubbing is horizontal-drag only so the chart can live inside a vertical
    // scroll view without fighting it for the gesture.
    return LayoutBuilder(
      builder: (context, constraints) {
        double toT(Offset local) {
          final f = (local.dx / constraints.maxWidth).clamp(0.0, 1.0);
          return now - windowSeconds * (1 - f);
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (d) => onScrub!(toT(d.localPosition)),
          onHorizontalDragUpdate: (d) => onScrub!(toT(d.localPosition)),
          onHorizontalDragEnd: (_) => onScrub!(null),
          onHorizontalDragCancel: () => onScrub!(null),
          onTapDown: (d) => onScrub!(toT(d.localPosition)),
          onTapUp: (_) => onScrub!(null),
          child: chart,
        );
      },
    );
  }
}

class _StripChartPainter extends CustomPainter {
  final List<ChartSeries> series;
  final List<SeriesEvent> events;
  final double windowSeconds;
  final double? referenceValue;
  final String? referenceLabel;
  final double? minY;
  final double? maxY;
  final double now;
  final double? scrubT;
  final Color grid;
  final Color axis;
  final Color muted;
  final Color eventColor;
  final Color bandColor;
  final int revision;

  const _StripChartPainter({
    required this.series,
    required this.events,
    required this.windowSeconds,
    required this.referenceValue,
    required this.referenceLabel,
    required this.minY,
    required this.maxY,
    required this.now,
    required this.scrubT,
    required this.grid,
    required this.axis,
    required this.muted,
    required this.eventColor,
    required this.bandColor,
    required this.revision,
  });

  /// Room on the right for the value labels, so the newest point is never
  /// drawn under its own number.
  static const double _labelGutter = 46;

  @override
  void paint(Canvas canvas, Size size) {
    final plotWidth = size.width - _labelGutter;
    if (plotWidth <= 0) return;

    final fromT = now - windowSeconds;
    final bounds = _bounds(fromT);
    final spanV = math.max(bounds.max - bounds.min, 1e-9);

    double x(double t) => ((t - fromT) / windowSeconds) * plotWidth;
    double y(double v) =>
        size.height - ((v - bounds.min) / spanV) * size.height;

    _paintGrid(canvas, size, plotWidth, bounds, y);
    _paintReference(canvas, size, plotWidth, y);
    _paintEvents(canvas, size, plotWidth, x, fromT);

    // Subdued first so the primary series lands on top of it.
    for (final s in series.where((s) => s.subdued)) {
      _paintSeries(canvas, size, plotWidth, s, x, y, fromT);
    }
    for (final s in series.where((s) => !s.subdued)) {
      _paintSeries(canvas, size, plotWidth, s, x, y, fromT);
    }

    _paintLatestLabels(canvas, size, plotWidth, y);
    if (scrubT != null) _paintScrub(canvas, size, plotWidth, x, y, fromT);
  }

  ({double min, double max}) _bounds(double fromT) {
    if (minY != null && maxY != null) return (min: minY!, max: maxY!);
    double lo = double.infinity;
    double hi = double.negativeInfinity;
    for (final s in series) {
      final r = s.data.range(fromT: fromT);
      lo = math.min(lo, r.min);
      hi = math.max(hi, r.max);
    }
    if (referenceValue != null) {
      lo = math.min(lo, referenceValue!);
      hi = math.max(hi, referenceValue!);
    }
    if (lo == double.infinity) return (min: minY ?? 0, max: maxY ?? 1);
    return (min: minY ?? lo, max: maxY ?? hi);
  }

  void _paintGrid(
    Canvas canvas,
    Size size,
    double plotWidth,
    ({double min, double max}) bounds,
    double Function(double) y,
  ) {
    final paint = Paint()
      ..color = grid
      ..strokeWidth = Strokes.hairline;

    // Four horizontal divisions. Enough to judge a slope against, few enough
    // that the grid stays behind the data rather than competing with it.
    for (var i = 0; i <= 4; i++) {
      final v = bounds.min + (bounds.max - bounds.min) * (i / 4);
      final yy = y(v);
      canvas.drawLine(Offset(0, yy), Offset(plotWidth, yy), paint);
      if (i == 0 || i == 4) {
        _label(canvas, _fmt(v), Offset(plotWidth + 4, yy - 6), muted,
            AppTextStyles.numericSmall);
      }
    }

    // Vertical rules every 30 s, labelled in "seconds ago" — the useful frame
    // when watching live is always relative to now.
    const step = 30.0;
    for (var back = step; back <= windowSeconds; back += step) {
      final xx = plotWidth * (1 - back / windowSeconds);
      canvas.drawLine(Offset(xx, 0), Offset(xx, size.height), paint);
    }
  }

  void _paintReference(
    Canvas canvas,
    Size size,
    double plotWidth,
    double Function(double) y,
  ) {
    if (referenceValue == null) return;
    final yy = y(referenceValue!);
    if (yy.isNaN || yy < 0 || yy > size.height) return;

    // Dashed, so it never reads as another data series.
    final paint = Paint()
      ..color = axis.withValues(alpha: 0.55)
      ..strokeWidth = Strokes.hairline;
    for (double dx = 0; dx < plotWidth; dx += 8) {
      canvas.drawLine(Offset(dx, yy), Offset(math.min(dx + 4, plotWidth), yy),
          paint);
    }
    if (referenceLabel != null) {
      _label(canvas, referenceLabel!, Offset(2, yy - 14), axis,
          AppTextStyles.numericSmall);
    }
  }

  void _paintEvents(
    Canvas canvas,
    Size size,
    double plotWidth,
    double Function(double) x,
    double fromT,
  ) {
    for (final e in events) {
      if (e.endT != null && e.endT! < fromT) continue;
      if (e.t > now) continue;

      if (e.isSpan) {
        final left = math.max(x(e.t), 0.0);
        final right = math.min(x(e.endT!), plotWidth);
        if (right <= left) continue;
        canvas.drawRect(
          Rect.fromLTRB(left, 0, right, size.height),
          Paint()..color = eventColor.withValues(alpha: 0.10),
        );
        continue;
      }

      if (e.t < fromT) continue;
      final xx = x(e.t);
      canvas.drawLine(
        Offset(xx, 0),
        Offset(xx, size.height),
        Paint()
          ..color = eventColor.withValues(alpha: 0.6)
          ..strokeWidth = Strokes.hairline,
      );
      _label(canvas, e.label, Offset(xx + 3, 2), eventColor,
          AppTextStyles.numericSmall);
    }
  }

  void _paintSeries(
    Canvas canvas,
    Size size,
    double plotWidth,
    ChartSeries s,
    double Function(double) x,
    double Function(double) y,
    double fromT,
  ) {
    final pts = s.data.points.where((p) => p.t >= fromT).toList();
    if (pts.length < 2) return;

    final alpha = s.subdued ? 0.45 : 1.0;

    if (s.showBand) {
      final upper = Path();
      final lower = <Offset>[];
      var started = false;
      for (final p in pts) {
        final sig = p.sigma ?? 0;
        final o = Offset(x(p.t), y(p.value + sig));
        if (!started) {
          upper.moveTo(o.dx, o.dy);
          started = true;
        } else {
          upper.lineTo(o.dx, o.dy);
        }
        lower.add(Offset(x(p.t), y(p.value - sig)));
      }
      for (final o in lower.reversed) {
        upper.lineTo(o.dx, o.dy);
      }
      upper.close();
      canvas.drawPath(
        upper,
        Paint()..color = s.color.withValues(alpha: 0.16 * alpha),
      );
    }

    final path = Path();
    var prev = Offset(x(pts.first.t), y(pts.first.value));
    path.moveTo(prev.dx, prev.dy);
    for (final p in pts.skip(1)) {
      final o = Offset(x(p.t), y(p.value));
      if (s.stepped) {
        path.lineTo(o.dx, prev.dy);
      }
      path.lineTo(o.dx, o.dy);
      prev = o;
    }

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = s.subdued ? Strokes.hairline : Strokes.regular
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = s.color.withValues(alpha: alpha),
    );

    if (!s.subdued) {
      canvas.drawCircle(prev, 3, Paint()..color = s.color);
    }
  }

  /// The newest value of each series, in the right-hand gutter, in its own
  /// colour. Saves reading a legend to work out which line is which.
  void _paintLatestLabels(
    Canvas canvas,
    Size size,
    double plotWidth,
    double Function(double) y,
  ) {
    final placed = <double>[];
    for (final s in series) {
      final last = s.data.latest;
      if (last == null || s.subdued) continue;
      var yy = y(last.value) - 6;
      // Nudge apart rather than overlapping when two series converge.
      while (placed.any((p) => (p - yy).abs() < 12)) {
        yy += 12;
      }
      yy = yy.clamp(0.0, size.height - 12);
      placed.add(yy);
      _label(canvas, _fmt(last.value), Offset(plotWidth + 4, yy), s.color,
          AppTextStyles.numericSmall);
    }
  }

  void _paintScrub(
    Canvas canvas,
    Size size,
    double plotWidth,
    double Function(double) x,
    double Function(double) y,
    double fromT,
  ) {
    final t = scrubT!.clamp(fromT, now);
    final xx = x(t);
    canvas.drawLine(
      Offset(xx, 0),
      Offset(xx, size.height),
      Paint()
        ..color = axis
        ..strokeWidth = Strokes.thin,
    );
    for (final s in series) {
      final p = _nearest(s.data, t);
      if (p == null) continue;
      canvas.drawCircle(
        Offset(xx, y(p.value)),
        4,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = Strokes.thin
          ..color = s.color,
      );
    }
  }

  static SeriesPoint? _nearest(TimeSeries s, double t) {
    SeriesPoint? best;
    var bestD = double.infinity;
    for (final p in s.points) {
      final d = (p.t - t).abs();
      if (d < bestD) {
        bestD = d;
        best = p;
      }
    }
    return best;
  }

  /// Enough digits to distinguish adjacent values, no more. A chart axis
  /// reading 12.4837 is an axis nobody reads.
  static String _fmt(double v) {
    final a = v.abs();
    if (a >= 1000) return v.toStringAsFixed(0);
    if (a >= 100) return v.toStringAsFixed(0);
    if (a >= 10) return v.toStringAsFixed(1);
    return v.toStringAsFixed(2);
  }

  void _label(
      Canvas canvas, String text, Offset at, Color color, TextStyle style) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style.copyWith(color: color)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, at);
  }

  @override
  bool shouldRepaint(_StripChartPainter old) =>
      old.revision != revision ||
      old.now != now ||
      old.scrubT != scrubT ||
      old.events.length != events.length ||
      old.windowSeconds != windowSeconds ||
      old.grid != grid;
}

/// The name of each series, in its colour.
///
/// Separate from the chart so it can be laid out with the card's title rather
/// than eating plot height, which on a 140 px chart is a large fraction of it.
class ChartLegend extends StatelessWidget {
  final List<ChartSeries> series;

  const ChartLegend({super.key, required this.series});

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: Spacing.sm,
      runSpacing: Spacing.xxs,
      children: [
        for (final s in series)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 2.5,
                decoration: BoxDecoration(
                  color: s.color.withValues(alpha: s.subdued ? 0.5 : 1),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: Spacing.xxs),
              Text(
                s.data.unit.isEmpty
                    ? s.data.name
                    : '${s.data.name} (${s.data.unit})',
                style: Theme.of(context)
                    .textTheme
                    .labelSmall
                    ?.copyWith(color: context.mutedColor, letterSpacing: 0),
              ),
            ],
          ),
      ],
    );
  }
}
