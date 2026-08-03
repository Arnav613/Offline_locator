import 'package:flutter/material.dart';

import '../../../core/model.dart';
import '../palette.dart';
import '../text_styles.dart';
import '../theme.dart';
import '../tokens.dart';

/// How healthy something is.
///
/// Four values rather than three: "this device does not have a barometer" is
/// not a fault and must not be drawn in the same colour as "the barometer
/// stopped responding". Conflating those two is how a debug screen teaches you
/// to ignore red.
enum HealthStatus {
  ok,
  degraded,
  dead,

  /// Not present on this hardware. Nothing is wrong.
  unsupported,

  /// Not known yet — starting up, or waiting for a first sample.
  unknown,
}

/// The glyph for a [HealthStatus].
///
/// Exists so that status is never carried by colour alone. See the note in
/// [AppColors] about why.
IconData statusIcon(HealthStatus status) => switch (status) {
      HealthStatus.ok => Icons.check_circle,
      HealthStatus.degraded => Icons.error,
      HealthStatus.dead => Icons.cancel,
      HealthStatus.unsupported => Icons.remove_circle_outline,
      HealthStatus.unknown => Icons.hourglass_empty,
    };

extension HealthStatusColor on HealthStatus {
  Color resolve(BuildContext context) {
    final colors = context.appColors;
    return switch (this) {
      HealthStatus.ok => colors.statusOk,
      HealthStatus.degraded => colors.statusDegraded,
      HealthStatus.dead => colors.statusDead,
      HealthStatus.unsupported => colors.statusUnsupported,
      HealthStatus.unknown => context.mutedColor,
    };
  }
}

/// A small coloured dot, optionally pulsing.
///
/// The pulse is reserved for states that are actively changing — scanning,
/// connecting, ranging. A dot that pulses when nothing is happening is a lie
/// the eye believes instantly, so [pulsing] should be driven by real activity
/// and never left on as decoration.
class StatusDot extends StatelessWidget {
  final HealthStatus status;
  final bool pulsing;
  final double size;

  const StatusDot({
    super.key,
    required this.status,
    this.pulsing = false,
    this.size = 10,
  });

  @override
  Widget build(BuildContext context) {
    final colour = status.resolve(context);
    final dot = Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: colour,
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(color: colour.withValues(alpha: 0.5), blurRadius: size * 0.8),
        ],
      ),
    );
    if (!pulsing) return dot;
    return _Pulse(colour: colour, size: size, child: dot);
  }
}

class _Pulse extends StatefulWidget {
  final Color colour;
  final double size;
  final Widget child;

  const _Pulse({required this.colour, required this.size, required this.child});

  @override
  State<_Pulse> createState() => _PulseState();
}

class _PulseState extends State<_Pulse> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1600),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size * 2.4,
      height: widget.size * 2.4,
      child: Stack(
        alignment: Alignment.center,
        children: [
          AnimatedBuilder(
            animation: _c,
            builder: (context, _) {
              final t = _c.value;
              return Container(
                width: widget.size * (1 + t * 1.4),
                height: widget.size * (1 + t * 1.4),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: widget.colour.withValues(alpha: (1 - t) * 0.55),
                  ),
                ),
              );
            },
          ),
          widget.child,
        ],
      ),
    );
  }
}

/// A dot, a label, and an optional detail line.
///
/// The readiness rows on the hub and the sensor rows on the debug screen are
/// the same shape, and drawing them with the same widget is what makes
/// "something is wrong" mean the same thing on both.
class StatusRow extends StatelessWidget {
  final HealthStatus status;
  final String label;
  final String? detail;

  /// Pulses the dot. For rows describing something actively in progress —
  /// scanning, connecting. See the warning on [StatusDot.pulsing]: it must be
  /// driven by real activity, never left on.
  final bool pulsing;

  /// The one thing that fixes this row, if there is one.
  final Widget? trailing;

  final VoidCallback? onTap;

  const StatusRow({
    super.key,
    required this.status,
    required this.label,
    this.detail,
    this.pulsing = false,
    this.trailing,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: StatusDot(status: status, pulsing: pulsing),
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: theme.textTheme.bodyMedium),
                if (detail != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      detail!,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: context.mutedColor),
                    ),
                  ),
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: Spacing.xs),
            trailing!,
          ],
        ],
      ),
    );

    if (onTap == null) return row;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(Radii.xs),
      child: row,
    );
  }
}

/// Names the active tier honestly, including when it is bad. The moment users
/// catch the app displaying confident nonsense, they stop believing the arrow.
///
/// Shared between the radar and the developer screens deliberately: the tier
/// shown to a user at 2am and the tier printed on a debug readout have to be
/// the same words, or a bug report and the code stop describing the same thing.
/// The words themselves now live in [tierLabel] so that timeline lanes and log
/// output can use them without depending on this widget.
///
/// The colour comes from [AppColors] rather than from `Colors.greenAccent` and
/// friends, which is what makes this chip legible in light mode; the icon is
/// there so the five states are still distinguishable without colour at all.
class TierChip extends StatelessWidget {
  final RangingTier tier;

  /// Drops the icon, for places too tight to carry it. The label still
  /// distinguishes the states, so this stays accessible.
  final bool compact;

  const TierChip({super.key, required this.tier, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final color = context.appColors.forTier(tier);
    return AnimatedContainer(
      duration: Motion.quick,
      curve: Motion.standard,
      padding: EdgeInsets.symmetric(
        horizontal: compact ? Spacing.xs : Spacing.sm,
        vertical: Spacing.xxs,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: Radii.pillRadius,
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!compact) ...[
            Icon(tierIcon(tier), size: 12, color: color),
            const SizedBox(width: Spacing.xxs + 1),
          ],
          Text(
            tierLabel(tier),
            style: AppTextStyles.overline.copyWith(color: color),
          ),
        ],
      ),
    );
  }
}

/// One-sigma uncertainty, drawn as a bar with a legible scale.
///
/// A sigma in metres is a number most people cannot place. The bar gives it a
/// position on a scale whose ends mean something concrete — the left end is
/// "you will see them once you turn around", the right is "somewhere in this
/// building" — and the sentence underneath says which.
class ConfidenceBar extends StatelessWidget {
  final double sigmaM;

  /// The right-hand end of the scale, metres. Past this the bar is simply full;
  /// distinguishing 40 m of error from 60 m serves nobody.
  final double maxM;

  final bool showLabel;

  const ConfidenceBar({
    super.key,
    required this.sigmaM,
    this.maxM = 30,
    this.showLabel = true,
  });

  /// The sentence for a given sigma. Plain language, and about the room rather
  /// than about the filter.
  static String describe(double sigmaM) {
    if (sigmaM <= 2) return 'Close enough to walk straight to them.';
    if (sigmaM <= 5) return 'You should spot them once you are pointed right.';
    if (sigmaM <= 15) return 'The right area, not the right person yet.';
    return 'Only a rough idea. Meeting up resets it.';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colour = context.appColors.forSigma(sigmaM);
    // Inverted: a full bar is *good*. A bar that fills as things get worse
    // reads as a loading indicator, which is the opposite of the message.
    final fraction = (1 - (sigmaM / maxM)).clamp(0.04, 1.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipRRect(
          borderRadius: Radii.pillRadius,
          child: Stack(
            children: [
              Container(
                height: 8,
                color: theme.colorScheme.surfaceContainerHighest,
              ),
              LayoutBuilder(
                builder: (context, constraints) => AnimatedContainer(
                  duration: Motion.moderate,
                  curve: Motion.smooth,
                  height: 8,
                  width: constraints.maxWidth * fraction,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [colour.withValues(alpha: 0.55), colour],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        if (showLabel) ...[
          const SizedBox(height: Spacing.xs),
          Row(
            children: [
              Text(
                '±${sigmaM.round()} m',
                style: AppTextStyles.numericSmall.copyWith(color: colour),
              ),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  describe(sigmaM),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}
