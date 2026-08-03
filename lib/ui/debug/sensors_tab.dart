import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/engine_state.dart';
import '../../core/pdr/heading_tracker.dart';
import '../../core/types.dart';
import '../../session/live_session.dart';
import '../design/design.dart';
import 'debug_widgets.dart';
import 'session_history.dart';

/// Is the hardware actually delivering, and does the frame make physical sense.
///
/// Both of these used to be cards buried two thirds of the way down a
/// thousand-line scroll, rendered as label/value text — including the two rows
/// that matter most, which appended `<-- sensors stopped delivering` and
/// `<-- check the sensor clock` to a number. A warning that has to be *read* is
/// a warning that gets missed on a phone held at arm's length while walking.
///
/// Everything here is a health state with a colour and a dot, and the frame
/// check is stated as pass or fail against what the physics says it should be
/// rather than as four numbers to compare against remembered ones.
class SensorsTab extends StatelessWidget {
  final LiveSession session;
  final SessionHistory history;

  const SensorsTab({super.key, required this.session, required this.history});

  @override
  Widget build(BuildContext context) {
    final state = session.state;
    if (state == null) {
      return const EmptyState(
        icon: Icons.sensors,
        title: 'No session running',
        message: 'Start one on the Live tab to see what the hardware is doing.',
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(
          Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
      children: [
        const SectionHeader(title: 'Device'),
        _Device(session: session, state: state),
        const SectionGap(),
        const SectionHeader(
          title: 'Delivery',
          subtitle: 'What the OS is actually handing over.',
        ),
        _Delivery(session: session, state: state, history: history),
        const SectionGap(),
        const SectionHeader(
          title: 'Frame check',
          subtitle: 'Whether the rotated sensor frame agrees with physics.',
        ),
        _FrameCheck(session: session),
      ],
    );
  }
}

/// What this phone has, as a supported/unsupported matrix.
///
/// Absence is drawn in its own neutral colour throughout, never in red: most
/// mid-range Android has no barometer and no UWB, and nothing is wrong with
/// that. Colouring it as a fault is how a diagnostic screen teaches you to
/// ignore it.
class _Device extends StatelessWidget {
  final LiveSession session;
  final EngineState state;

  const _Device({required this.session, required this.state});

  @override
  Widget build(BuildContext context) {
    final info = session.deviceInfo;
    final caps = state.selfCapabilities;

    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (info != null) ...[
            MetricRow(
              label: 'Hardware',
              value: info.device,
              numeric: false,
              note: info.osVersion,
            ),
            const Divider(),
          ],
          Wrap(
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: [
              _Capability(label: 'UWB', present: caps.hasUwb),
              _Capability(label: 'Barometer', present: caps.hasBarometer),
              _Capability(label: 'Magnetometer', present: caps.hasMagnetometer),
              _Capability(label: 'Gyroscope', present: caps.hasGyroscope),
              _Capability(label: 'GNSS', present: caps.hasGps),
            ],
          ),
        ],
      ),
    );
  }
}

class _Capability extends StatelessWidget {
  final String label;
  final bool present;

  const _Capability({required this.label, required this.present});

  @override
  Widget build(BuildContext context) {
    final colour = present
        ? context.appColors.statusOk
        : context.appColors.statusUnsupported;
    return Container(
      padding: const EdgeInsets.symmetric(
          horizontal: Spacing.xs, vertical: Spacing.xxs),
      decoration: BoxDecoration(
        color: colour.withValues(alpha: 0.12),
        borderRadius: Radii.pillRadius,
        border: Border.all(color: colour.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(present ? Icons.check : Icons.remove, size: 12, color: colour),
          const SizedBox(width: Spacing.xxs),
          Text(
            label,
            style: AppTextStyles.overline
                .copyWith(color: colour, letterSpacing: 0.4),
          ),
        ],
      ),
    );
  }
}

/// Rates, gaps, drops and the magnetometer gate.
class _Delivery extends StatelessWidget {
  final LiveSession session;
  final EngineState state;
  final SessionHistory history;

  const _Delivery({
    required this.session,
    required this.state,
    required this.history,
  });

  /// The rate the IMU is requested at. Below a fraction of it, step timing
  /// starts to change — which is a silent accuracy loss rather than a failure.
  static const double _expectedImuHz = 100;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final s = state.stats;
    final rate = session.imuRateHz;
    final accept = s.magAcceptRate;

    // Android quietly delivers slower than requested once the screen is off,
    // and a halved rate changes step timing.
    final rateHealth = rate == null
        ? HealthStatus.unknown
        : rate < _expectedImuHz * 0.5
            ? HealthStatus.dead
            : rate < _expectedImuHz * 0.8
                ? HealthStatus.degraded
                : HealthStatus.ok;

    // A stall is invisible in the rate: 35 s of nothing inside a two-minute
    // recording still averages 89.7 Hz, which reads as merely slow. Flagged
    // only once it is well past a sample period, so the normal case stays quiet
    // — fifteen of sixteen sessions on 2026-08-02 peaked at 8 ms.
    final gapSeconds = s.largestImuGap / kMicrosPerSecond;
    final gapBad = s.largestImuGap > 500000;

    return Column(
      children: [
        AppCard(
          child: Column(
            children: [
              StatusRow(
                status: rateHealth,
                label: 'IMU rate',
                detail: rate == null
                    ? 'No samples yet.'
                    : '${rate.toStringAsFixed(1)} Hz'
                        '${rateHealth == HealthStatus.ok ? '' : ' — slower than requested. Step timing suffers.'}',
                trailing: SizedBox(
                  width: 70,
                  height: 24,
                  child: Sparkline(
                    series: history.imuRate,
                    color: colors.statusOk,
                    windowSeconds: 120,
                  ),
                ),
              ),
              const Divider(),
              StatusRow(
                status: gapBad ? HealthStatus.dead : HealthStatus.ok,
                label: 'Longest gap',
                detail: gapBad
                    ? '${gapSeconds.toStringAsFixed(1)} s — the sensors stopped '
                        'delivering. Everything downstream of that is guesswork.'
                    : '${(gapSeconds * 1000).toStringAsFixed(0)} ms. Normal.',
              ),
              const Divider(),
              StatusRow(
                status: session.droppedSamples > 0
                    ? HealthStatus.degraded
                    : HealthStatus.ok,
                label: 'Dropped samples',
                detail: session.droppedSamples > 0
                    ? '${session.droppedSamples} — the native buffer overran.'
                    : 'None.',
              ),
              const Divider(),
              StatusRow(
                // Out-of-order events are survivable by design but always mean
                // the platform clock is doing something it should not.
                status: s.outOfOrderEvents > 0
                    ? HealthStatus.degraded
                    : HealthStatus.ok,
                label: 'Out of order',
                detail: s.outOfOrderEvents > 0
                    ? '${s.outOfOrderEvents} — check the sensor clock.'
                    : 'None.',
              ),
            ],
          ),
        ),
        const CardGap(),
        AppCard(
          child: Column(
            children: [
              StatusRow(
                // The reason matters more than the rate, because one of the
                // reasons is something the tester can walk away from.
                status: switch (state.magGate) {
                  MagGateResult.deviceMagnet => HealthStatus.dead,
                  MagGateResult.accepted => HealthStatus.ok,
                  _ => HealthStatus.degraded,
                },
                label: 'Magnetometer gate',
                detail: state.magGate == MagGateResult.deviceMagnet
                    ? 'A magnet is riding with the phone — a watch, a case, a '
                        'car mount. Move it. Nothing else fixes this.'
                    : '${state.magGate.name}'
                        '${accept == null ? '' : ', ${(accept * 100).toStringAsFixed(0)}% of samples accepted'}.',
                trailing: SizedBox(
                  width: 70,
                  height: 24,
                  child: Sparkline(
                    series: history.magRate,
                    color: colors.tierGlobal,
                    windowSeconds: 120,
                  ),
                ),
              ),
              const Divider(),
              MetricRow(
                label: 'Samples',
                note: 'imu / attitude / mag',
                value: '${s.imuSamples} / ${s.attitudeSamples} / '
                    '${s.magSamples}',
              ),
              MetricRow(
                label: 'Barometer',
                value: state.selfCapabilities.hasBarometer
                    ? '${s.baroSamples}'
                    : 'absent',
                numeric: state.selfCapabilities.hasBarometer,
              ),
              MetricRow(
                label: 'Events recorded',
                value: '${session.eventsRecorded}',
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Does the rotated frame agree with the physical world.
///
/// Gravity should be one g straight up and the field should have the local
/// magnitude and dip. When any of those is wrong, the attitude quaternion or
/// the axis convention is wrong, and every heading downstream of it is wrong in
/// a way that looks like ordinary drift. That is the single hardest class of
/// bug in this app to identify from the outside — hence stating each one as a
/// verdict rather than as a number to compare against a remembered one.
class _FrameCheck extends StatelessWidget {
  final LiveSession session;

  const _FrameCheck({required this.session});

  /// Earth's field, roughly, anywhere. Well outside this and something
  /// ferromagnetic is nearby.
  static const double _minFieldUt = 25;
  static const double _maxFieldUt = 65;

  @override
  Widget build(BuildContext context) {
    final engine = session.engine;
    final attitude = engine?.lastAttitude?.attitude;
    final imu = engine?.lastImu;
    final mag = engine?.lastMag;

    final rows = <Widget>[];

    if (attitude == null || imu == null) {
      rows.add(const StatusRow(
        status: HealthStatus.unknown,
        label: 'Gravity',
        detail: 'Waiting for attitude.',
      ));
    } else {
      final world = attitude.rotate(imu.accel);
      final tilt = degrees(math.atan2(
        math.sqrt(world.x * world.x + world.y * world.y),
        world.z,
      )).abs();
      // Gravity in the world frame should be almost entirely vertical. Any
      // meaningful horizontal component means the rotation is not doing what it
      // claims — the frame is wrong, not the phone.
      rows.add(StatusRow(
        status: tilt < 5
            ? HealthStatus.ok
            : tilt < 15
                ? HealthStatus.degraded
                : HealthStatus.dead,
        label: 'Gravity',
        detail: '${world.z.toStringAsFixed(2)} m/s² up, '
            '${tilt.toStringAsFixed(1)}° off vertical'
            '${tilt < 5 ? '' : ' — the rotation is not levelling.'}',
      ));
    }

    if (attitude == null || mag == null) {
      rows.add(const StatusRow(
        status: HealthStatus.unknown,
        label: 'Magnetic field',
        detail: 'Waiting for magnetometer.',
      ));
    } else {
      final field = HeadingTracker.correctedField(mag);
      final world = attitude.rotate(field);
      final horizontal = math.sqrt(world.x * world.x + world.y * world.y);
      final strength = field.norm;
      final dip = degrees(math.atan2(-world.z, horizontal));

      rows
        ..add(StatusRow(
          status: strength >= _minFieldUt && strength <= _maxFieldUt
              ? HealthStatus.ok
              : HealthStatus.degraded,
          label: 'Field strength',
          detail: '${strength.toStringAsFixed(1)} µT'
              '${mag.bias == null ? '' : ', bias ${mag.bias!.norm.toStringAsFixed(1)}'}'
              '${strength >= _minFieldUt && strength <= _maxFieldUt ? '' : ' — outside Earth\'s range. Steel nearby.'}',
        ))
        ..add(StatusRow(
          status: HealthStatus.unknown,
          label: 'Dip',
          detail: '${dip.toStringAsFixed(1)}°. Should match your latitude — '
              'near 60–70° in temperate zones, near 0° at the equator.',
        ))
        ..add(StatusRow(
          status: HealthStatus.unknown,
          label: 'Magnetic north',
          detail: '${degrees(math.atan2(world.x, world.y)).toStringAsFixed(0)}° '
              'in the platform frame.',
        ));
    }

    return AppCard(
      child: Column(
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const Divider(),
            rows[i],
          ],
        ],
      ),
    );
  }
}
