import 'package:flutter/material.dart';

import '../../core/engine_state.dart';
import '../../core/fusion/source_selection.dart';
import '../../core/model.dart';
import '../../session/app_settings.dart';
import '../design/design.dart';
import 'radar_dial.dart';
import 'radar_readout.dart';

/// One page per source, plus the fused answer, side by side under a swipe.
///
/// ## Why this is worth a screen
///
/// The radar shows one number, chosen by `RelativeSolution.select` from whoever
/// stated the smallest sigma. That is the right answer to show and a terrible
/// one to learn from: it is impossible to tell from it whether Bluetooth is
/// carrying the distance, whether the satellites that lost were lying, or
/// whether dead reckoning has quietly gone twenty metres wrong. This puts each
/// source's own answer on its own page so the disagreement is visible.
///
/// ## What is deliberately *not* the same as the radar
///
///   * **No smoothing on pages 1-4.** The radar exponentially smooths bearing
///     and distance so the arrow does not twitch. Here the twitch is the
///     measurement: a source that jumps three metres between frames is telling
///     you something the smoothed version hides. The fused page keeps its
///     smoothing, because that page is the real screen and should look like it.
///   * **No cross-source vetoes.** See `Engine._sourceViews`. A panel that
///     blanks because a *different* sensor is working cannot show a
///     disagreement.
///   * **Steps means steps.** The steps page reads a shadow filter fed only
///     dead reckoning and the user's own anchors — not the filter on display,
///     which is corrected by Bluetooth and UWB and would be reporting them back
///     as though they were footsteps.
class SourcePager extends StatelessWidget {
  /// The snapshot every page is built from.
  final EngineState state;

  /// The fused readout, already smoothed by the radar screen.
  ///
  /// Passed in rather than rebuilt here so page 0 is *exactly* what the normal
  /// screen draws, down to the interpolation — otherwise the comparison would
  /// start with the fused page disagreeing with the fused page.
  final RadarReadout fusedReadout;

  final AppSettings settings;
  final String peerName;

  /// Sweep phase, 0..1, shared by every page.
  final double sweep;

  /// Opens the detail sheet. Offered on the fused page only.
  final VoidCallback? onDetails;

  const SourcePager({
    super.key,
    required this.state,
    required this.fusedReadout,
    required this.settings,
    required this.peerName,
    required this.sweep,
    this.onDetails,
  });

  /// Page order: the real answer first, then the sources behind it, best-known
  /// to least. Starting anywhere but the fused answer would make the diagnostic
  /// the default view of a screen whose job is to find someone.
  static const List<EstimateSource?> pages = [
    null, // fused
    EstimateSource.satellites,
    EstimateSource.steps,
    EstimateSource.radio,
    EstimateSource.uwb,
  ];

  static String _title(EstimateSource? source) => switch (source) {
        null => 'All sensors',
        EstimateSource.satellites => 'GPS only',
        EstimateSource.steps => 'Steps only',
        EstimateSource.radio => 'Bluetooth only',
        EstimateSource.uwb => 'Ultra-wideband only',
      };

  static String _subtitle(EstimateSource? source) => switch (source) {
        null => 'What the app actually shows you',
        EstimateSource.satellites => 'Both phones\' fixes, differenced',
        EstimateSource.steps => 'Dead reckoning since the last rendezvous',
        EstimateSource.radio => 'Signal strength, distance only',
        EstimateSource.uwb => 'Time-of-flight, if this pair has it',
      };

  @override
  Widget build(BuildContext context) {
    return _Pager(
      pageBuilder: (index) {
        final source = pages[index];
        final readout = source == null
            ? fusedReadout
            : RadarReadout.forSource(
                state,
                state.sourceViews[source] ?? RelativeSolution.none,
                source: source,
                peerName: peerName,
              );
        return _SourcePage(
          source: source,
          readout: readout,
          settings: settings,
          sweep: sweep,
          onDetails: source == null ? onDetails : null,
        );
      },
    );
  }
}

/// The swipeable frame. Stateful only to own the [PageController] and the page
/// index the dots read — no estimate state lives here.
class _Pager extends StatefulWidget {
  final Widget Function(int index) pageBuilder;

  const _Pager({required this.pageBuilder});

  @override
  State<_Pager> createState() => _PagerState();
}

class _PagerState extends State<_Pager> {
  final PageController _controller = PageController();
  int _index = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: PageView.builder(
            controller: _controller,
            itemCount: SourcePager.pages.length,
            onPageChanged: (i) => setState(() => _index = i),
            itemBuilder: (context, i) => widget.pageBuilder(i),
          ),
        ),
        _Dots(count: SourcePager.pages.length, index: _index),
        const SizedBox(height: Spacing.sm),
      ],
    );
  }
}

class _SourcePage extends StatelessWidget {
  final EstimateSource? source;
  final RadarReadout readout;
  final AppSettings settings;
  final double sweep;
  final VoidCallback? onDetails;

  const _SourcePage({
    required this.source,
    required this.readout,
    required this.settings,
    required this.sweep,
    this.onDetails,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;

    // The fused page is the app; the rest are instruments. Colouring the header
    // says which one you are looking at without having to read it.
    final accent = source == null
        ? theme.colorScheme.primary
        : colors.forTier(_tierFor(source!));

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
              Spacing.lg, Spacing.sm, Spacing.lg, 0),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(_icon(source), size: 18, color: accent),
                  const SizedBox(width: Spacing.xs),
                  Text(
                    SourcePager._title(source),
                    style: theme.textTheme.titleMedium
                        ?.copyWith(color: accent),
                  ),
                ],
              ),
              const SizedBox(height: Spacing.xxs),
              Text(
                SourcePager._subtitle(source),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
              if (source != null) ...[
                const SizedBox(height: Spacing.xxs),
                // Said out loud because the difference is visible and would
                // otherwise be read as this source being noisier than the fused
                // one, when in fact the fused one is being drawn through a
                // filter these pages deliberately skip.
                Text(
                  'RAW — unsmoothed',
                  style: AppTextStyles.overline
                      .copyWith(color: context.mutedColor),
                ),
              ],
            ],
          ),
        ),
        Expanded(
          child: RadarDial(
            readout: readout,
            settings: settings,
            sweep: sweep,
            onTap: onDetails,
            showDetailAction: onDetails != null,
          ),
        ),
      ],
    );
  }

  static IconData _icon(EstimateSource? source) => switch (source) {
        null => Icons.hub,
        EstimateSource.satellites => Icons.satellite_alt,
        EstimateSource.steps => Icons.directions_walk,
        EstimateSource.radio => Icons.bluetooth,
        EstimateSource.uwb => Icons.wifi_tethering,
      };

  /// Borrowed only for colour, so each page is tinted the way the main screen
  /// tints that source when it is the one winning.
  static RangingTier _tierFor(EstimateSource source) => switch (source) {
        EstimateSource.uwb => RangingTier.ranged,
        EstimateSource.satellites => RangingTier.global,
        EstimateSource.radio => RangingTier.linked,
        EstimateSource.steps => RangingTier.stale,
      };
}

class _Dots extends StatelessWidget {
  final int count;
  final int index;

  const _Dots({required this.count, required this.index});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          AnimatedContainer(
            duration: Motion.quick,
            margin: const EdgeInsets.symmetric(horizontal: Spacing.xxs),
            width: i == index ? 20 : 6,
            height: 6,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(Radii.pill),
              color: i == index
                  ? theme.colorScheme.primary
                  : context.mutedColor.withValues(alpha: 0.4),
            ),
          ),
      ],
    );
  }
}
