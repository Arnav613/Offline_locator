import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/pdr/pdr_config.dart';
import '../../core/truth/gps_truth.dart';
import '../../session/live_session.dart';
import '../../session/paired_session.dart';
import '../design/design.dart';

/// The outdoor walk that solves this user's stride.
///
/// Load-bearing, not ceremony. Step length is the largest single error term end
/// to end: it multiplies every step in the session, so unlike per-step scatter
/// it never averages down, and the position error it causes grows linearly with
/// how far you have gone. The default gain is a mid-range adult guess with an
/// honest 16% band around it; a good walk here replaces that with a measurement.
///
/// ## Why GPS may steer the estimator here and nowhere else
///
/// `GpsTruth` is a sink by design — nothing it measures reaches the estimator,
/// or a session walked under a clear sky would stop being comparable with one
/// walked indoors, and the reference would be scoring a run it had itself
/// steered. This screen does not break that rule. The walk it records is scored
/// exactly like any other recording, and the gain it solves is applied to the
/// *next* session, on a screen the user pressed a button on. Nothing is
/// corrected behind anyone's back and no `.olog` is contaminated.
///
/// ## Why it looks like this
///
/// The screen used to be a card of five labelled numbers, updating silently,
/// with the target distance mentioned only in a sentence. Two things were wrong
/// with that. A walk is a task with a finish line and there was nothing showing
/// how far along it you were, which on a 200 m walk matters — people stop early.
/// And the solved stride is a number that *converges*, so watching it settle is
/// the whole signal for whether the walk was any good; as a single figure that
/// jitters, it looks broken right up until it looks finished.
class CalibrationScreen extends StatefulWidget {
  /// The pairing to attach the result to.
  final PairedSession session;

  /// Called with the session carrying the new calibration, or with it unchanged
  /// if the user chose to skip.
  final ValueChanged<PairedSession> onDone;

  const CalibrationScreen({
    super.key,
    required this.session,
    required this.onDone,
  });

  @override
  State<CalibrationScreen> createState() => _CalibrationScreenState();
}

class _CalibrationScreenState extends State<CalibrationScreen> {
  late final LiveSession _walk = LiveSession(
    // Whatever gain is currently in force. The fit returns a *factor*, so the
    // gain it implies is relative to the one the walk was estimated with — and
    // a second calibration walk on an already-calibrated phone has to start
    // from the calibrated number or it will undo itself.
    config: widget.session.engineConfig(),
    // No transport. The peer is standing next to you and contributes nothing to
    // your own stride; leaving the radio out keeps this recording a clean
    // single-phone measurement.
  );

  /// The solved stride over the walk, for the convergence plot.
  ///
  /// Display only. Nothing reads it back, and it is cleared on every retry so a
  /// second walk is not drawn on top of the first one's tail.
  final TimeSeries _strideHistory =
      TimeSeries(name: 'Step length', unit: 'm', capacity: 600);

  /// Set once the walk has been stopped, so the result is read from a settled
  /// recording rather than from a fit that is still moving.
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _walk.addListener(_onChange);
  }

  void _onChange() {
    _recordStride();
    if (mounted) setState(() {});
  }

  /// Samples the current fit into [_strideHistory].
  void _recordStride() {
    final state = _walk.state;
    final gain = _solvedGain;
    if (state == null || gain == null) return;
    final start = state.sessionStart;
    if (start == null) return;
    // Seconds since the walk began. The engine's own clock, not a wall clock,
    // so the plot lines up with the recording exactly as every other chart in
    // the app does.
    final t = (state.now - start) / 1e6;
    _strideHistory.add(t, _meanStep(gain));
  }

  @override
  void dispose() {
    _walk.removeListener(_onChange);
    _walk.dispose();
    super.dispose();
  }

  /// The gain the current fit implies.
  ///
  /// Null until there is a truth track to solve against — indoors, or before
  /// the receiver has settled, there is nothing here and the screen says so
  /// rather than showing a number built from four bad fixes.
  double? get _solvedGain {
    final c = _walk.state?.gpsComparison;
    if (c == null || c.used < _minFixes) return null;
    return widget.session.engineConfig().pdr.stepLength.weinbergK *
        c.stepLengthFactor;
  }

  /// Below this the fit is arithmetic on noise rather than a measurement.
  static const int _minFixes = 30;

  double get _distanceM => _walk.state?.gpsComparison?.truthDistanceM ?? 0;

  bool get _longEnough => _distanceM >= StepCalibration.minUsefulDistanceM;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Calibration walk'),
        actions: [
          TextButton(onPressed: _skip, child: const Text('Skip')),
          const SizedBox(width: Spacing.xxs),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.xs),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _finished ? 'How that went' : 'Outside, before you go in',
                    style: theme.textTheme.headlineSmall,
                  ),
                  const SizedBox(height: Spacing.xs),
                  Text(
                    _finished
                        ? 'This is how long your steps actually are. It is used '
                            'for the rest of the night.'
                        : 'Walk about 200 m at your normal pace with the phone '
                            'in your hand. Straight down a street and back '
                            'beats a loop round a block — a loop that comes '
                            'back to its start closes just as neatly whatever '
                            'your stride was, so it says less about it.',
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: context.mutedColor),
                  ),
                ],
              ),
            ),
            const SectionGap(),
            _WalkProgress(
              distanceM: _distanceM,
              targetM: StepCalibration.minUsefulDistanceM,
              running: _walk.isRunning,
            ),
            const SectionGap(),
            _Fit(
              comparison: _walk.state?.gpsComparison,
              solvedGain: _solvedGain,
              history: _strideHistory,
              running: _walk.isRunning,
              minFixes: _minFixes,
            ),
            if (_walk.error != null) ...[
              const CardGap(),
              AppCard(
                accent: theme.colorScheme.error,
                child: Row(
                  children: [
                    Icon(Icons.error_outline,
                        size: 20, color: theme.colorScheme.error),
                    const SizedBox(width: Spacing.sm),
                    Expanded(
                      child: Text(_walk.error!,
                          style: theme.textTheme.bodySmall),
                    ),
                  ],
                ),
              ),
            ],
            const SectionGap(),
            ..._controls(context),
          ],
        ),
      ),
    );
  }

  List<Widget> _controls(BuildContext context) {
    final theme = Theme.of(context);

    if (!_finished) {
      return [
        if (!_walk.isRunning)
          FilledButton.icon(
            onPressed: _start,
            style:
                FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
            icon: const Icon(Icons.play_arrow),
            label: const Text('Start walking'),
          )
        else
          FilledButton.icon(
            onPressed: _stop,
            style:
                FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
            icon: const Icon(Icons.stop),
            label: Text(_longEnough ? 'Done' : 'Stop early'),
          ),
        if (_walk.isRunning && !_longEnough) ...[
          const SizedBox(height: Spacing.sm),
          Text(
            'Keep going — '
            '${(StepCalibration.minUsefulDistanceM - _distanceM).round()} m '
            'more before the number means much.',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
        ],
      ];
    }

    final gain = _solvedGain;
    if (gain == null || !_longEnough) {
      return [
        AppCard(
          accent: theme.colorScheme.error,
          child: Text(
            gain == null
                ? 'No usable GPS on that walk. That normally means it happened '
                    'indoors or under cover — the estimator still works, it is '
                    'just running on an assumed stride.'
                : 'That walk was too short to trust. It has been kept, but not '
                    'applied.',
            style: theme.textTheme.bodySmall,
          ),
        ),
        const SizedBox(height: Spacing.md),
        FilledButton(
          onPressed: _retry,
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          child: const Text('Try again'),
        ),
        const SizedBox(height: Spacing.xs),
        TextButton(
          onPressed: _skip,
          child: const Text('Carry on with an assumed stride'),
        ),
      ];
    }

    return [
      _Result(
        solvedStepM: _meanStep(gain),
        assumedStepM: _meanStep(const StepLengthConfig().weinbergK),
        distanceM: _distanceM,
      ),
      const SizedBox(height: Spacing.md),
      FilledButton(
        onPressed: _accept,
        style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
        child: const Text('Use this'),
      ),
      const SizedBox(height: Spacing.xs),
      TextButton(onPressed: _retry, child: const Text('Walk again')),
    ];
  }

  Future<void> _start() async {
    setState(() {
      _finished = false;
      _strideHistory.clear();
    });
    await _walk.start(label: 'calibration', gps: true);
  }

  Future<void> _stop() async {
    await _walk.stop();
    if (mounted) setState(() => _finished = true);
  }

  Future<void> _retry() async {
    setState(() => _finished = false);
    await _start();
  }

  void _skip() {
    if (_walk.isRunning) _walk.stop();
    widget.onDone(widget.session);
  }

  void _accept() {
    final gain = _solvedGain;
    final comparison = _walk.state?.gpsComparison;
    if (gain == null || comparison == null) return;

    widget.onDone(widget.session.copyWith(
      calibration: StepCalibration(
        weinbergK: gain,
        // The calibrated band, not the uncalibrated guess. This is what
        // narrows the confidence cone, and it is the number most worth
        // replacing once several walks exist to take a spread from.
        gainSigma: const StepLengthConfig().calibratedGainSigma,
        distanceM: comparison.truthDistanceM,
        courseOffsetRad: comparison.courseOffsetRad,
        measuredAt: DateTime.now(),
      ),
    ));
  }
}

/// How far you have walked, against how far you need to.
class _WalkProgress extends StatelessWidget {
  final double distanceM;
  final double targetM;
  final bool running;

  const _WalkProgress({
    required this.distanceM,
    required this.targetM,
    required this.running,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;
    final fraction = (distanceM / targetM).clamp(0.0, 1.0);
    final done = distanceM >= targetM;

    return Center(
      child: SizedBox(
        width: 210,
        height: 210,
        child: Stack(
          alignment: Alignment.center,
          children: [
            TweenAnimationBuilder<double>(
              tween: Tween(begin: fraction, end: fraction),
              duration: Motion.moderate,
              curve: Motion.smooth,
              builder: (context, v, _) => CustomPaint(
                size: const Size.square(210),
                painter: _RingPainter(
                  fraction: v,
                  // Past the threshold the ring turns from "in progress" to
                  // "good", which is the one thing this screen most needs to
                  // communicate without words: you may stop now.
                  colour: done ? colors.statusOk : theme.colorScheme.primary,
                  track: theme.colorScheme.surfaceContainerHighest,
                ),
              ),
            ),
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedNumber(
                  value: distanceM,
                  format: (v) => '${v.round()}',
                  style: AppTextStyles.heroNumeric.copyWith(
                    fontSize: 52,
                    color: theme.colorScheme.onSurface,
                  ),
                ),
                Text(
                  'metres walked',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.mutedColor),
                ),
                const SizedBox(height: Spacing.xs),
                Text(
                  done
                      ? 'Far enough'
                      : running
                          ? '${(targetM - distanceM).round()} m to go'
                          : 'Target ${targetM.round()} m',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: done ? colors.statusOk : context.mutedColor,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final double fraction;
  final Color colour;
  final Color track;

  const _RingPainter({
    required this.fraction,
    required this.colour,
    required this.track,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final centre = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 10;
    const width = 12.0;

    canvas.drawCircle(
      centre,
      radius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..color = track,
    );

    if (fraction <= 0) return;
    canvas.drawArc(
      Rect.fromCircle(center: centre, radius: radius),
      -math.pi / 2,
      2 * math.pi * fraction,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..shader = SweepGradient(
          startAngle: -math.pi / 2,
          endAngle: 3 * math.pi / 2,
          colors: [colour.withValues(alpha: 0.55), colour],
        ).createShader(Rect.fromCircle(center: centre, radius: radius)),
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.fraction != fraction || old.colour != colour || old.track != track;
}

/// What the fit is standing on, and what it has concluded so far.
///
/// Deliberately shows the evidence — fixes and ground covered — next to the
/// conclusion, because the conclusion is only as good as those and a stride
/// quoted to three decimals off nine fixes is the most confidently wrong thing
/// this screen could display.
class _Fit extends StatelessWidget {
  final GpsComparison? comparison;
  final double? solvedGain;
  final TimeSeries history;
  final bool running;
  final int minFixes;

  const _Fit({
    required this.comparison,
    required this.solvedGain,
    required this.history,
    required this.running,
    required this.minFixes,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;
    final c = comparison;

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          StatusRow(
            status: c == null
                ? (running ? HealthStatus.unknown : HealthStatus.unknown)
                : c.used < minFixes
                    ? HealthStatus.degraded
                    : HealthStatus.ok,
            pulsing: c == null && running,
            label: 'Satellites',
            detail: c == null
                ? (running ? 'Waiting for a first fix…' : 'Not started.')
                : '${c.used} of ${c.fixes} fixes usable, to about '
                    '±${c.medianAccuracyM.toStringAsFixed(0)} m.',
          ),
          const Divider(),
          MetricRow(
            label: 'Your stride, so far',
            note: 'Metres per step',
            value: solvedGain == null
                ? (c == null || c.used < minFixes ? '—' : 'solving…')
                : "${_meanStep(solvedGain!).toStringAsFixed(2)} m",
            numeric: solvedGain != null,
            valueColor: solvedGain == null ? null : colors.statusOk,
          ),
          if (solvedGain == null && running)
            Text(
              'Needs $minFixes good fixes before this means anything.',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: context.mutedColor, letterSpacing: 0),
            ),
          if (history.length > 2) ...[
            const SizedBox(height: Spacing.xs),
            // The convergence is the signal. A stride that is still wandering
            // after 150 m means the walk was not the kind of walk this needs —
            // and that is visible here and nowhere in a single number.
            SizedBox(
              height: 44,
              child: Sparkline(
                series: history,
                color: colors.seriesEstimate,
                filled: true,
              ),
            ),
            Text(
              'Settling down means a good walk. Still wandering means try again.',
              style: theme.textTheme.labelSmall
                  ?.copyWith(color: context.mutedColor, letterSpacing: 0),
            ),
          ],
          if (c != null && solvedGain != null) ...[
            const Divider(),
            MetricRow(
              label: 'Fit residual',
              note: 'After solving the stride, from before',
              value: '${c.similarityFit.rmsM.toStringAsFixed(1)} m '
                  '← ${c.rigidFit.rmsM.toStringAsFixed(1)} m',
            ),
          ],
          if (c != null) ..._warnings(context, c),
        ],
      ),
    );
  }

  List<Widget> _warnings(BuildContext context, GpsComparison c) {
    final theme = Theme.of(context);
    final warnings = <String>[];

    // The fit and the odometers measure the same thing two different ways. A
    // gap between them means one of them is measuring something else — usually
    // a route that doubled back, which inflates the odometer ratio without
    // touching the fit.
    if (c.estimateDistanceM > 0) {
      final odometerRatio = c.truthDistanceM / c.estimateDistanceM;
      final gap = (odometerRatio - c.stepLengthFactor).abs();
      if (gap > 0.1) {
        warnings.add('The two ways of measuring this disagree by '
            '${(100 * gap).round()}%. Usually a route that doubled back on '
            'itself. Walk a straighter one.');
      }
    }

    final drift = c.headingDriftRadPerMin;
    if (drift != null && drift.abs() > 0.02) {
      warnings.add('Heading is drifting at '
          '${(drift * 180 / math.pi).abs().toStringAsFixed(1)}° a minute. No '
          'stride fixes that — meet up more often once inside.');
    }

    if (warnings.isEmpty) return const [];
    return [
      const SizedBox(height: Spacing.sm),
      for (final w in warnings)
        Padding(
          padding: const EdgeInsets.only(top: Spacing.xxs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.warning_amber,
                  size: 15, color: context.appColors.statusDegraded),
              const SizedBox(width: Spacing.xs),
              Expanded(
                child: Text(
                  w,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: context.appColors.statusDegraded),
                ),
              ),
            ],
          ),
        ),
    ];
  }
}

/// The answer, next to the guess it replaces.
///
/// Showing both is the point. "0.74 m per step" is a number with no meaning on
/// its own; "0.74 rather than the 0.68 we were assuming" says exactly what the
/// last ten minutes of walking bought.
class _Result extends StatelessWidget {
  final double solvedStepM;
  final double assumedStepM;
  final double distanceM;

  const _Result({
    required this.solvedStepM,
    required this.assumedStepM,
    required this.distanceM,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;
    final deltaPercent =
        ((solvedStepM - assumedStepM) / assumedStepM * 100).round();

    return AppCard(
      accent: colors.statusOk,
      padding: const EdgeInsets.all(Spacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.check_circle, size: 20, color: colors.statusOk),
              const SizedBox(width: Spacing.xs),
              Text('Measured', style: theme.textTheme.titleSmall),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          Row(
            children: [
              Expanded(
                child: StatTile(
                  label: 'Your step',
                  value: solvedStepM.toStringAsFixed(2),
                  unit: 'm',
                  accent: colors.statusOk,
                ),
              ),
              Expanded(
                child: StatTile(
                  label: 'Was assuming',
                  value: assumedStepM.toStringAsFixed(2),
                  unit: 'm',
                ),
              ),
              Expanded(
                child: StatTile(
                  label: 'Over',
                  value: '${distanceM.round()}',
                  unit: 'm',
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.sm),
          Text(
            deltaPercent.abs() < 2
                ? 'Almost exactly the average, as it turns out. The estimate '
                    'still tightens, because it is now measured rather than '
                    'guessed.'
                : 'Your steps are ${deltaPercent.abs()}% '
                    '${deltaPercent > 0 ? 'longer' : 'shorter'} than the '
                    'average. Over a few hundred metres that is the difference '
                    'between the right room and the wrong one.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
        ],
      ),
    );
  }
}

/// What a Weinberg gain means in metres, for a footfall of typical amplitude.
///
/// The gain itself is a number nobody has intuition for, and "0.61" is not
/// something a user can sanity-check. A step length is: they can see whether it
/// matches the way they walk. Every figure this screen shows goes through here,
/// so the gain never reaches the surface.
double _meanStep(double gain) {
  const typicalAmplitude = 3.5; // m/s^2 peak-to-trough, ordinary walking
  return gain * math.pow(typicalAmplitude, 0.25).toDouble();
}
