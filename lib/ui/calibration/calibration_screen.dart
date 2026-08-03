import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/pdr/pdr_config.dart';
import '../../core/truth/gps_truth.dart';
import '../../session/live_session.dart';
import '../../session/paired_session.dart';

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

  /// Set once the walk has been stopped, so the result is read from a settled
  /// recording rather than from a fit that is still moving.
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _walk.addListener(_onChange);
  }

  void _onChange() {
    if (mounted) setState(() {});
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
    final comparison = _walk.state?.gpsComparison;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Calibration walk'),
        actions: [
          TextButton(
            onPressed: _skip,
            child: const Text('Skip'),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text(
              _finished ? 'How that went' : 'Outside, before you go in',
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              _finished
                  ? 'This is how long your steps actually are. It is used for '
                      'the rest of the night.'
                  : 'Walk about 200 m at your normal pace with the phone in '
                      'your hand. Straight down a street and back beats a loop '
                      'round a block — a loop that comes back to its start '
                      'closes just as neatly whatever your stride was, so it '
                      'says less about it.',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.hintColor),
            ),
            const SizedBox(height: 24),
            _Readout(
              distanceM: _distanceM,
              comparison: comparison,
              solvedGain: _solvedGain,
              running: _walk.isRunning,
              minFixes: _minFixes,
            ),
            if (_walk.error != null) ...[
              const SizedBox(height: 16),
              Text(_walk.error!,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.error)),
            ],
            const SizedBox(height: 24),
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
            icon: const Icon(Icons.play_arrow),
            label: const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('Start walking'),
            ),
          )
        else
          FilledButton.icon(
            onPressed: _stop,
            icon: const Icon(Icons.stop),
            label: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(_longEnough ? 'Done' : 'Stop early'),
            ),
          ),
        if (_walk.isRunning && !_longEnough) ...[
          const SizedBox(height: 12),
          Text(
            'Keep going — ${(StepCalibration.minUsefulDistanceM - _distanceM).round()} m '
            'more before the number means much.',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
          ),
        ],
      ];
    }

    final gain = _solvedGain;
    if (gain == null || !_longEnough) {
      return [
        Text(
          gain == null
              ? 'No usable GPS on that walk. That normally means it happened '
                  'indoors or under cover — the estimator still works, it is '
                  'just running on an assumed stride.'
              : 'That walk was too short to trust. It has been kept, but not '
                  'applied.',
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.error),
        ),
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _retry,
          child: const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('Try again'),
          ),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: _skip,
          child: const Text('Carry on with an assumed stride'),
        ),
      ];
    }

    return [
      FilledButton(
        onPressed: _accept,
        child: const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Text('Use this'),
        ),
      ),
      const SizedBox(height: 8),
      TextButton(
        onPressed: _retry,
        child: const Text('Walk again'),
      ),
    ];
  }

  Future<void> _start() async {
    setState(() => _finished = false);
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

/// The live numbers. Deliberately shows what the fit is standing on — fixes and
/// ground covered — next to what it concluded, because the conclusion is only
/// as good as those and a stride quoted to three decimals off nine fixes is the
/// most confidently wrong thing this screen could display.
class _Readout extends StatelessWidget {
  final double distanceM;
  final GpsComparison? comparison;
  final double? solvedGain;
  final bool running;
  final int minFixes;

  const _Readout({
    required this.distanceM,
    required this.comparison,
    required this.solvedGain,
    required this.running,
    required this.minFixes,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = comparison;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text('${distanceM.round()}',
                    style: theme.textTheme.displaySmall),
                const SizedBox(width: 6),
                Text('m walked', style: theme.textTheme.bodyMedium),
              ],
            ),
            const SizedBox(height: 16),
            _Row(
              label: 'GPS',
              value: c == null
                  ? (running ? 'waiting for a fix…' : 'not started')
                  : '${c.used} of ${c.fixes} fixes usable · '
                      '±${c.medianAccuracyM.toStringAsFixed(0)} m',
            ),
            _Row(
              label: 'Your stride',
              value: solvedGain == null
                  ? (c == null || c.used < minFixes
                      ? 'needs $minFixes good fixes'
                      : 'solving…')
                  : '${_meanStep(solvedGain!).toStringAsFixed(2)} m per step',
            ),
            if (c != null && solvedGain != null)
              _Row(
                label: 'Fit residual',
                value: '${c.similarityFit.rmsM.toStringAsFixed(1)} m, '
                    'from ${c.rigidFit.rmsM.toStringAsFixed(1)} m',
              ),
            if (c != null) ..._warnings(context, c),
          ],
        ),
      ),
    );
  }

  /// What the gain means in metres, for a footfall of typical amplitude.
  ///
  /// The Weinberg gain itself is a number nobody has intuition for, and "0.61"
  /// is not something a user can sanity-check. A step length is: they can see
  /// whether it matches the way they walk.
  double _meanStep(double gain) {
    const typicalAmplitude = 3.5; // m/s^2 peak-to-trough, ordinary walking
    return gain * math.pow(typicalAmplitude, 0.25).toDouble();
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
      const SizedBox(height: 12),
      for (final w in warnings)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('· $w',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.error)),
        ),
    ];
  }
}

class _Row extends StatelessWidget {
  final String label;
  final String value;

  const _Row({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(label,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.hintColor)),
          ),
          Expanded(child: Text(value, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}
