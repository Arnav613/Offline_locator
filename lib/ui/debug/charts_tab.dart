import 'package:flutter/material.dart';

import '../../core/engine_state.dart';
import '../../session/live_session.dart';
import '../design/design.dart';
import 'session_history.dart';

/// Every signal worth watching over time, plotted.
///
/// This tab replaces the reading mode the developer screen used to demand:
/// pick a number, stare at it, and hold its history in your head. Each of these
/// plots answers a question that a single value cannot — whether the filter is
/// converging, whether a correction actually did anything, whether the drift is
/// linear or accelerating.
///
/// All of them share one time axis and one event set with the Timeline tab, so
/// a sigma that jumps and a tier that falls line up vertically and the
/// causality is visible rather than inferred.
class ChartsTab extends StatefulWidget {
  final LiveSession session;
  final SessionHistory history;

  const ChartsTab({super.key, required this.session, required this.history});

  @override
  State<ChartsTab> createState() => _ChartsTabState();
}

class _ChartsTabState extends State<ChartsTab> {
  /// Width of the visible window, seconds. Fixed choices rather than a slider:
  /// three windows cover "what just happened", "this stretch of walking" and
  /// "the whole session so far", and there is nothing between them worth
  /// picking.
  double _window = 120;

  static const List<(String, double)> _windows = [
    ('1m', 60),
    ('2m', 120),
    ('5m', 300),
    ('15m', 900),
  ];

  @override
  Widget build(BuildContext context) {
    final h = widget.history;
    final colors = context.appColors;
    final state = widget.session.state;

    if (h.isEmpty) {
      return const EmptyState(
        icon: Icons.show_chart,
        title: 'Nothing recorded yet',
        message: 'Start a session on the Live tab. Everything the engine '
            'produces gets plotted here as it arrives.',
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(
          Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
      children: [
        _WindowPicker(
          value: _window,
          options: _windows,
          onChanged: (v) => setState(() => _window = v),
        ),
        const SizedBox(height: Spacing.sm),

        _Chart(
          title: 'The answer',
          subtitle: 'Separation, with its one-sigma band. The band is the '
              'honest part.',
          now: h.now,
          window: _window,
          events: h.events,
          series: [
            ChartSeries(
              data: h.distance,
              color: colors.seriesEstimate,
              showBand: true,
            ),
          ],
        ),
        const CardGap(),

        _Chart(
          title: 'Uncertainty',
          subtitle: 'Corrections should show up here as a step down. If one '
              'does not, it did not take.',
          now: h.now,
          window: _window,
          events: h.events,
          series: [
            ChartSeries(data: h.sigma, color: colors.confidenceMedium),
            ChartSeries(
                data: h.selfSigma, color: colors.seriesRaw, subdued: true),
          ],
        ),
        const CardGap(),

        _Chart(
          title: 'Radio',
          subtitle: 'Raw RSSI under its median, and the range the path-loss '
              'model gets out of it.',
          now: h.now,
          window: _window,
          events: h.events,
          series: [
            ChartSeries(
                data: h.rssiRaw, color: colors.seriesRaw, subdued: true),
            ChartSeries(data: h.rssiSmoothed, color: colors.tierLinked),
          ],
        ),
        const CardGap(),
        _Chart(
          title: 'Radio range',
          subtitle: 'What signal strength thinks the distance is, with its '
              'own spread.',
          now: h.now,
          window: _window,
          events: h.events,
          series: [
            ChartSeries(
              data: h.bleRange,
              color: colors.tierLinked,
              showBand: true,
            ),
            // The filter's answer alongside it, so radio-versus-fusion
            // disagreement is one glance rather than two charts.
            ChartSeries(
                data: h.distance, color: colors.seriesEstimate, subdued: true),
          ],
        ),
        const CardGap(),

        if (h.fusionDrift.isNotEmpty) ...[
          _Chart(
            title: 'Drift against the truth',
            subtitle: 'Dead reckoning versus the satellite solution. The only '
                'real error measurement this app has.',
            now: h.now,
            window: _window,
            events: h.events,
            referenceValue: 0,
            referenceLabel: 'no error',
            series: [
              ChartSeries(data: h.fusionDrift, color: colors.seriesTruth),
            ],
          ),
          const CardGap(),
        ],

        _Chart(
          title: 'Heading',
          subtitle: 'How sure this phone is of its own facing, the frame '
              'offset to the peer, and the carry angle.',
          now: h.now,
          window: _window,
          events: h.events,
          series: [
            ChartSeries(data: h.headingSigma, color: colors.confidenceLow),
            ChartSeries(
                data: h.frameOffset, color: colors.seriesPeer, stepped: true),
            ChartSeries(
                data: h.misalignment, color: colors.seriesRaw, subdued: true),
          ],
        ),
        const CardGap(),

        _Chart(
          title: 'Sample rates',
          subtitle: 'A dip here explains almost any sudden change above it.',
          now: h.now,
          window: _window,
          events: h.events,
          minY: 0,
          series: [
            ChartSeries(data: h.imuRate, color: colors.statusOk),
            ChartSeries(data: h.magRate, color: colors.tierGlobal),
            ChartSeries(data: h.peerRate, color: colors.seriesPeer),
          ],
        ),

        if (state != null) ...[
          const SectionGap(),
          _Now(state: state, history: h),
        ],
      ],
    );
  }
}

class _WindowPicker extends StatelessWidget {
  final double value;
  final List<(String, double)> options;
  final ValueChanged<double> onChanged;

  const _WindowPicker({
    required this.value,
    required this.options,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          'Window',
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: context.mutedColor),
        ),
        const Spacer(),
        SegmentedButton<double>(
          segments: [
            for (final (label, seconds) in options)
              ButtonSegment(value: seconds, label: Text(label)),
          ],
          selected: {value},
          showSelectedIcon: false,
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
          onSelectionChanged: (s) => onChanged(s.first),
        ),
      ],
    );
  }
}

/// One plot, with its legend and its title.
class _Chart extends StatefulWidget {
  final String title;
  final String subtitle;
  final List<ChartSeries> series;
  final List<SeriesEvent> events;
  final double now;
  final double window;
  final double? referenceValue;
  final String? referenceLabel;
  final double? minY;

  const _Chart({
    required this.title,
    required this.subtitle,
    required this.series,
    required this.events,
    required this.now,
    required this.window,
    this.referenceValue,
    this.referenceLabel,
    this.minY,
  });

  @override
  State<_Chart> createState() => _ChartState();
}

class _ChartState extends State<_Chart> {
  double? _scrub;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final empty = widget.series.every((s) => s.data.length < 2);

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(widget.title, style: theme.textTheme.titleSmall),
          const SizedBox(height: 2),
          Text(
            widget.subtitle,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
          const SizedBox(height: Spacing.sm),
          if (empty)
            SizedBox(
              height: 60,
              child: Center(
                child: Text(
                  'No samples yet',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
              ),
            )
          else
            StripChart(
              series: widget.series,
              events: widget.events,
              now: widget.now,
              windowSeconds: widget.window,
              referenceValue: widget.referenceValue,
              referenceLabel: widget.referenceLabel,
              minY: widget.minY,
              scrubT: _scrub,
              onScrub: (t) => setState(() => _scrub = t),
            ),
          const SizedBox(height: Spacing.xs),
          ChartLegend(series: widget.series),
        ],
      ),
    );
  }
}

/// The current values, under the plots.
///
/// Not redundant with the charts: a plot answers "what shape", a number answers
/// "what exactly", and reading an exact value off a 140 px chart is not a thing
/// anybody can do.
class _Now extends StatelessWidget {
  final EngineState state;
  final SessionHistory history;

  const _Now({required this.state, required this.history});

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionHeader(title: 'Right now'),
        AppCard(
          child: Column(
            children: [
              MetricRow(
                label: 'Separation',
                value: state.distanceM == null
                    ? '—'
                    : '${state.distanceM!.toStringAsFixed(1)} ± '
                        '${state.relativeSigmaM.toStringAsFixed(1)} m',
                trailing: SizedBox(
                  width: 60,
                  height: 20,
                  child: Sparkline(
                      series: history.distance,
                      color: colors.seriesEstimate,
                      windowSeconds: 120),
                ),
              ),
              MetricRow(
                label: 'Radio range',
                value: state.bleRangeM == null
                    ? '—'
                    : '${state.bleRangeM!.toStringAsFixed(1)} m',
                trailing: SizedBox(
                  width: 60,
                  height: 20,
                  child: Sparkline(
                      series: history.bleRange,
                      color: colors.tierLinked,
                      windowSeconds: 120),
                ),
              ),
              MetricRow(
                label: 'Drift vs GPS',
                value: state.fusionDriftM == null
                    ? 'no fix'
                    : '${state.fusionDriftM!.toStringAsFixed(1)} m',
                trailing: SizedBox(
                  width: 60,
                  height: 20,
                  child: Sparkline(
                      series: history.fusionDrift,
                      color: colors.seriesTruth,
                      windowSeconds: 120),
                ),
              ),
              MetricRow(
                label: 'Steps',
                value: '${state.stepCount}',
                note: '${state.displacingSteps} displacing',
                trailing: SizedBox(
                  width: 60,
                  height: 20,
                  child: Sparkline(
                      series: history.steps,
                      color: colors.statusOk,
                      windowSeconds: 120,
                      filled: true),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
