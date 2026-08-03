import 'package:flutter/material.dart';

import '../../session/live_session.dart';
import '../design/design.dart';
import 'track_view.dart';

/// The session in space, full height.
///
/// The track used to be a 200 px card wedged between a dozen others, which is
/// enough to see that a line exists and not enough to see the shape of it —
/// and the shape is the measurement. Given the screen it becomes readable, and
/// with the pinch-zoom added to [TrackView] a knot of leaked displacement in
/// one corner of an hour-long walk is something you can go and look at.
class TrackTab extends StatelessWidget {
  final LiveSession session;

  const TrackTab({super.key, required this.session});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final state = session.state;

    if (state == null) {
      return const EmptyState(
        icon: Icons.route,
        title: 'No track yet',
        message: 'Start a session on the Live tab and walk. The line follows '
            'the estimate; the green one, where there is any, is GPS.',
      );
    }

    final track = session.track;
    final offset = state.misalignmentOffset;
    final colors = context.appColors;

    return Column(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) => TrackView(
              points: track.points,
              position: state.selfPosition,
              heading: state.selfHeading,
              // Only when the correction is actually steering, so the solid
              // arrow always points the way the line is being extended. While
              // the offset is merely being observed it belongs in a readout,
              // not on a drawing of what the estimator did.
              travelHeading: state.misalignmentActive && offset != null
                  ? state.selfHeading + offset
                  : null,
              sigmaM: state.selfPositionSigma,
              marks: [for (final m in session.marks) m.estimatedPosition],
              truthPoints:
                  session.engine?.gpsTruth.truthInEstimateFrame ?? const [],
              now: state.now,
              height: constraints.maxHeight,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Spacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: StatTile(
                      label: 'Traced',
                      value: track.lengthM.toStringAsFixed(0),
                      unit: 'm',
                      accent: colors.seriesEstimate,
                    ),
                  ),
                  Expanded(
                    child: StatTile(
                      label: 'From origin',
                      value: state.selfPosition.norm.toStringAsFixed(1),
                      unit: 'm',
                    ),
                  ),
                  Expanded(
                    child: StatTile(
                      label: 'Points',
                      value: '${track.length}',
                      unit: track.thinnings == 0
                          ? null
                          : '@ ${track.spacingM.toStringAsFixed(1)} m',
                    ),
                  ),
                  Expanded(
                    child: StatTile(
                      label: 'Loop drift',
                      value: session.closedLoopDriftM == null
                          ? '—'
                          : session.closedLoopDriftM!.toStringAsFixed(1),
                      unit: session.closedLoopDriftM == null ? null : 'm',
                      accent: session.closedLoopDriftM == null
                          ? null
                          : colors.seriesTruth,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Spacing.xs),
              Text(
                'Metres from the session origin, north up. Pinch to zoom, drag '
                'to pan. Orange is footfalls the engine judged went nowhere — a '
                'knot of it is displacement leaking out of standing still. '
                'Green is GPS, where there was any: the estimate staying inside '
                'the band is as good as the reference can measure.',
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: context.mutedColor),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
