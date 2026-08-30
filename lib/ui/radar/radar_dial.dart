import 'package:flutter/material.dart';

import '../../session/app_settings.dart';
import '../design/design.dart';
import 'radar_painter.dart';
import 'radar_readout.dart';

/// The dial, the distance, and the one line of honest text underneath.
///
/// Takes a [RadarReadout] and nothing else that knows about sessions, engines
/// or transports, which is what lets the comparison view mount five of these
/// against five different answers. Every judgement it renders — whether to draw
/// the arrow, what the caption says — was already made in the readout; nothing
/// on this widget decides anything.
class RadarDial extends StatelessWidget {
  final RadarReadout readout;
  final AppSettings settings;

  /// Sweep phase, 0..1.
  final double sweep;

  /// What tapping the dial does, or null to make it inert.
  ///
  /// Null on the comparison pages: the detail sheet explains the *fused*
  /// estimate, and offering it from a page showing one source in isolation
  /// would answer a question the user did not ask.
  final VoidCallback? onTap;

  /// Whether to show the "Why this estimate?" button under the caption.
  final bool showDetailAction;

  /// Everybody else in the group. Empty in a pairwise session, which is why
  /// nothing about the single-friend dial changes.
  final List<RadarDot> others;

  const RadarDial({
    super.key,
    required this.readout,
    required this.settings,
    required this.sweep,
    this.onTap,
    this.showDetailAction = true,
    this.others = const [],
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;
    final tap = onTap;

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(Spacing.lg),
            child: AspectRatio(
              aspectRatio: 1,
              child: GestureDetector(
                onTap: tap,
                child: CustomPaint(
                  painter: RadarPainter(
                    readout: readout,
                    accent: theme.colorScheme.primary,
                    dim: context.mutedColor,
                    peer: colors.seriesPeer,
                    sweep: sweep,
                    // Twice the sweep rate: the arrival flare is the one moment
                    // the screen is allowed to be emphatic.
                    arrival: (sweep * 2) % 1.0,
                    labelStyle: AppTextStyles.numericSmall,
                    formatDistance: (m) =>
                        formatDistance(m, imperial: settings.useImperial),
                    others: others,
                  ),
                ),
              ),
            ),
          ),
        ),
        RadarDistance(readout: readout, settings: settings),
        const SizedBox(height: Spacing.xs),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Spacing.xl),
          child: Text(
            readout.caption,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: context.mutedColor,
            ),
          ),
        ),
        const SizedBox(height: Spacing.xs),
        // The way into the detail sheet, stated rather than left as a hidden
        // gesture on the dial. A pull-up panel nobody knows is there is a panel
        // that does not exist.
        if (showDetailAction && tap != null)
          TextButton.icon(
            onPressed: tap,
            icon: const Icon(Icons.expand_less, size: 18),
            label: const Text('Why this estimate?'),
          ),
      ],
    );
  }
}

/// The big number under the dial.
class RadarDistance extends StatelessWidget {
  final RadarReadout readout;
  final AppSettings settings;

  const RadarDistance({
    super.key,
    required this.readout,
    required this.settings,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final d = readout.distanceM;
    final colour =
        readout.stale ? context.mutedColor : theme.colorScheme.onSurface;

    if (d == null) {
      return Text(
        '—',
        style: AppTextStyles.heroNumeric.copyWith(color: context.mutedColor),
      );
    }
    if (readout.together) {
      // Not "0 m". The number is correct and reads as a failure — the one
      // moment the app has actually succeeded is the worst moment to show
      // someone a zero.
      return Text(
        'Together',
        style: theme.textTheme.displayMedium?.copyWith(
          color: theme.colorScheme.primary,
        ),
      );
    }

    // No decimals in metric. The honest resolution here is metres at best, and
    // a tenth of a metre on a number carrying ten metres of uncertainty is the
    // app inviting trust it has not earned. splitDistance holds that rule.
    //
    // When the separation is smaller than its own sigma the *bound* is shown
    // instead of the separation, because the separation is not what was
    // measured — see [RadarReadout.indistinct]. The sigma is the honest number
    // in that case and the distance is the middle of a range that includes
    // zero, so quoting the distance would be quoting the one figure the
    // measurement does not support.
    final parts = splitDistance(
      readout.indistinct ? readout.boundM : d,
      imperial: settings.useImperial,
    );
    if (readout.indistinct) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Text(
            'within',
            style: AppTextStyles.heroUnit.copyWith(color: context.mutedColor),
          ),
          const SizedBox(width: Spacing.xs),
          Text(
            parts.value,
            style: AppTextStyles.heroNumeric.copyWith(color: colour),
          ),
          const SizedBox(width: Spacing.xs),
          Text(
            parts.unit,
            style: AppTextStyles.heroUnit.copyWith(color: context.mutedColor),
          ),
        ],
      );
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          parts.value,
          style: AppTextStyles.heroNumeric.copyWith(color: colour),
        ),
        const SizedBox(width: Spacing.xs),
        Text(
          parts.unit,
          style: AppTextStyles.heroUnit.copyWith(color: context.mutedColor),
        ),
      ],
    );
  }
}
