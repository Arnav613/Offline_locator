import 'package:flutter/material.dart';

import '../text_styles.dart';
import '../theme.dart';
import '../tokens.dart';

/// A label on the left, a value on the right.
///
/// The debug surface is roughly four hundred of these. Previously each one was
/// an ad-hoc `Row` with its own text styles, which is why values in different
/// cards did not line up and why some were monospaced and some were not. Here
/// the value is always [AppTextStyles.numeric] unless it is genuinely prose,
/// which is the property that makes a column of them scannable.
class MetricRow extends StatelessWidget {
  final String label;
  final String value;

  /// Tints the value. For thresholds that have been crossed — a gap longer than
  /// the sensor should allow, a sigma past the point of usefulness.
  final Color? valueColor;

  /// A note under the label, in the muted colour. For units, provenance, or the
  /// short version of "this is why that number is wrong".
  final String? note;

  /// Shown at the far right — a [StatusDot], a sparkline, a chip.
  final Widget? trailing;

  /// Set false for values that are words rather than numbers, so they get the
  /// prose face instead of the monospaced one.
  final bool numeric;

  const MetricRow({
    super.key,
    required this.label,
    required this.value,
    this.valueColor,
    this.note,
    this.trailing,
    this.numeric = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
                if (note != null)
                  Text(
                    note!,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: context.mutedColor.withValues(alpha: 0.7),
                      letterSpacing: 0,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: Spacing.sm),
          Text(
            value,
            textAlign: TextAlign.right,
            style: (numeric
                    ? AppTextStyles.numeric
                    : theme.textTheme.bodyMedium!)
                .copyWith(color: valueColor ?? theme.colorScheme.onSurface),
          ),
          if (trailing != null) ...[
            const SizedBox(width: Spacing.xs),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// One number, big, with what it is underneath.
///
/// For the handful of values on a screen that deserve to be read at a glance
/// rather than looked up. Used sparingly — a grid of twelve stat tiles is a
/// grid of twelve things none of which are important.
class StatTile extends StatelessWidget {
  final String label;
  final String value;

  /// Rendered next to the value at a smaller size, on the same baseline.
  final String? unit;

  final IconData? icon;
  final Color? accent;

  /// Drawn under the value, full width. A [Sparkline] usually.
  final Widget? chart;

  const StatTile({
    super.key,
    required this.label,
    required this.value,
    this.unit,
    this.icon,
    this.accent,
    this.chart,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = this.accent ?? theme.colorScheme.onSurface;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            if (icon != null) ...[
              Icon(icon, size: 14, color: context.mutedColor),
              const SizedBox(width: Spacing.xxs + 1),
            ],
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
            ),
          ],
        ),
        const SizedBox(height: Spacing.xxs),
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Flexible(
              child: Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTextStyles.numericLarge.copyWith(color: accent),
              ),
            ),
            if (unit != null) ...[
              const SizedBox(width: Spacing.xxs),
              Text(
                unit!,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
            ],
          ],
        ),
        if (chart != null) ...[
          const SizedBox(height: Spacing.xs),
          SizedBox(height: 28, child: chart),
        ],
      ],
    );
  }
}

/// A number that moves to its new value instead of jumping.
///
/// Not a flourish. Two things happen when a readout jumps: the change is easy
/// to miss entirely, and when it is caught there is no way to tell a small
/// correction from a large one without remembering the previous value.
/// Interpolating makes the *size* of a change visible, which is most of what
/// someone watching a distance readout is actually reading.
///
/// The interpolation is display-only and never feeds anything — what is drawn
/// mid-transition is not a value the estimator ever produced, and nothing may
/// treat it as one.
class AnimatedNumber extends StatelessWidget {
  final double value;

  /// Formats the interpolated value. Given the tween's current position, not
  /// the target, so it must tolerate any number in between.
  final String Function(double) format;

  final TextStyle? style;
  final Duration duration;

  const AnimatedNumber({
    super.key,
    required this.value,
    required this.format,
    this.style,
    this.duration = Motion.moderate,
  });

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: value, end: value),
      duration: duration,
      curve: Motion.smooth,
      builder: (context, v, _) => Text(
        format(v),
        style: style ?? AppTextStyles.numeric,
      ),
    );
  }
}

/// Wraps a value in a brief highlight when it changes.
///
/// For counters that tick rarely — steps taken, packets received, rendezvous
/// count — where the change is the interesting part and the value itself is
/// not. A flash is legible in peripheral vision; a digit changing is not.
class FlashOnChange extends StatefulWidget {
  final Object? trigger;
  final Color color;
  final Widget child;

  const FlashOnChange({
    super.key,
    required this.trigger,
    required this.color,
    required this.child,
  });

  @override
  State<FlashOnChange> createState() => _FlashOnChangeState();
}

class _FlashOnChangeState extends State<FlashOnChange>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: Motion.slow,
  );

  @override
  void didUpdateWidget(FlashOnChange old) {
    super.didUpdateWidget(old);
    if (old.trigger != widget.trigger) _c.forward(from: 0);
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (context, child) {
        final t = 1 - _c.value;
        return DecoratedBox(
          decoration: BoxDecoration(
            color: widget.color.withValues(alpha: 0.22 * t),
            borderRadius: BorderRadius.circular(Radii.xs),
          ),
          child: child,
        );
      },
      child: widget.child,
    );
  }
}
