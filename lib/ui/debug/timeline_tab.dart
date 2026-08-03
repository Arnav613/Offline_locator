import 'package:flutter/material.dart';

import '../../core/model.dart';
import '../../session/live_session.dart';
import '../../uwb/uwb_coordinator.dart';
import '../design/design.dart';
import 'session_history.dart';

/// The session as swimlanes, over one shared time axis.
///
/// The single biggest hole in the old developer surface. Tier was a chip that
/// changed colour with no history whatsoever, so the most common question in
/// this system — *when* did it drop to STALE, and what else changed at that
/// moment — could only be answered by staring at the screen at the right
/// instant, or by pulling a `.olog` off the device and running a CLI over it.
///
/// Scrubbing selects a moment and reports what every lane held at it, which is
/// the read this is for: the lanes are not four independent facts, they are one
/// vertical slice.
class TimelineTab extends StatefulWidget {
  final LiveSession session;
  final SessionHistory history;

  const TimelineTab({super.key, required this.session, required this.history});

  @override
  State<TimelineTab> createState() => _TimelineTabState();
}

class _TimelineTabState extends State<TimelineTab> {
  double? _scrub;

  /// Whether the view follows the newest data or stays where it was put.
  ///
  /// Defaults to following. Scrubbing turns it off, because a view that keeps
  /// sliding out from under the finger is unusable — and the moment you have
  /// selected is the thing you opened this to look at.
  bool _follow = true;

  /// Visible span, seconds. Scrubbing a five-hour session at full width is
  /// pixel archaeology, so the view has a zoom.
  double _span = 300;

  @override
  Widget build(BuildContext context) {
    final h = widget.history;
    final colors = context.appColors;

    if (h.isEmpty) {
      return const EmptyState(
        icon: Icons.view_timeline,
        title: 'No session yet',
        message: 'Start one on the Live tab. Tier changes, link drops, '
            'corrections and sensor dropouts all land here as they happen.',
      );
    }

    final end = _follow ? h.now : (_scrub ?? h.now);
    final start = (end - _span).clamp(0.0, double.infinity);

    final lanes = [
      TimelineLane(
        name: 'Tier',
        bands: TimelineBand.fromSpans(
          h.tiers.spans,
          now: h.now,
          color: colors.forTier,
          label: tierLabel,
        ),
      ),
      TimelineLane(
        name: 'Link',
        bands: TimelineBand.fromSpans(
          h.links.spans,
          now: h.now,
          color: (l) => switch (l) {
            LinkState.connected => colors.statusOk,
            LinkState.connecting || LinkState.scanning => colors.statusDegraded,
            LinkState.disconnected => colors.statusDead,
            LinkState.idle => colors.statusUnsupported,
          },
          label: (l) => l.name,
        ),
      ),
      TimelineLane(
        name: 'UWB',
        bands: TimelineBand.fromSpans(
          h.uwb.spans,
          now: h.now,
          color: (u) => switch (u) {
            UwbCoordinatorState.ranging => colors.tierRanged,
            UwbCoordinatorState.handshaking ||
            UwbCoordinatorState.waitingForLink =>
              colors.statusDegraded,
            UwbCoordinatorState.failed => colors.statusDead,
            UwbCoordinatorState.inactive => colors.statusUnsupported,
          },
          label: (u) => u.name,
        ),
      ),
      TimelineLane(
        name: 'Motion',
        bands: TimelineBand.fromSpans(
          h.motion.spans,
          now: h.now,
          color: (m) => switch (m) {
            MotionState.walking || MotionState.stairs => colors.seriesEstimate,
            MotionState.still => colors.seriesRaw,
            MotionState.inPlace => colors.seriesPeer,
            MotionState.unknown => colors.statusUnsupported,
          },
          label: (m) => m.name,
        ),
      ),
      TimelineLane(
        name: 'Events',
        markers: h.events,
        markerColor: colors.seriesEvent,
      ),
    ];

    return ListView(
      padding: const EdgeInsets.fromLTRB(
          Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
      children: [
        Row(
          children: [
            Expanded(
              child: SegmentedButton<double>(
                segments: const [
                  ButtonSegment(value: 60, label: Text('1m')),
                  ButtonSegment(value: 300, label: Text('5m')),
                  ButtonSegment(value: 1800, label: Text('30m')),
                  ButtonSegment(value: 100000, label: Text('All')),
                ],
                selected: {_span},
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                onSelectionChanged: (s) => setState(() => _span = s.first),
              ),
            ),
            const SizedBox(width: Spacing.xs),
            IconButton(
              tooltip: _follow ? 'Following live' : 'Paused — tap to follow',
              onPressed: () => setState(() {
                _follow = !_follow;
                if (_follow) _scrub = null;
              }),
              icon: Icon(_follow ? Icons.play_circle : Icons.pause_circle),
              color: _follow ? colors.statusOk : context.mutedColor,
            ),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        TimelineChart(
          lanes: lanes,
          startT: start,
          endT: end,
          scrubT: _scrub,
          onScrub: (t) => setState(() {
            _scrub = t;
            _follow = false;
          }),
        ),
        const SizedBox(height: Spacing.sm),
        _Slice(history: h, at: _scrub),
        const SectionGap(),
        const SectionHeader(title: 'Recent events'),
        _EventList(events: h.events),
      ],
    );
  }
}

/// What every lane held at the scrubbed moment.
class _Slice extends StatelessWidget {
  final SessionHistory history;

  /// Null means "no moment selected", which is a different thing from "the
  /// latest moment" and says so rather than quietly showing the latest.
  final double? at;

  const _Slice({required this.history, required this.at});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final t = at;

    if (t == null) {
      return AppCard(
        child: Row(
          children: [
            Icon(Icons.touch_app, size: 18, color: context.mutedColor),
            const SizedBox(width: Spacing.sm),
            Expanded(
              child: Text(
                'Drag across the lanes to read one moment across all of them.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
            ),
          ],
        ),
      );
    }

    return AppCard(
      accent: theme.colorScheme.primary,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('At ${_clock(t)}', style: theme.textTheme.titleSmall),
          const SizedBox(height: Spacing.xs),
          MetricRow(
            label: 'Tier',
            value: _valueAt(history.tiers.spans, t)?.let(tierLabel) ?? '—',
            numeric: false,
          ),
          MetricRow(
            label: 'Link',
            value: _valueAt(history.links.spans, t)?.name ?? '—',
            numeric: false,
          ),
          MetricRow(
            label: 'Motion',
            value: _valueAt(history.motion.spans, t)?.name ?? '—',
            numeric: false,
          ),
          MetricRow(
            label: 'Separation',
            value: _seriesAt(history.distance, t),
            note: 'metres',
          ),
          MetricRow(
            label: 'Position sigma',
            value: _seriesAt(history.sigma, t),
            note: 'metres',
          ),
          MetricRow(
            label: 'Radio range',
            value: _seriesAt(history.bleRange, t),
            note: 'metres',
          ),
          MetricRow(
            label: 'RSSI',
            value: _seriesAt(history.rssiSmoothed, t),
            note: 'dBm, smoothed',
          ),
          MetricRow(
            label: 'Heading sigma',
            value: _seriesAt(history.headingSigma, t),
            note: 'degrees',
          ),
        ],
      ),
    );
  }

  /// The span covering [t], or null if the lane had nothing then.
  static T? _valueAt<T>(List<StateSpan<T>> spans, double t) {
    for (final s in spans) {
      if (t >= s.startT && (s.endT == null || t <= s.endT!)) return s.value;
    }
    return null;
  }

  /// The nearest sample, or a dash.
  ///
  /// Nearest rather than interpolated: these are measurements, and inventing a
  /// value between two of them is the one thing a diagnostic readout must not
  /// do.
  static String _seriesAt(TimeSeries series, double t) {
    SeriesPoint? best;
    var bestD = double.infinity;
    for (final p in series.points) {
      final d = (p.t - t).abs();
      if (d < bestD) {
        bestD = d;
        best = p;
      }
    }
    // A sample from a different part of the session is not an answer about this
    // moment, so past a few seconds it reports nothing rather than something
    // stale.
    if (best == null || bestD > 5) return '—';
    return best.value.toStringAsFixed(2);
  }

  static String _clock(double t) {
    final s = t.round();
    return '${(s ~/ 60).toString().padLeft(2, '0')}:'
        '${(s % 60).toString().padLeft(2, '0')}';
  }
}

/// The events, newest first, in words.
class _EventList extends StatelessWidget {
  final List<SeriesEvent> events;

  const _EventList({required this.events});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (events.isEmpty) {
      return AppCard(
        child: Text(
          'Nothing yet. Corrections, UWB fixes and out-of-order sensor events '
          'appear here.',
          style:
              theme.textTheme.bodySmall?.copyWith(color: context.mutedColor),
        ),
      );
    }

    // Capped: this is a glance at what just happened, and the lane above is the
    // complete record.
    final recent = events.reversed.take(25).toList();
    return AppCard(
      child: Column(
        children: [
          for (final e in recent)
            MetricRow(
              label: e.label,
              note: e.isSpan
                  ? 'lasted ${(e.endT! - e.t).toStringAsFixed(1)} s'
                  : null,
              value: _Slice._clock(e.t),
            ),
        ],
      ),
    );
  }
}

/// Small helper so a nullable enum can be mapped without a local variable at
/// every call site.
extension<T> on T {
  R let<R>(R Function(T) f) => f(this);
}
