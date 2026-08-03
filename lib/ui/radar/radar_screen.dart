import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ble/ble_transport.dart';
import '../../ble/channel_transport.dart';
import '../../core/engine_state.dart';
import '../../core/model.dart';
import '../../core/types.dart';
import '../../session/app_settings.dart';
import '../../session/live_session.dart';
import '../../session/paired_session.dart';
import '../../uwb/channel_uwb_transport.dart';
import '../design/design.dart';
import 'detail_sheet.dart';
import 'radar_painter.dart';
import 'radar_readout.dart';

/// The screen the whole app exists to draw: which way, how far, and how sure.
///
/// Everything on it comes from `EngineState`, which is a pure function of the
/// event stream — so a recording of a night out replays into exactly this
/// screen, frame for frame, on a laptop.
class RadarScreen extends StatefulWidget {
  final PairedSession session;

  /// How to draw the numbers — units, haptics.
  final AppSettings settings;

  /// Called when the user ends the session. The key is destroyed by the caller.
  final VoidCallback onEnd;

  /// Leaves the radar for the hub without ending anything.
  ///
  /// Distinct from [onEnd] on purpose, and the distinction is the whole reason
  /// the hub exists: stepping off this screen to check why Bluetooth is not
  /// connecting must not destroy the pairing.
  final VoidCallback onExit;

  /// Called when the session has learnt something worth keeping across launches.
  ///
  /// At present that is only the radios' reference level, which is observed
  /// during a session rather than during a setup step — there is no screen that
  /// could ask for it, because the measurement *is* the pair standing together,
  /// which is a thing that happens on the radar screen or nowhere.
  final ValueChanged<PairedSession>? onSessionUpdated;

  const RadarScreen({
    super.key,
    required this.session,
    required this.settings,
    required this.onEnd,
    required this.onExit,
    this.onSessionUpdated,
  });

  @override
  State<RadarScreen> createState() => _RadarScreenState();
}

class _RadarScreenState extends State<RadarScreen>
    with SingleTickerProviderStateMixin {
  late final LiveSession _live = LiveSession(
    config: widget.session.engineConfig(),
    transport: ChannelBleTransport(),
    uwbTransport: ChannelUwbTransport(),
    sessionKey: widget.session.key,
  );

  /// Drives the sweep, the arrival flare, and the smoothing below.
  ///
  /// One controller for all of them rather than three: they are all "the screen
  /// is animating", they run for the whole life of the screen, and three
  /// tickers would wake the engine three times per frame for no benefit.
  late final AnimationController _clock = AnimationController(
    vsync: this,
    duration: Motion.sweep,
  )..repeat();

  /// What is *drawn*, as opposed to what the engine currently says.
  ///
  /// The estimate arrives in discrete jumps as packets land, and a dial that
  /// jumps is a dial whose changes are both easy to miss and impossible to
  /// judge the size of. These chase the real values, so a small correction
  /// looks small and a large one looks large.
  ///
  /// Display-only, and it matters that nothing reads them back: what is on
  /// screen mid-chase is not a value the estimator ever produced.
  double? _shownBearing;
  double? _shownDistance;

  /// Last tick of [_clock], for a frame-rate-independent smoothing constant.
  double _lastTick = 0;

  RangingTier? _lastTier;
  bool _wasTogether = false;

  @override
  void initState() {
    super.initState();
    _live.addListener(_onChange);
    _clock.addListener(_onFrame);
    _start();
  }

  Future<void> _start() async {
    // GPS off. Indoors it costs battery for fixes that are wall reflections,
    // and the one thing it was needed for — the stride — was solved outside on
    // the calibration screen and is already baked into the config above.
    await _live.start(label: 'session', gps: false);
    if (!mounted) return;
    // Tells the engine the stride is measured rather than assumed, which is
    // what stops the confidence cone opening at the uncalibrated rate.
    if (widget.session.isCalibrated) {
      _live.act(UserAction.calibrationComplete);
    }
  }

  /// The observation already folded into the stored calibration, so the same
  /// meetup is not counted once per rebuild.
  Micros? _lastCalibrationObservation;

  void _onChange() {
    _maybeLearnReferenceLevel();
    _maybeBuzz();
    if (mounted) setState(() {});
  }

  /// Moves the drawn values toward the real ones, once per frame.
  ///
  /// Exponential rather than a fixed tween because the target keeps changing:
  /// a tween restarted on every packet never finishes, and the result is a
  /// value that lags further behind the harder it is chased.
  void _onFrame() {
    final state = _live.state;
    if (state == null) return;

    // AnimationController.value wraps 1 → 0 on repeat, so a wrapped frame is
    // treated as a single step rather than as negative elapsed time.
    final dt = _clock.value >= _lastTick
        ? (_clock.value - _lastTick) * Motion.sweep.inMilliseconds / 1000
        : 1 / 60;
    _lastTick = _clock.value;

    // ~200 ms to close most of the gap. Fast enough that the dial is not
    // reporting the past, slow enough that per-packet noise does not become
    // visible jitter.
    final k = 1 - math.exp(-dt / 0.2);

    final targetBearing = state.bearingRad == null
        ? null
        : wrapPi(state.bearingRad! - state.selfHeading);
    final targetDistance = state.distanceM;

    if (targetBearing == null) {
      _shownBearing = null;
    } else if (_shownBearing == null) {
      _shownBearing = targetBearing;
    } else {
      // Through the short way round. Lerping 179° to -179° the direct way spins
      // the arrow most of a turn to travel two degrees.
      _shownBearing =
          wrapPi(_shownBearing! + wrapPi(targetBearing - _shownBearing!) * k);
    }

    if (targetDistance == null) {
      _shownDistance = null;
    } else {
      _shownDistance = _shownDistance == null
          ? targetDistance
          : _shownDistance! + (targetDistance - _shownDistance!) * k;
    }
  }

  /// Haptics for the two things worth feeling rather than reading.
  ///
  /// In the room this was built for — loud, dark, crowded — vibration is
  /// frequently the only channel that gets through, and both of these are
  /// events a user would otherwise have to be staring at the screen to catch.
  void _maybeBuzz() {
    final state = _live.state;
    if (state == null || !widget.settings.haptics) return;

    final readout = RadarReadout.from(state, peerName: widget.session.peerName);
    if (readout.together && !_wasTogether) {
      HapticFeedback.heavyImpact();
    }
    _wasTogether = readout.together;

    final tier = state.tier;
    if (_lastTier != null && tier != _lastTier) {
      // Only on the way down. Improving is good news and does not need
      // interrupting; losing the link while you are walking somewhere on its
      // advice does.
      if (tier.index > _lastTier!.index) HapticFeedback.mediumImpact();
    }
    _lastTier = tier;
  }

  /// Folds a confirmed meetup's signal strength into the pair's calibration.
  ///
  /// The engine records the observation and refuses to store it — it has no
  /// clock and no filesystem by contract — so the writing happens here, where
  /// both the pairing and the store are already in hand.
  void _maybeLearnReferenceLevel() {
    final engine = _live.engine;
    if (engine == null) return;
    final t = engine.calibrationObservationTime;
    final dbm = engine.calibrationObservationDbm;
    if (t == null || dbm == null || t == _lastCalibrationObservation) return;
    _lastCalibrationObservation = t;

    final existing = widget.session.bleCalibration;
    widget.onSessionUpdated?.call(widget.session.copyWith(
      bleCalibration: existing == null
          ? BleRangeCalibration.first(dbm)
          : existing.merge(dbm),
    ));
  }

  @override
  void dispose() {
    _clock.removeListener(_onFrame);
    _clock.dispose();
    _live.removeListener(_onChange);
    _live.dispose();
    super.dispose();
  }

  /// The engine's answer, with the two smoothed values swapped in for drawing.
  ///
  /// Built through [RadarReadout.from] first and then adjusted, so every
  /// judgement about whether to point — the part that is asserted in tests —
  /// is still made against the real estimate and never against an interpolated
  /// one.
  RadarReadout _readout(EngineState state) {
    final real = RadarReadout.from(state, peerName: widget.session.peerName);
    return real.withDisplayValues(
      relativeBearing: real.relativeBearing == null ? null : _shownBearing,
      distanceM: real.distanceM == null ? null : _shownDistance,
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = _live.state;
    final name = widget.session.peerName;

    return Scaffold(
      appBar: AppBar(
        // Back to the hub, not out of the app. The session keeps running.
        leading: IconButton(
          onPressed: widget.onExit,
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back',
        ),
        title: Text(name),
        actions: [
          if (state != null)
            Padding(
              padding: const EdgeInsets.only(right: Spacing.xs),
              child: Center(child: TierChip(tier: state.tier)),
            ),
          PopupMenuButton<String>(
            onSelected: (value) {
              switch (value) {
                case 'details':
                  _openDetails();
                case 'end':
                  _confirmEnd(context);
              }
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                  value: 'details', child: Text('Why this estimate?')),
              const PopupMenuItem(value: 'end', child: Text('End session')),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            ..._banners(context, state),
            Expanded(
              child: state == null
                  ? const Center(child: CircularProgressIndicator())
                  : AnimatedBuilder(
                      animation: _clock,
                      builder: (context, _) => _Dial(
                        readout: _readout(state),
                        settings: widget.settings,
                        sweep: _clock.value,
                        onTap: _openDetails,
                      ),
                    ),
            ),
            _Footer(
              live: _live,
              state: state,
              settings: widget.settings,
              onDetails: state == null ? null : _openDetails,
            ),
          ],
        ),
      ),
    );
  }

  void _openDetails() {
    final state = _live.state;
    if (state == null) return;
    DetailSheet.show(
      context,
      state: state,
      peerName: widget.session.peerName,
      settings: widget.settings,
      onRendezvous: () => _live.act(UserAction.rendezvous),
      onAlign: () => _live.act(UserAction.align),
    );
  }

  List<Widget> _banners(BuildContext context, EngineState? state) {
    final theme = Theme.of(context);
    final colors = context.appColors;
    final banners = <Widget>[];

    // Ordered by how much the user needs to act on it, most urgent first, and
    // capped below — a column of four banners is a column nobody reads.

    // First, because everything under it is downstream of the sensors. Without
    // this the screen shows an ordinary empty dial and reads as "your friend
    // has not turned up yet", when in fact this phone is not estimating
    // anything at all and never will until it is restarted.
    if (_live.status == LiveStatus.failed) {
      banners.add(_Banner(
        icon: Icons.sensors_off,
        text: 'The motion sensors would not start, so this phone is not '
            'tracking where it goes. ${_live.error ?? ''}'.trim(),
        colour: theme.colorScheme.error,
      ));
    }

    final availability = _live.bleAvailability;
    if (availability != null && !availability.ready) {
      banners.add(_Banner(
        icon: Icons.bluetooth_disabled,
        text: switch (availability.reason) {
          BleUnavailableReason.adapterOff =>
            'Bluetooth is off. Turn it on — nothing can reach '
                '${widget.session.peerName} without it.',
          BleUnavailableReason.permissionDenied =>
            'Bluetooth permission was refused, so the two phones cannot find '
                'each other.',
          // Not fatal: the pair still works with this phone always acting as
          // central, so this says what it costs rather than raising an alarm.
          BleUnavailableReason.noPeripheralSupport =>
            'This phone cannot advertise, so it has to be the one that goes '
                'looking. Connecting may take longer.',
          BleUnavailableReason.unsupported =>
            'This phone cannot do the kind of Bluetooth this needs.',
          null => 'Bluetooth is not available.',
        },
        colour: theme.colorScheme.error,
      ));
    }

    // Before anything else worth acting on: with no shared frame there is no
    // such thing as a direction to the peer, so this is not one prompt among
    // several but the precondition for the screen meaning anything.
    //
    // Unless the pair are outdoors. A global fix carries its own frame — true
    // north, which both phones can see for themselves — so asking two people
    // under a sky to line their phones up would be asking them to establish
    // something already established.
    if (state != null && !state.aligned && !state.globalActive) {
      banners.add(_Banner(
        icon: Icons.explore,
        text: 'Hold both phones side by side, pointing the same way, then tap. '
            'That is what tells them which way is which.',
        colour: theme.colorScheme.primary,
        action: ('Aligned', () => _live.act(UserAction.align)),
      ));
    }

    if (state != null && state.rendezvousProposed) {
      banners.add(_Banner(
        icon: Icons.people,
        text: 'Are you together? Confirming resets the drift to zero.',
        colour: theme.colorScheme.primary,
        action: ('Yes, we are', () => _live.act(UserAction.rendezvous)),
      ));
    } else if (state != null && state.syncNudge && banners.isEmpty) {
      // Only when nothing more urgent is showing. A nudge to meet up is
      // pointless advice while Bluetooth is off.
      banners.add(_Banner(
        icon: Icons.warning_amber,
        text: 'This is getting vague. Meet up when you can — standing together '
            'for a moment resets it.',
        colour: colors.statusDegraded,
      ));
    }

    if (state != null && !state.walkingTogether && state.lastRendezvous != null) {
      // A rendezvous fixes position but says nothing about which way either
      // phone thinks north is. Walking a few steps side by side is the only
      // correction available for that on a cross-platform pair.
      final since = state.timeSinceRendezvous;
      if (since != null && since < const Duration(seconds: 60)) {
        banners.add(_Banner(
          icon: Icons.directions_walk,
          text: 'Walk a few steps together — that is what lines up which way '
              'each phone thinks it is facing.',
          colour: theme.colorScheme.secondary,
          action: ('Walking now', () => _live.act(UserAction.walkTogetherStart)),
        ));
      }
    } else if (state != null && state.walkingTogether) {
      banners.add(_Banner(
        icon: Icons.directions_walk,
        text: 'Keep walking side by side…',
        colour: theme.colorScheme.secondary,
        action: ('Done', () => _live.act(UserAction.walkTogetherEnd)),
      ));
    }

    return banners.take(2).toList();
  }

  Future<void> _confirmEnd(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('End the session?'),
        content: Text(
          'The shared key is destroyed and ${widget.session.peerName} drops off '
          'this phone. You would have to pair again from scratch.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Keep it'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('End it'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await _live.stop();
    widget.onEnd();
  }
}

/// The dial, the distance, and the one line of honest text underneath.
class _Dial extends StatelessWidget {
  final RadarReadout readout;
  final AppSettings settings;
  final double sweep;
  final VoidCallback onTap;

  const _Dial({
    required this.readout,
    required this.settings,
    required this.sweep,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(Spacing.lg),
            child: AspectRatio(
              aspectRatio: 1,
              child: GestureDetector(
                onTap: onTap,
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
                  ),
                ),
              ),
            ),
          ),
        ),
        _Distance(readout: readout, settings: settings),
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
        TextButton.icon(
          onPressed: onTap,
          icon: const Icon(Icons.expand_less, size: 18),
          label: const Text('Why this estimate?'),
        ),
      ],
    );
  }
}

class _Distance extends StatelessWidget {
  final RadarReadout readout;
  final AppSettings settings;

  const _Distance({required this.readout, required this.settings});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final d = readout.distanceM;
    final colour = readout.stale
        ? context.mutedColor
        : theme.colorScheme.onSurface;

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
    final parts = splitDistance(d, imperial: settings.useImperial);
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

/// The manual rendezvous, always available.
///
/// The automatic proposal is a guess built on RSSI, which is trusted for
/// exactly one question — "are we practically touching" — and can still be
/// wrong. This button is the user answering that question themselves, and it is
/// the strongest correction the whole system has.
class _Footer extends StatelessWidget {
  final LiveSession live;
  final EngineState? state;
  final AppSettings settings;
  final VoidCallback? onDetails;

  const _Footer({
    required this.live,
    required this.state,
    required this.settings,
    required this.onDetails,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final since = state?.timeSinceRendezvous;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
          Spacing.lg, Spacing.xs, Spacing.lg, Spacing.lg),
      child: Column(
        children: [
          _RendezvousButton(
            onPressed:
                state == null ? null : () => live.act(UserAction.rendezvous),
            // The detector holds for a moment before proposing, and that hold
            // was already measured and already in the state — it simply had
            // nowhere to be drawn. As a ring it turns an invisible wait into a
            // thing filling up.
            heldFraction: _heldFraction(state),
          ),
          const SizedBox(height: Spacing.xs),
          // Always available, not only before the first alignment. Heading is
          // the quantity that decays fastest, and a user watching the arrow
          // point somewhere they know is wrong needs a way to say so without
          // restarting the session and losing the recording.
          OutlinedButton.icon(
            onPressed: state == null ? null : () => live.act(UserAction.align),
            icon: const Icon(Icons.explore),
            label: Padding(
              padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
              child: Text(
                state?.aligned == true ? 'Line up again' : 'Line up the phones',
              ),
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            since == null
                ? 'Drift grows until you next stand together.'
                : 'Last reset ${RadarReadout.formatAge(since)} ago.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
        ],
      ),
    );
  }

  /// How far through its hold the automatic detector is, 0 to 1.
  ///
  /// The absolute hold duration is the detector's business and is not exposed,
  /// so this scales against a fixed few seconds. Being approximate is fine: the
  /// ring says "something is happening, wait", and nothing depends on it being
  /// a calibrated measure of anything.
  static double _heldFraction(EngineState? state) {
    final held = state?.rendezvousHeldFor;
    if (held == null || state?.rendezvousProposed == true) return 0;
    return (held.inMilliseconds / 3000).clamp(0.0, 1.0);
  }
}

/// "We're together", with the automatic detector's progress drawn around it.
class _RendezvousButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final double heldFraction;

  const _RendezvousButton({
    required this.onPressed,
    required this.heldFraction,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Stack(
      alignment: Alignment.center,
      children: [
        if (heldFraction > 0)
          Positioned.fill(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(Radii.md),
              child: LinearProgressIndicator(
                value: heldFraction,
                minHeight: 60,
                backgroundColor: Colors.transparent,
                color: theme.colorScheme.primary.withValues(alpha: 0.25),
              ),
            ),
          ),
        FilledButton.icon(
          onPressed: onPressed,
          style: FilledButton.styleFrom(
            minimumSize: const Size.fromHeight(56),
            backgroundColor: heldFraction > 0
                ? theme.colorScheme.primary.withValues(alpha: 0.75)
                : null,
          ),
          icon: const Icon(Icons.join_full),
          label: const Text("We're together"),
        ),
      ],
    );
  }
}

class _Banner extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color colour;

  /// Optional label and callback for the one thing this banner is asking for.
  final (String, VoidCallback)? action;

  const _Banner({
    required this.icon,
    required this.text,
    required this.colour,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          Spacing.sm, Spacing.xs, Spacing.sm, 0),
      child: AppCard(
        accent: colour,
        padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md, vertical: Spacing.sm),
        child: Row(
          children: [
            Icon(icon, size: 20, color: colour),
            const SizedBox(width: Spacing.sm),
            Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
            if (action != null) ...[
              const SizedBox(width: Spacing.xs),
              TextButton(onPressed: action!.$2, child: Text(action!.$1)),
            ],
          ],
        ),
      ),
    );
  }
}
