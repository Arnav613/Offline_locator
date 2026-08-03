import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../../ble/channel_transport.dart';
import '../../ble/ephemeral_id.dart';
import '../../core/engine_state.dart';
import '../../core/model.dart';
import '../../core/pdr/heading_tracker.dart';
import '../../core/types.dart';
import '../../platform/duty_cycle.dart';
import '../../session/live_session.dart';
import '../../uwb/channel_uwb_transport.dart';
import '../../uwb/uwb_coordinator.dart';
import '../../uwb/uwb_transport.dart';
import '../widgets/tier_chip.dart';
import 'debug_widgets.dart';
import 'track_view.dart';

/// A fixed key so two debug builds recognise each other with no pairing flow.
///
/// **Debug only, and now structurally so.** Real pairing is the QR exchange in
/// `ui/pairing/`, which generates a fresh key per session; this one means every
/// install of this build is in the same session, which is exactly what makes
/// bench testing possible and exactly what must not ship.
///
/// What keeps it out of a release build is that nothing reaches [DebugScreen]
/// without `kDebugMode` — both entry points are in `ui/app.dart` and both are
/// gated on it. Tree shaking then drops this constant with the screen. Do not
/// add a third way in.
final SessionKey _debugSessionKey = SessionKey(
  Uint8List.fromList(sha256.convert(utf8.encode('offline_location/debug')).bytes),
);

/// Live sensors, on-device recording, and the ground-truth marker.
///
/// This is the screen the Phase 1 go/no-go measurement is taken with: start a
/// recording, tap "mark" standing on an identifiable spot, walk a closed loop
/// including a stretch of dancing, return to the same spot and tap "mark" again.
/// Because start and end are the same real place, the displacement between the
/// two marks *is* the accumulated error.
class LiveTab extends StatefulWidget {
  const LiveTab({super.key});

  @override
  State<LiveTab> createState() => _LiveTabState();
}

class _LiveTabState extends State<LiveTab> {
  final LiveSession _session = LiveSession(
    transport: ChannelBleTransport(),
    uwbTransport: ChannelUwbTransport(),
    sessionKey: _debugSessionKey,
  );
  final TextEditingController _label = TextEditingController();

  /// Defaults on: this is the measurement phase, and a reference track you have
  /// to remember to switch on is one that is missing from the walk that turns
  /// out to matter.
  bool _gps = true;

  @override
  void initState() {
    super.initState();
    _session.addListener(_onChange);
  }

  void _onChange() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _session.removeListener(_onChange);
    _session.dispose();
    _label.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = _session.state;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _RecordingControls(
          session: _session,
          label: _label,
          gps: _gps,
          onGpsChanged: (v) => setState(() => _gps = v),
        ),
        if (_session.error != null) ...[
          const SizedBox(height: 12),
          _ErrorCard(message: _session.error!),
        ],
        if (state != null) ...[
          const SizedBox(height: 12),
          _TrackCard(session: _session, state: state),
        ],
        const SizedBox(height: 12),
        _MeasurementCard(session: _session),
        if (state != null) ...[
          const SizedBox(height: 12),
          _GpsCard(session: _session, state: state),
        ],
        const SizedBox(height: 12),
        _LinkCard(session: _session, state: state),
        const SizedBox(height: 12),
        _UwbCard(session: _session, state: state),
        if (state != null) ...[
          const SizedBox(height: 12),
          _RelativeCard(session: _session, state: state),
          const SizedBox(height: 12),
          _LiveStateCard(state: state),
          const SizedBox(height: 12),
          _FrameCheckCard(session: _session),
          const SizedBox(height: 12),
          _SensorHealthCard(session: _session, state: state),
        ],
        const SizedBox(height: 12),
        _BackgroundCard(session: _session),
      ],
    );
  }
}

/// Whether this session will survive the screen going off, and what the duty
/// cycle is doing about battery.
///
/// The first row is the one that matters at bring-up. A session with no wake
/// lock ends a few seconds after the display times out, and the only sign of it
/// afterwards is a log that stops in the middle of a walk — so it is worth being
/// able to read *before* spending an hour recording one.
class _BackgroundCard extends StatelessWidget {
  final LiveSession session;

  const _BackgroundCard({required this.session});

  @override
  Widget build(BuildContext context) {
    final held = session.foregroundServiceRunning;
    final background = session.dutyCycleMode == DutyCycleMode.background;

    return Section(
      title: 'Background',
      rows: [
        (
          'wake lock',
          !session.isRunning
              ? '-'
              : held
                  ? 'held'
                  : 'NOT HELD  <-- screen-off will end the recording'
        ),
        // Reading "background" while looking at this screen would mean the
        // lifecycle wiring is inverted, which is otherwise silent.
        ('duty cycle', background ? 'background (buffered)' : 'interactive'),
        if (session.pendingReorder > 0) ('reorder held', '${session.pendingReorder}'),
        // Non-zero means a gating sensor went quiet for longer than the buffer
        // would wait, and order reached the engine unrestored.
        if (session.outOfOrderReleases > 0)
          (
            'released late',
            '${session.outOfOrderReleases}  <-- a sensor stalled past the holdback'
          ),
      ],
    );
  }
}

class _RecordingControls extends StatelessWidget {
  final LiveSession session;
  final TextEditingController label;

  /// Whether the next recording should run the GNSS truth track.
  final bool gps;
  final ValueChanged<bool> onGpsChanged;

  const _RecordingControls({
    required this.session,
    required this.label,
    required this.gps,
    required this.onGpsChanged,
  });

  @override
  Widget build(BuildContext context) {
    final busy =
        session.status == LiveStatus.starting || session.status == LiveStatus.stopping;
    final running = session.isRunning;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Recording', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              'Everything the engine sees is written to a .olog, so the same '
              'session replays on the laptop through the identical code path.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: label,
              enabled: !running && !busy,
              decoration: const InputDecoration(
                labelText: 'Label',
                hintText: 'A55 pocket, closed loop, dancing 5 min',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
            // Off indoors, where every fix is a wall reflection and the receiver
            // is only costing battery. On outdoors, where it is the only thing
            // that can say what the dead reckoning actually got wrong. Either
            // way it never touches the estimate, so the two kinds of recording
            // stay directly comparable.
            SwitchListTile(
              value: gps,
              onChanged: running || busy ? null : onGpsChanged,
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: const Text('GPS truth track'),
              subtitle: const Text(
                'Records GNSS alongside, as a reference to score against. '
                'Never fed back into the estimate.',
                style: TextStyle(fontSize: 11),
              ),
            ),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: busy
                        ? null
                        : running
                            ? session.stop
                            : () => session.start(label: label.text.trim(), gps: gps),
                    icon: Icon(running ? Icons.stop : Icons.fiber_manual_record),
                    label: Text(running ? 'Stop' : 'Start'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  // One tap, no dialog. A marker's job is to stamp *when* you
                  // were somewhere identifiable, and asking for an east/north
                  // offset first put a keyboard between the tester and the spot
                  // they were standing on — which is exactly the moment the
                  // timestamp has to be taken.
                  child: FilledButton.tonalIcon(
                    onPressed: running ? session.mark : null,
                    icon: const Icon(Icons.place),
                    label: const Text('Mark'),
                  ),
                ),
              ],
            ),
            if (session.logPath != null) ...[
              const SizedBox(height: 12),
              Text(
                session.logPath!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The estimated path, drawn as it happens.
///
/// The one card on this screen that is read at a glance mid-walk. Everything
/// else here is a number that has to be compared against a remembered value;
/// a line that curls, doubles back or fails to close says what went wrong
/// without any arithmetic at all.
class _TrackCard extends StatelessWidget {
  final LiveSession session;
  final EngineState state;

  const _TrackCard({required this.session, required this.state});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final track = session.track;
    final offset = state.misalignmentOffset;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Track', style: theme.textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                  'Metres from the session origin, north up. Orange is footfalls '
                  'the engine judged went nowhere — a knot of it is displacement '
                  'leaking out of standing still. Green is GPS, where there was '
                  'any: the estimate staying inside the band is as good as the '
                  'reference can measure.',
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ),
          ),
          TrackView(
            points: track.points,
            position: state.selfPosition,
            heading: state.selfHeading,
            // Only when the correction is actually steering, so the solid arrow
            // always points the way the line is being extended. While the offset
            // is merely being observed it belongs in the readout below, not on a
            // drawing of what the estimator did.
            travelHeading:
                state.misalignmentActive && offset != null ? state.selfHeading + offset : null,
            sigmaM: state.selfPositionSigma,
            marks: [for (final m in session.marks) m.estimatedPosition],
            truthPoints: session.engine?.gpsTruth.truthInEstimateFrame ?? const [],
            now: state.now,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: Text(
              '${track.lengthM.toStringAsFixed(0)} m traced  ·  '
              '${state.selfPosition.norm.toStringAsFixed(1)} m from origin  ·  '
              '${track.length} pts'
              '${track.thinnings == 0 ? '' : ' at ${track.spacingM.toStringAsFixed(1)} m'}',
              style: theme.textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}

/// UWB ranging, and — far more often — why it is not running.
///
/// Worth its own card despite almost always reading "no radio", because the
/// three states below are otherwise indistinguishable on the readout: no
/// hardware, hardware that never finished the handshake, and hardware that
/// ranged and lost the peer. The first is permanent and fine, the second is a
/// bug, and the third is just someone walking away.
class _UwbCard extends StatelessWidget {
  final LiveSession session;
  final EngineState? state;

  const _UwbCard({required this.session, required this.state});

  @override
  Widget build(BuildContext context) {
    final availability = session.uwbAvailability;
    final uwb = session.uwb;

    final String radio;
    if (availability == null) {
      radio = session.isRunning ? 'checking' : '-';
    } else if (availability.ready) {
      radio = 'ready';
    } else {
      radio = switch (availability.reason) {
        UwbUnavailableReason.noHardware => 'no UWB radio on this device',
        UwbUnavailableReason.unsupportedOs => 'OS too old (needs Android 12+)',
        UwbUnavailableReason.permissionDenied => 'permission denied',
        UwbUnavailableReason.disabled => 'radio disabled',
        null => 'unavailable',
      };
    }

    final peer = state?.peer?.capabilities;
    final self = session.deviceInfo?.capabilities;
    final String pair;
    if (peer == null) {
      pair = 'no peer yet';
    } else if (self == null) {
      pair = '-';
    } else if (self.canRangeWith(peer)) {
      pair = 'both capable, same platform';
    } else if (!peer.hasUwb) {
      pair = 'peer has no UWB';
    } else if (!self.hasUwb) {
      pair = 'this device has no UWB';
    } else {
      pair = 'cross-platform — no iOS/Android UWB interop';
    }

    return Section(
      title: 'UWB',
      rows: [
        ('radio', radio),
        ('pair', pair),
        (
          'state',
          switch (uwb?.state) {
            null => '-',
            UwbCoordinatorState.inactive => 'inactive',
            UwbCoordinatorState.waitingForLink => 'waiting for the link',
            UwbCoordinatorState.handshaking => 'handshaking',
            UwbCoordinatorState.ranging => 'ranging',
            // Distinguished from "inactive" on purpose: this one means it tried
            // and gave up, which is the state worth investigating.
            UwbCoordinatorState.failed => 'gave up for this connection',
          }
        ),
        if (uwb != null && uwb.sessionsStarted > 0)
          ('sessions', '${uwb.sessionsStarted} started'),
        if (uwb != null && uwb.fixes > 0) ('fixes', '${uwb.fixes}'),
        if (state?.stats.uwbFixes != null && state!.stats.uwbFixes > 0)
          ('fused', '${state!.stats.uwbFixes}'),
      ],
    );
  }
}

/// exist to catch that before the walk rather than after it.
/// Dead reckoning scored against GPS, live.
///
/// The value of having this on screen rather than only in the log is that it
/// fails loudly *while there is still time to do something about it*. Every way
/// this measurement can be silently worthless — no permission, no sky, fixes
/// stamped on the wrong clock, a receiver reporting 40 m accuracy — looks
/// identical afterwards to a walk that simply had no GPS. The first two rows
/// exist to catch that before the walk rather than after it.
class _GpsCard extends StatelessWidget {
  final LiveSession session;
  final EngineState state;

  const _GpsCard({required this.session, required this.state});

  @override
  Widget build(BuildContext context) {
    final c = state.gpsComparison;
    final skew = state.gpsClockSkew;
    final fixes = state.stats.gpsSamples;
    final capable = session.deviceInfo?.capabilities.hasGps ?? true;

    String health;
    if (!session.gpsRequested) {
      health = 'switched off for this recording';
    } else if (!capable) {
      health = 'unavailable — permission denied or receiver off';
    } else if (fixes == 0) {
      health = session.isRunning ? 'waiting for first fix' : 'no fixes';
    } else {
      health = '$fixes fixes';
    }

    return Section(
      title: 'GPS truth',
      rows: [
        ('receiver', health),
        (
          // The check that catches the one failure invisible in every other
          // reading. Fixes stamped on the wall clock instead of the sensor clock
          // still look like plausible increasing numbers, and put the reference
          // track days away from the walk it is scoring.
          'clock skew',
          skew == null
              ? '-'
              : skew.inSeconds.abs() < 5
                  ? '${skew.inMilliseconds} ms  (ok)'
                  : '${skew.inSeconds} s  <-- NOT the sensor clock'
        ),
        if (c == null)
          (
            'comparison',
            fixes == 0
                ? 'needs fixes'
                : 'needs two usable fixes and a few metres of walking'
          ),
        if (c != null) ...[
          (
            'usable',
            '${c.used}/${c.fixes}  (median +/-${c.medianAccuracyM.toStringAsFixed(0)} m)'
          ),
          // The honest total error: what is left once the frame offset — which
          // was never knowable and is not a mistake — has been taken out.
          (
            'error vs GPS',
            '${c.rigidFit.rmsM.toStringAsFixed(1)} m rms, '
                '${c.p95ErrorM.toStringAsFixed(1)} m p95, '
                'now ${c.currentErrorM.toStringAsFixed(1)} m'
          ),
          // Which of the two things went wrong, by the test that works on any
          // route: if letting one constant move collapses the residual, the
          // stride was miscalibrated and nothing else is.
          (
            'step length',
            '${c.stepLengthFactor.toStringAsFixed(3)}x  '
                '(${c.estimateDistanceM.toStringAsFixed(0)} m walked vs '
                '${c.truthDistanceM.toStringAsFixed(0)} m real)'
          ),
          (
            'left after that',
            '${c.similarityFit.rmsM.toStringAsFixed(1)} m rms'
                '${c.similarityFit.rmsM < c.rigidFit.rmsM * 0.6 ? '  <- stride, then' : ''}'
          ),
          // Shape of what is left. Deliberately not labelled heading/distance:
          // on a closed loop a short stride reads as cross-track too.
          (
            'across / along',
            '${c.crossTrackRmsM.toStringAsFixed(1)} m / '
                '${c.alongTrackRmsM.toStringAsFixed(1)} m'
          ),
          (
            // A constant offset is harmless; the frame's yaw origin was always
            // arbitrary. A drifting one is unbounded error.
            'heading drift',
            c.headingDriftRadPerMin == null
                ? 'needs ~3 min of walking'
                : '${degrees(c.headingDriftRadPerMin!).toStringAsFixed(2)} deg/min'
                    '  (${c.windows.length} windows)'
          ),
          (
            'frame offset',
            '${degrees(c.rigidFit.rotationRad).toStringAsFixed(0)} deg from track'
                '  (r ${c.rigidFit.coherence.toStringAsFixed(2)}'
                '${c.rigidFit.coherence < 0.8 ? ' — weak' : ''})'
          ),
          (
            // Same quantity measured a completely different way. Agreement is
            // strong evidence both are right; the gap between them is the carry
            // angle, which is otherwise very hard to observe.
            'from course',
            c.courseOffsetRad == null
                ? 'needs fixes taken while moving'
                : '${degrees(c.courseOffsetRad!).toStringAsFixed(0)} deg '
                    '(r ${c.courseOffsetConcentration.toStringAsFixed(2)})'
          ),
        ],
      ],
    );
  }
}

/// The go/no-go measurement, live.
class _MeasurementCard extends StatelessWidget {
  final LiveSession session;

  const _MeasurementCard({required this.session});

  @override
  Widget build(BuildContext context) {
    final drift = session.closedLoopDriftM;
    final bearing = session.bearingErrorRad;
    final interval = session.markedInterval;
    final marks = session.marks;

    return Section(
      title: 'Closed loop',
      rows: [
        ('marks', '${marks.length}'),
        (
          'elapsed',
          session.elapsed == Duration.zero
              ? '-'
              : formatDuration(session.elapsed)
        ),
        (
          'between marks',
          interval == null ? 'need two marks' : formatDuration(interval)
        ),
        (
          // Same physical spot at both ends, so this is the accumulated error
          // outright — no modelling, no assumptions.
          'drift',
          drift == null
              ? 'mark the start, walk the loop, mark the end'
              : '${drift.toStringAsFixed(1)} m'
        ),
        (
          // The measurement drift cannot make. Rotating a trajectory does not
          // change any distance in it, so a phone carried ninety degrees off —
          // or a frame mirrored east for west — scores a perfect drift figure.
          //
          // Reading it needs the real displacement between two marks, which this
          // screen no longer asks for. Say so plainly rather than leaving a row
          // that waits forever for a condition nothing can now satisfy: score
          // bearing on the laptop, where the route is known.
          'bearing error',
          bearing == null
              ? 'not from marks — replay the log against its route'
              : '${degrees(bearing).toStringAsFixed(0)} deg'
        ),
        if (marks.length >= 2)
          ('steps between', '${marks.last.stepCount - marks.first.stepCount}'),
      ],
    );
  }
}

class _LiveStateCard extends StatelessWidget {
  final EngineState state;

  const _LiveStateCard({required this.state});

  @override
  Widget build(BuildContext context) {
    return Section(
      title: 'Dead reckoning',
      rows: [
        ('motion', state.motionState.name),
        (
          'steps',
          '${state.stepCount} detected, ${state.displacingSteps} counted as travel'
        ),
        (
          'travel axis',
          state.travelCoherence == null
              ? 'no dominant direction'
              : 'coherence ${state.travelCoherence!.toStringAsFixed(2)}'
        ),
        // Which way *along* that axis. While this reads unresolved the carry
        // angle below is not converging slowly, it is being fed nothing at all,
        // and the two are indistinguishable from the confidence figure alone.
        (
          'travel direction',
          state.travelSkew == null
              ? 'no skew yet'
              : '${state.travelDirectionResolved ? "resolved" : "UNRESOLVED"}'
                  '  (skew ${state.travelSkew!.toStringAsFixed(2)})'
        ),
        // The number to watch on a pocket walk. Stand the phone in a trouser
        // pocket and this should settle near the angle between the phone and the
        // way you are walking, and hold there. If it wanders, the correction is
        // not ready to be switched on.
        (
          'carry offset',
          state.misalignmentOffset == null
              ? 'not determined yet'
              : '${degrees(state.misalignmentOffset!).toStringAsFixed(0)} deg  '
                  '(r ${state.misalignmentConfidence.toStringAsFixed(2)}, '
                  '${state.misalignmentActive ? "steering" : "observing"})'
        ),
        if (state.carryChanges > 0)
          ('carry moved', '${state.carryChanges}x this session'),
        ('position', state.selfPosition.toString()),
        (
          'heading',
          '${degrees(state.selfHeading).toStringAsFixed(0)} deg'
              '${state.headingConfident ? "" : "  (low confidence)"}'
        ),
        (
          'heading sigma',
          state.selfHeadingSigma.isFinite
              ? '+/- ${degrees(state.selfHeadingSigma).toStringAsFixed(1)} deg'
              : 'unknown (no absolute fix yet)'
        ),
        ('position sigma', '+/- ${state.selfPositionSigma.toStringAsFixed(1)} m'),
      ],
    );
  }
}

/// Checks that the native adapters agree with the conventions the engine assumes.
///
/// Worth having on screen rather than in a test, because the two things it
/// catches are invisible in the data and identical to plausible physics:
///
///  * a quaternion applied the wrong way round — world gravity stays at +9.8 on
///    a flat phone either way, and only diverges once the phone is tilted;
///  * a magnetometer sign or frame flip — the dip comes out negated, which the
///    gate rejects as `badInclination` on every sample, and that is
///    indistinguishable on the readout from an honestly hostile room.
///
/// Hold the phone still and tilt it: world gravity must stay near (0, 0, +9.8)
/// and the dip must stay near the local value (roughly +65 deg in northern
/// Europe, negative in the southern hemisphere).
class _FrameCheckCard extends StatelessWidget {
  final LiveSession session;

  const _FrameCheckCard({required this.session});

  @override
  Widget build(BuildContext context) {
    final engine = session.engine;
    final attitude = engine?.lastAttitude?.attitude;
    final imu = engine?.lastImu;
    final mag = engine?.lastMag;

    String gravityRow;
    if (attitude == null || imu == null) {
      gravityRow = 'waiting for attitude';
    } else {
      final world = attitude.rotate(imu.accel);
      final tilt = degrees(math.atan2(
        math.sqrt(world.x * world.x + world.y * world.y),
        world.z,
      ));
      gravityRow = '${world.z.toStringAsFixed(2)} m/s2 up, '
          '${tilt.abs().toStringAsFixed(1)} deg off vertical';
    }

    String dipRow = 'waiting for magnetometer';
    String northRow = '-';
    String strengthRow = '-';
    if (attitude != null && mag != null) {
      final field = HeadingTracker.correctedField(mag);
      final world = attitude.rotate(field);
      final horizontal = math.sqrt(world.x * world.x + world.y * world.y);
      strengthRow = '${field.norm.toStringAsFixed(1)} uT'
          '${mag.bias == null ? "" : "  (bias ${mag.bias!.norm.toStringAsFixed(1)})"}';
      dipRow = '${degrees(math.atan2(-world.z, horizontal)).toStringAsFixed(1)} deg';
      northRow = '${degrees(math.atan2(world.x, world.y)).toStringAsFixed(0)} deg '
          'in the platform frame';
    }

    return Section(
      title: 'Frame check',
      rows: [
        ('world gravity', gravityRow),
        ('field strength', strengthRow),
        ('dip', dipRow),
        ('magnetic north', northRow),
      ],
    );
  }
}

class _SensorHealthCard extends StatelessWidget {
  final LiveSession session;
  final EngineState state;

  const _SensorHealthCard({required this.session, required this.state});

  @override
  Widget build(BuildContext context) {
    final s = state.stats;
    final rate = session.imuRateHz;
    final accept = s.magAcceptRate;
    final info = session.deviceInfo;

    return Section(
      title: 'Sensors',
      rows: [
        if (info != null) ('device', '${info.device}  ${info.osVersion}'),
        if (info != null)
          (
            'capabilities',
            'uwb ${info.capabilities.hasUwb ? "yes" : "no"}, '
                'baro ${info.capabilities.hasBarometer ? "yes" : "no"}'
          ),
        (
          // Android quietly delivers slower than requested once the screen is
          // off, and a halved rate changes step timing.
          'imu rate',
          rate == null ? '-' : '${rate.toStringAsFixed(1)} Hz'
        ),
        ('imu / att / mag', '${s.imuSamples} / ${s.attitudeSamples} / ${s.magSamples}'),
        // A stall is invisible in the rate: 35 s of nothing inside a two-minute
        // recording still averages 89.7 Hz, which reads as merely slow. Shown
        // only once it is well past a sample period, so the normal case stays
        // quiet — fifteen of sixteen sessions on 2026-08-02 peaked at 8 ms.
        if (s.largestImuGap > 500000)
          (
            'longest gap',
            '${(s.largestImuGap / kMicrosPerSecond).toStringAsFixed(1)} s'
                '  <-- sensors stopped delivering'
          ),
        (
          'mag gate',
          accept == null ? '-' : '${(accept * 100).toStringAsFixed(1)}% accepted'
        ),
        // The reason matters more than the rate, because one of the reasons is
        // something the tester can walk away from.
        (
          'mag verdict',
          state.magGate == MagGateResult.deviceMagnet
              ? 'MAGNET ON PHONE — move watch/case'
              : state.magGate.name
        ),
        ('baro', state.selfCapabilities.hasBarometer ? '${s.baroSamples}' : 'absent'),
        ('events recorded', '${session.eventsRecorded}'),
        if (session.droppedSamples > 0)
          ('dropped', '${session.droppedSamples}  <-- native buffer overran'),
        if (s.outOfOrderEvents > 0)
          ('out of order', '${s.outOfOrderEvents}  <-- check the sensor clock'),
      ],
    );
  }
}

class _ErrorCard extends StatelessWidget {
  final String message;

  const _ErrorCard({required this.message});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, color: scheme.onErrorContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Text(message, style: TextStyle(color: scheme.onErrorContainer)),
            ),
          ],
        ),
      ),
    );
  }
}

double degrees(double radians) => radians * 180 / math.pi;

String formatDuration(Duration d) {
  final m = d.inMinutes;
  final s = d.inSeconds % 60;
  return m == 0 ? '${s}s' : '${m}m ${s}s';
}

/// The relative estimate, and the two corrections the user has to supply.
///
/// The answer the whole app exists to produce, plus enough of the filter's
/// internals to tell a good answer from a confident one. Read in this order:
///
///   1. **anchor** — until something has tied the two frames together there is
///      no estimate at all, only a prior, and the vector row says so rather than
///      showing the origin.
///   2. **frame offset** — the rotation between the two phones' ideas of north.
///      Wide here means the arrow is guesswork however tight the distance is.
///   3. **sigma** against the distance. Being 8 m out at 50 m is a usable
///      bearing; the same error at 10 m is not.
///
/// The two buttons are the corrections themselves. Both are deliberately manual:
/// the detector below them can propose, but declaring "we are in the same place"
/// on a wrong guess writes a tight, wrong estimate that nothing downstream ever
/// catches.
class _RelativeCard extends StatelessWidget {
  final LiveSession session;
  final EngineState state;

  const _RelativeCard({required this.session, required this.state});

  static String _deg(double radians) =>
      '${(radians * 180 / math.pi).toStringAsFixed(1)}°';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final d = state.distanceM;
    final held = state.rendezvousHeldFor;
    final stats = state.stats;
    final linked = state.tier == RangingTier.linked ||
        state.tier == RangingTier.ranged ||
        state.tier == RangingTier.global;
    final global = state.globalRelative;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Section(
          title: 'relative estimate',
          rows: [
            (
              'vector to peer',
              d == null
                  ? 'not anchored — no rendezvous yet'
                  : '${d.toStringAsFixed(1)} m  at ${_deg(state.bearingRad!)}'
            ),
            (
              'uncertainty',
              state.relativeSigmaM.isFinite
                  ? '±${state.relativeSigmaM.toStringAsFixed(1)} m'
                      '  · cone ${_deg(state.uncertaintyConeRad)}'
                  : '—'
            ),
            (
              'frame offset',
              '${_deg(state.frameOffsetRad)}'
                  '  ±${_deg(state.frameOffsetSigmaRad)}'
            ),
            // The two solutions, side by side. Which one is on screen is the
            // tier; what the other one says at the same moment is the only free
            // measurement of drift there is.
            (
              'source',
              global == null
                  ? 'dead reckoning  (peer fixes ${stats.peerGpsFixes})'
                  : 'GNSS  · fix ±${global.worstAccuracyM.toStringAsFixed(0)} m'
                      '  · north ${_deg(global.frameRotationRad)}'
                      ' ±${_deg(global.frameRotationSigmaRad)}'
            ),
            if (global != null)
              (
                'dead reckoning says',
                state.fusionRelativePosition == null
                    ? 'not anchored'
                    : '${state.fusionRelativePosition!.norm.toStringAsFixed(1)} m'
                        '  · ${state.fusionDriftM!.toStringAsFixed(1)} m adrift'
              ),
            (
              'last correction',
              state.lastFusionUpdate?.name ?? 'none',
            ),
            (
              'since rendezvous',
              state.timeSinceRendezvous == null
                  ? 'never'
                  : '${state.timeSinceRendezvous!.inSeconds} s'
                      '  (${stats.rendezvousResets} total)'
            ),
            ('walk-together fixes', '${stats.walkTogetherFixes}'),
            if (stats.peerDiscontinuities > 0)
              ('peer gaps', '${stats.peerDiscontinuities}'),
            if (state.relativeAltitudeM != null)
              ('altitude', '${state.relativeAltitudeM!.toStringAsFixed(1)} m'),
          ],
        ),
        if (state.syncNudge) ...[
          const SizedBox(height: 8),
          Text(
            'Uncertainty past ${state.relativeSigmaM.toStringAsFixed(0)} m — '
            'meet up to reset it.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.tertiary),
          ),
        ],
        if (state.rendezvousProposed) ...[
          const SizedBox(height: 8),
          Text(
            'You look like you are standing together.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: theme.colorScheme.primary),
          ),
        ] else if (held != null) ...[
          const SizedBox(height: 8),
          Text(
            'Standing together for ${held.inSeconds} s…',
            style: theme.textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: FilledButton.tonal(
                onPressed: linked
                    ? () => session.act(UserAction.rendezvous)
                    : null,
                child: const Text("We're together"),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              // A rendezvous pins position and says nothing about north, which
              // is why this exists as a second, separate button rather than
              // being folded into the first.
              child: OutlinedButton(
                onPressed: linked
                    ? () => session.act(state.walkingTogether
                        ? UserAction.walkTogetherEnd
                        : UserAction.walkTogetherStart)
                    : null,
                child: Text(state.walkingTogether
                    ? 'Stop walking together'
                    : 'Walk together'),
              ),
            ),
          ],
        ),
        if (state.walkingTogether) ...[
          const SizedBox(height: 8),
          Text(
            'Walk side by side for at least 5 m each, then stop. Shorter than '
            'that and the angle between the two paths is mostly noise, and the '
            'window is refused.',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ],
    );
  }
}

/// The BLE link, in the order the questions get asked while standing in a room
/// wondering why it is not working: is the radio even usable, has it found
/// anything, is a link up, and are packets actually crossing it.
class _LinkCard extends StatelessWidget {
  final LiveSession session;
  final EngineState? state;

  const _LinkCard({required this.session, this.state});

  @override
  Widget build(BuildContext context) {
    final link = session.link;
    final availability = session.bleAvailability;
    final peer = state?.peer;

    // "Connected but silent" is the failure this card exists to make visible.
    // A link that comes up and delivers nothing looks identical to a peer
    // standing still, and is usually a missing notification subscription.
    final received = link?.packetsReceived ?? 0;
    final rejected = link?.packetsRejected ?? 0;

    return Section(
      title: 'BLE link',
      trailing: state == null ? null : TierChip(tier: state!.tier),
      rows: [
        (
          'radio',
          availability == null
              ? (session.isRunning ? 'starting' : 'not started')
              : availability.ready
                  ? 'ready${availability.canAdvertise ? '' : ' (scan only)'}'
                  : 'unavailable — ${availability.reason?.name ?? 'unknown'}'
        ),
        ('phase', link?.phase.name ?? '—'),
        ('role', link?.role?.name ?? 'unassigned'),
        ('packets sent', '${link?.packetsSent ?? 0}'),
        (
          'packets received',
          rejected == 0 ? '$received' : '$received  ($rejected rejected)',
        ),
        ('reconnects', '${link?.reconnects ?? 0}'),
        ('rssi', state?.rssi == null ? '—' : '${state!.rssi} dBm'),
        (
          'rssi smoothed',
          state?.bleRssiSmoothed == null
              ? '—'
              : '${state!.bleRssiSmoothed!.toStringAsFixed(0)} dBm'
                  '  (spread ${state!.bleRssiSpreadDb?.toStringAsFixed(1) ?? '—'} dB)',
        ),
        (
          // Null most of the time, and that is the gate working rather than a
          // fault: an unstable window is refused rather than averaged.
          'ble range',
          state?.bleRangeM == null
              ? '— (refused)'
              : '${state!.bleRangeM!.toStringAsFixed(1)} m'
                  '  ±${state!.bleRangeSigmaM!.toStringAsFixed(1)}',
        ),
        (
          'ble updates',
          '${state?.stats.bleRangeUpdates ?? 0} applied'
              ', ${state?.stats.autoTogetherResets ?? 0} auto-reset',
        ),
        if (peer != null) ...[
          (
            'peer position',
            '${peer.position.x.toStringAsFixed(1)}, '
                '${peer.position.y.toStringAsFixed(1)} m'
                '  (±${peer.positionSigma.toStringAsFixed(1)})'
          ),
          ('peer heading', '${(peer.heading * 180 / math.pi).round()}°'),
          ('peer motion', peer.motionState.name),
          (
            'peer device',
            '${peer.capabilities.platform}'
                '${peer.capabilities.hasUwb ? ' · uwb' : ''}'
                '${peer.capabilities.hasBarometer ? ' · baro' : ''}'
          ),
        ],
      ],
    );
  }
}
