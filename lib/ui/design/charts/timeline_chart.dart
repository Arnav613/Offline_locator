import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../palette.dart';
import '../text_styles.dart';
import '../theme.dart';
import '../tokens.dart';
import 'series.dart';

/// A stretch of time during which one lane held one state.
///
/// Generic on purpose: the tier lane, the link lane and the motion lane are all
/// enums with a colour and a name, and the timeline does not need to know which
/// enum it is drawing. The mapping from enum to colour is the caller's, which
/// keeps [AppColors] the single authority on what green means.
class TimelineBand {
  final double startT;
  final double endT;
  final Color color;
  final String label;

  const TimelineBand({
    required this.startT,
    required this.endT,
    required this.color,
    required this.label,
  });

  /// Builds bands from a [SpanRecorder]'s output.
  ///
  /// [now] closes the still-open final span. Passing it rather than reading a
  /// clock is what lets a replayed recording draw the same timeline it drew
  /// live.
  static List<TimelineBand> fromSpans<T>(
    List<StateSpan<T>> spans, {
    required double now,
    required Color Function(T) color,
    required String Function(T) label,
  }) {
    return [
      for (final s in spans)
        TimelineBand(
          startT: s.startT,
          endT: s.endOr(now),
          color: color(s.value),
          label: label(s.value),
        ),
    ];
  }
}

/// One horizontal row of the timeline.
class TimelineLane {
  final String name;

  /// Continuous state. Gaps between bands are drawn as "nothing known", which
  /// is itself information.
  final List<TimelineBand> bands;

  /// Instants and windows drawn over the bands — user actions, fusion updates,
  /// dropouts.
  final List<SeriesEvent> markers;

  /// Colour for [markers]. Defaults to the event colour.
  final Color? markerColor;

  const TimelineLane({
    required this.name,
    this.bands = const [],
    this.markers = const [],
    this.markerColor,
  });
}

/// The session, as a stack of swimlanes over one shared time axis.
///
/// This is the single largest gap the old developer surface had. Tier was a
/// chip that changed colour with no history whatsoever, so the most common
/// question in this system — *when* did it drop to STALE, and what else changed
/// at that moment — could only be answered by staring at the screen at the
/// right instant or by post-processing a `.olog` with a CLI.
///
/// Lanes share an axis with [StripChart], so a sigma that jumps and a tier that
/// falls line up vertically and the causality is visible rather than inferred.
class TimelineChart extends StatelessWidget {
  final List<TimelineLane> lanes;

  /// Left and right edges of the view, seconds since session start.
  final double startT;
  final double endT;

  /// Scrub position. Drawn as a full-height rule across every lane, which is
  /// the point: one moment, read across all of them at once.
  final double? scrubT;
  final ValueChanged<double?>? onScrub;

  /// Height of a single lane's band strip.
  final double laneHeight;

  /// Width reserved for lane names on the left.
  final double gutter;

  const TimelineChart({
    super.key,
    required this.lanes,
    required this.startT,
    required this.endT,
    this.scrubT,
    this.onScrub,
    this.laneHeight = 22,
    this.gutter = 74,
  });

  /// Total height including the labels and the axis strip at the bottom.
  double get _height => lanes.length * (laneHeight + Spacing.xs) + 22;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final theme = Theme.of(context);

    final chart = SizedBox(
      height: _height,
      child: CustomPaint(
        size: Size.infinite,
        painter: _TimelinePainter(
          lanes: lanes,
          startT: startT,
          endT: endT,
          scrubT: scrubT,
          laneHeight: laneHeight,
          gutter: gutter,
          grid: colors.chartGrid,
          axis: colors.chartAxis,
          muted: context.mutedColor,
          eventColor: colors.seriesEvent,
          emptyColor: theme.colorScheme.surfaceContainerHigh,
          labelStyle: theme.textTheme.labelSmall!
              .copyWith(color: context.mutedColor, letterSpacing: 0),
        ),
      ),
    );

    final framed = ClipRRect(
      borderRadius: BorderRadius.circular(Radii.xs),
      child: Container(
        color: colors.chartSurface,
        padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
        child: chart,
      ),
    );

    if (onScrub == null) return framed;

    return LayoutBuilder(
      builder: (context, constraints) {
        final plotWidth = math.max(constraints.maxWidth - gutter, 1.0);
        double toT(Offset local) {
          final f = ((local.dx - gutter) / plotWidth).clamp(0.0, 1.0);
          return startT + (endT - startT) * f;
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => onScrub!(toT(d.localPosition)),
          onHorizontalDragStart: (d) => onScrub!(toT(d.localPosition)),
          onHorizontalDragUpdate: (d) => onScrub!(toT(d.localPosition)),
          // Note: no clear-on-release, unlike StripChart. A timeline scrub
          // selects a moment whose full state is shown below the chart, and
          // that selection has to survive lifting your finger to read it.
          child: framed,
        );
      },
    );
  }
}

class _TimelinePainter extends CustomPainter {
  final List<TimelineLane> lanes;
  final double startT;
  final double endT;
  final double? scrubT;
  final double laneHeight;
  final double gutter;
  final Color grid;
  final Color axis;
  final Color muted;
  final Color eventColor;
  final Color emptyColor;
  final TextStyle labelStyle;

  const _TimelinePainter({
    required this.lanes,
    required this.startT,
    required this.endT,
    required this.scrubT,
    required this.laneHeight,
    required this.gutter,
    required this.grid,
    required this.axis,
    required this.muted,
    required this.eventColor,
    required this.emptyColor,
    required this.labelStyle,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final plotWidth = size.width - gutter;
    final span = math.max(endT - startT, 1e-6);
    if (plotWidth <= 0) return;

    double x(double t) =>
        gutter + ((t - startT) / span).clamp(0.0, 1.0) * plotWidth;

    _paintTimeGrid(canvas, size, plotWidth, x, span);

    var y = 0.0;
    for (final lane in lanes) {
      _paintLane(canvas, lane, y, plotWidth, x);
      y += laneHeight + Spacing.xs;
    }

    _paintAxisLabels(canvas, size, y, x, span);

    if (scrubT != null) {
      final xx = x(scrubT!);
      canvas.drawLine(
        Offset(xx, 0),
        Offset(xx, y),
        Paint()
          ..color = axis
          ..strokeWidth = Strokes.thin,
      );
      // A filled cap at the top makes the rule findable when it sits over a
      // band of similar lightness.
      canvas.drawCircle(Offset(xx, 0), 3, Paint()..color = axis);
    }
  }

  void _paintTimeGrid(
    Canvas canvas,
    Size size,
    double plotWidth,
    double Function(double) x,
    double span,
  ) {
    final step = _tickStep(span);
    final paint = Paint()
      ..color = grid
      ..strokeWidth = Strokes.hairline;
    for (var t = (startT / step).ceil() * step; t <= endT; t += step) {
      final xx = x(t);
      canvas.drawLine(Offset(xx, 0), Offset(xx, size.height - 16), paint);
    }
  }

  void _paintLane(
    Canvas canvas,
    TimelineLane lane,
    double y,
    double plotWidth,
    double Function(double) x,
  ) {
    final rect = RRect.fromRectAndRadius(
      Rect.fromLTWH(gutter, y, plotWidth, laneHeight),
      const Radius.circular(3),
    );

    // The empty track first. Where no band covers it, the gap shows through and
    // reads as "no data", which is distinct from — and just as important as —
    // any state the lane can be in.
    canvas.drawRRect(rect, Paint()..color = emptyColor.withValues(alpha: 0.5));

    canvas.save();
    canvas.clipRRect(rect);

    for (final b in lane.bands) {
      if (b.endT < startT || b.startT > endT) continue;
      final left = x(b.startT);
      final right = x(b.endT);
      if (right - left < 0.5) continue;
      canvas.drawRect(
        Rect.fromLTRB(left, y, right, y + laneHeight),
        Paint()..color = b.color.withValues(alpha: 0.75),
      );
      // Only label a band wide enough to hold the text; a truncated label is
      // worse than none, because it reads as a different state.
      if (right - left > 46) {
        _text(canvas, b.label, Offset(left + 4, y + laneHeight / 2 - 6),
            AppTextStyles.overline.copyWith(
              color: Colors.black.withValues(alpha: 0.75),
              fontSize: 9,
            ));
      }
    }

    final markerColour = lane.markerColor ?? eventColor;
    for (final m in lane.markers) {
      if (m.isSpan) {
        final left = x(m.t);
        final right = x(m.endT!);
        canvas.drawRect(
          Rect.fromLTRB(left, y, math.max(right, left + 1), y + laneHeight),
          Paint()..color = markerColour.withValues(alpha: 0.45),
        );
        continue;
      }
      if (m.t < startT || m.t > endT) continue;
      final xx = x(m.t);
      canvas.drawLine(
        Offset(xx, y),
        Offset(xx, y + laneHeight),
        Paint()
          ..color = markerColour
          ..strokeWidth = Strokes.thin,
      );
      canvas.drawCircle(
        Offset(xx, y + laneHeight / 2),
        3,
        Paint()..color = markerColour,
      );
    }

    canvas.restore();

    _text(canvas, lane.name, Offset(0, y + laneHeight / 2 - 7), labelStyle);
  }

  void _paintAxisLabels(
    Canvas canvas,
    Size size,
    double y,
    double Function(double) x,
    double span,
  ) {
    final step = _tickStep(span);
    for (var t = (startT / step).ceil() * step; t <= endT; t += step) {
      _text(canvas, _clock(t), Offset(x(t) + 2, y + 2),
          AppTextStyles.numericSmall.copyWith(color: muted));
    }
  }

  /// A tick interval that yields roughly six to twelve labels, snapped to
  /// values a human reads as round: 5 s, 30 s, 5 min, and so on.
  static double _tickStep(double span) {
    const candidates = <double>[5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600];
    for (final c in candidates) {
      if (span / c <= 12) return c;
    }
    return 3600;
  }

  /// mm:ss for short sessions, h:mm for long ones.
  static String _clock(double t) {
    final s = t.round();
    if (s < 3600) {
      return '${(s ~/ 60).toString().padLeft(2, '0')}:'
          '${(s % 60).toString().padLeft(2, '0')}';
    }
    return '${s ~/ 3600}:${((s % 3600) ~/ 60).toString().padLeft(2, '0')}';
  }

  void _text(Canvas canvas, String s, Offset at, TextStyle style) {
    final tp = TextPainter(
      text: TextSpan(text: s, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: gutter - 4);
    tp.paint(canvas, at);
  }

  @override
  bool shouldRepaint(_TimelinePainter old) =>
      old.startT != startT ||
      old.endT != endT ||
      old.scrubT != scrubT ||
      old.lanes != lanes ||
      old.grid != grid;
}
