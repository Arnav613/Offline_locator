import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/engine.dart';
import '../../core/engine_state.dart';
import '../../core/replay/player.dart';
import '../../core/replay/synthetic.dart';
import '../../core/types.dart';
import '../../session/track.dart';
import '../design/design.dart';
import 'debug_widgets.dart';
import 'track_view.dart';

/// Runs the scripted walk through the engine and lets you scrub it.
///
/// Worth keeping on the device even now that live sensors work: it proves the
/// engine, the log format and the rendering path on the phone agree with what
/// the laptop replay produces. When the two disagree, the bug is in the build,
/// not in the venue.
class SyntheticTab extends StatefulWidget {
  const SyntheticTab({super.key});

  @override
  State<SyntheticTab> createState() => _SyntheticTabState();
}

class _SyntheticTabState extends State<SyntheticTab> {
  List<EngineSnapshot> _snapshots = const [];
  ParsedLog? _log;
  SyntheticResult? _synthetic;
  int _cursor = 0;
  double _driftRadPerMin = 0.0;
  bool _running = false;

  EngineState? get _current =>
      _snapshots.isEmpty ? null : _snapshots[_cursor.clamp(0, _snapshots.length - 1)].state;

  /// The trail as it stood at the scrubber's position, rebuilt from the
  /// snapshots. Rebuilt rather than trimmed because the scrubber goes backwards
  /// as well as forwards, and a walk that only ever grows cannot be rewound.
  TrackBuffer _trackUpTo(int cursor) {
    final track = TrackBuffer();
    for (var i = 0; i <= cursor && i < _snapshots.length; i++) {
      final state = _snapshots[i].state;
      track.add(TrackPoint(
        t: state.now,
        position: state.selfPosition,
        heading: state.selfHeading,
        motionState: state.motionState,
      ));
    }
    return track;
  }

  Future<void> _runSynthetic() async {
    setState(() => _running = true);

    final synthetic = SyntheticWalk.generate(
      SyntheticConfig.closedLoop(headingDriftRadPerMin: _driftRadPerMin),
    );
    final log = LogPlayer.parse(synthetic.lines);
    final engine = Engine(selfCapabilities: log.header.capabilities);
    final snaps = LogPlayer.replay(engine, log, sampleEvery: 25);

    setState(() {
      _synthetic = synthetic;
      _log = log;
      _snapshots = snaps;
      _cursor = snaps.length - 1;
      _running = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = _current;

    return ListView(
      padding: const EdgeInsets.fromLTRB(
          Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
      children: [
        _SyntheticControls(
          drift: _driftRadPerMin,
          running: _running,
          onDriftChanged: (v) => setState(() => _driftRadPerMin = v),
          onRun: _running ? null : _runSynthetic,
        ),
        const SizedBox(height: 16),
        if (state == null)
          const _EmptyState()
        else ...[
          _Scrubber(
            count: _snapshots.length,
            cursor: _cursor,
            atSeconds: state.now / kMicrosPerSecond,
            onChanged: (v) => setState(() => _cursor = v),
          ),
          const SizedBox(height: 16),
          // The same painter the live tab uses, against a walk whose true shape
          // is known: a 20x15 m rectangle. If this does not come out rectangular
          // the drawing is wrong, and that is worth knowing before reading
          // anything into a line drawn on a dancefloor.
          _TrackCard(track: _trackUpTo(_cursor), state: state),
          const SizedBox(height: 12),
          _StateCard(state: state),
          const SizedBox(height: 12),
          _StatsCard(state: state),
          const SizedBox(height: 12),
          if (_log != null && _synthetic != null)
            _GroundTruthCard(log: _log!, synthetic: _synthetic!, state: state),
        ],
      ],
    );
  }
}

class _SyntheticControls extends StatelessWidget {
  final double drift;
  final bool running;
  final ValueChanged<double> onDriftChanged;
  final VoidCallback? onRun;

  const _SyntheticControls({
    required this.drift,
    required this.running,
    required this.onDriftChanged,
    required this.onRun,
  });

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Synthetic session',
              style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: Spacing.xxs),
          Text(
            'Closed 20x15 m loop with a 2 min dance segment. True end position '
            'is the origin, so any reported displacement is pure drift.',
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
          const SizedBox(height: Spacing.sm),
          Text(
            'Injected heading drift: ${drift.toStringAsFixed(2)} rad/min '
            '(${(drift * 180 / math.pi).toStringAsFixed(1)} deg/min)',
            style: AppTextStyles.numericSmall
                .copyWith(color: context.mutedColor),
          ),
          Slider(
            value: drift,
            max: 0.2,
            divisions: 20,
            label: drift.toStringAsFixed(2),
            onChanged: running ? null : onDriftChanged,
          ),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: onRun,
              icon: running
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.play_arrow),
              label: Text(running ? 'Running' : 'Run'),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          Icon(Icons.timeline, size: 48, color: Theme.of(context).disabledColor),
          const SizedBox(height: 12),
          Text('Run a session to inspect engine state',
              style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }
}

class _Scrubber extends StatelessWidget {
  final int count;
  final int cursor;
  final double atSeconds;
  final ValueChanged<int> onChanged;

  const _Scrubber({
    required this.count,
    required this.cursor,
    required this.atSeconds,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('t = ${atSeconds.toStringAsFixed(1)} s   '
            '(snapshot ${cursor + 1} of $count)'),
        Slider(
          value: cursor.toDouble(),
          max: (count - 1).toDouble().clamp(1, double.infinity),
          onChanged: (v) => onChanged(v.round()),
        ),
      ],
    );
  }
}

class _TrackCard extends StatelessWidget {
  final TrackBuffer track;
  final EngineState state;

  const _TrackCard({required this.track, required this.state});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
                Spacing.md, Spacing.md, Spacing.md, Spacing.xs),
            child: Text('Track', style: theme.textTheme.titleSmall),
          ),
          TrackView(
            points: track.points,
            position: state.selfPosition,
            heading: state.selfHeading,
            sigmaM: state.selfPositionSigma,
            now: state.now,
            // The known answer, drawn as a mark: the loop closes at the origin,
            // so that is where the head of the line should end up.
            marks: const [Vec2.zero],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
                Spacing.md, Spacing.xs, Spacing.md, Spacing.sm),
            child: Text(
              '${track.lengthM.toStringAsFixed(0)} m traced  ·  true end is the '
              'origin, so the gap between the line and the green mark is drift',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: context.mutedColor),
            ),
          ),
        ],
      ),
    );
  }
}

class _StateCard extends StatelessWidget {
  final EngineState state;

  const _StateCard({required this.state});

  @override
  Widget build(BuildContext context) {
    final rel = state.relativePosition;
    return Section(
      title: 'State',
      trailing: TierChip(tier: state.tier),
      rows: [
        ('session', state.sessionActive ? 'active' : 'inactive'),
        ('calibrated', state.calibrated ? 'yes' : 'no'),
        ('steps', '${state.stepCount}'),
        ('motion', state.motionState.name),
        ('self position', state.selfPosition.toString()),
        (
          'self heading',
          '${(state.selfHeading * 180 / math.pi).toStringAsFixed(1)} deg'
              '${state.headingConfident ? "" : "  (low confidence)"}'
        ),
        ('link', state.linkState.name),
        ('rssi', state.rssi == null ? '-' : '${state.rssi} dBm'),
        (
          'peer',
          rel == null
              ? 'unknown'
              : '${rel.norm.toStringAsFixed(1)} m at '
                  '${(rel.bearing * 180 / math.pi).toStringAsFixed(0)} deg'
        ),
        (
          'uncertainty',
          state.relativeSigmaM.isFinite
              ? '+/- ${state.relativeSigmaM.toStringAsFixed(1)} m'
              : 'unknown'
        ),
        (
          'altitude',
          state.relativeAltitudeM == null
              // Expected on the A55 and most mid-range Android: no barometer.
              ? 'no barometer'
              : '${state.relativeAltitudeM!.toStringAsFixed(1)} m'
        ),
        (
          'since rendezvous',
          state.timeSinceRendezvous == null
              ? 'never'
              : '${state.timeSinceRendezvous!.inSeconds} s'
        ),
      ],
    );
  }
}

class _StatsCard extends StatelessWidget {
  final EngineState state;

  const _StatsCard({required this.state});

  @override
  Widget build(BuildContext context) {
    final s = state.stats;
    final accept = s.magAcceptRate;
    return Section(
      title: 'Sensors',
      rows: [
        ('imu', '${s.imuSamples}'),
        ('attitude', '${s.attitudeSamples}'),
        ('mag', '${s.magSamples}'),
        (
          'mag gate',
          // A low figure is the honest reading of a magnetically hostile room,
          // not a fault. It says how hard the heading estimate is having to lean
          // on gyro alone between corrections.
          accept == null ? '-' : '${(accept * 100).toStringAsFixed(1)}% accepted'
        ),
        ('baro', '${s.baroSamples}'),
        ('gps', '${s.gpsSamples}'),
        ('peer packets', '${s.peerPackets}'),
        ('uwb fixes', '${s.uwbFixes}'),
        if (s.outOfOrderEvents > 0) ('out of order', '${s.outOfOrderEvents}  <-- check clock'),
      ],
    );
  }
}

class _GroundTruthCard extends StatelessWidget {
  final ParsedLog log;
  final SyntheticResult synthetic;
  final EngineState state;

  const _GroundTruthCard({
    required this.log,
    required this.synthetic,
    required this.state,
  });

  @override
  Widget build(BuildContext context) {
    // Closed loop: true end position is the origin, so reported displacement is
    // exactly the accumulated error. This is the shape of the Phase 1 go/no-go
    // measurement, taken here against a known answer.
    final drift = state.selfPosition.norm;
    final stepError = state.stepCount - synthetic.trueWalkingSteps;

    return Section(
      title: 'Ground truth',
      rows: [
        ('true end', synthetic.trueEndPosition.toString()),
        ('true walking steps', '${synthetic.trueWalkingSteps}'),
        ('detected steps',
            '${state.stepCount}${state.stepCount == 0 ? "  (Phase 1)" : "  (${stepError >= 0 ? "+" : ""}$stepError)"}'),
        ('closed-loop drift', '${drift.toStringAsFixed(2)} m'),
        ('duration', '${synthetic.duration.inMinutes}m ${synthetic.duration.inSeconds % 60}s'),
      ],
    );
  }
}
