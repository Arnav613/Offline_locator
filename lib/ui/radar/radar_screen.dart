import 'package:flutter/material.dart';

import '../../ble/ble_transport.dart';
import '../../ble/channel_transport.dart';
import '../../core/engine_state.dart';
import '../../core/model.dart';
import '../../core/types.dart';
import '../../session/live_session.dart';
import '../../session/paired_session.dart';
import '../../uwb/channel_uwb_transport.dart';
import '../widgets/tier_chip.dart';
import 'radar_painter.dart';
import 'radar_readout.dart';

/// The screen the whole app exists to draw: which way, how far, and how sure.
///
/// Everything on it comes from `EngineState`, which is a pure function of the
/// event stream — so a recording of a night out replays into exactly this
/// screen, frame for frame, on a laptop.
class RadarScreen extends StatefulWidget {
  final PairedSession session;

  /// Called when the user ends the session. The key is destroyed by the caller.
  final VoidCallback onEnd;

  /// Opens the developer screen. Null in release builds, where there is none.
  final VoidCallback? onOpenDebug;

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
    required this.onEnd,
    this.onOpenDebug,
    this.onSessionUpdated,
  });

  @override
  State<RadarScreen> createState() => _RadarScreenState();
}

class _RadarScreenState extends State<RadarScreen> {
  late final LiveSession _live = LiveSession(
    config: widget.session.engineConfig(),
    transport: ChannelBleTransport(),
    uwbTransport: ChannelUwbTransport(),
    sessionKey: widget.session.key,
  );

  @override
  void initState() {
    super.initState();
    _live.addListener(_onChange);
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
    if (mounted) setState(() {});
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
    _live.removeListener(_onChange);
    _live.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = _live.state;
    final name = widget.session.peerName;

    return Scaffold(
      appBar: AppBar(
        title: Text(name),
        actions: [
          if (state != null)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Center(child: TierChip(tier: state.tier)),
            ),
          PopupMenuButton<String>(
            onSelected: (value) {
              switch (value) {
                case 'debug':
                  widget.onOpenDebug?.call();
                case 'end':
                  _confirmEnd(context);
              }
            },
            itemBuilder: (context) => [
              if (widget.onOpenDebug != null)
                const PopupMenuItem(value: 'debug', child: Text('Developer')),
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
                  : _Dial(state: state, peerName: name),
            ),
            _Footer(live: _live, state: state, peerName: name),
          ],
        ),
      ),
    );
  }

  List<Widget> _banners(BuildContext context, EngineState? state) {
    final theme = Theme.of(context);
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
        colour: theme.colorScheme.tertiary,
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
  final EngineState state;
  final String peerName;

  const _Dial({required this.state, required this.peerName});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final readout = RadarReadout.from(state, peerName: peerName);

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: AspectRatio(
              aspectRatio: 1,
              child: CustomPaint(
                painter: RadarPainter(
                  readout: readout,
                  accent: theme.colorScheme.primary,
                  dim: theme.hintColor,
                ),
              ),
            ),
          ),
        ),
        _Distance(readout: readout),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Text(
            readout.caption,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(color: theme.hintColor),
          ),
        ),
        if (readout.relativeAltitudeM != null) ...[
          const SizedBox(height: 12),
          _Floor(metres: readout.relativeAltitudeM!),
        ],
      ],
    );
  }
}

class _Distance extends StatelessWidget {
  final RadarReadout readout;

  const _Distance({required this.readout});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final d = readout.distanceM;
    final colour =
        readout.stale ? theme.hintColor : theme.colorScheme.onSurface;

    if (d == null) {
      return Text('— m',
          style: theme.textTheme.displayMedium?.copyWith(color: theme.hintColor));
    }
    if (readout.together) {
      // Not "0 m". The number is correct and reads as a failure — the one
      // moment the app has actually succeeded is the worst moment to show
      // someone a zero.
      return Text('Together',
          style: theme.textTheme.displayMedium?.copyWith(color: colour));
    }
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: [
        Text(
          // No decimals. The honest resolution here is metres at best, and a
          // tenth of a metre on a number carrying ten metres of uncertainty is
          // the app inviting trust it has not earned.
          '${d.round()}',
          style: theme.textTheme.displayMedium?.copyWith(color: colour),
        ),
        const SizedBox(width: 6),
        Text('m', style: theme.textTheme.titleMedium?.copyWith(color: colour)),
      ],
    );
  }
}

/// Shown only when both phones have a barometer, which most mid-range Android
/// does not — including the A55 this is developed on.
class _Floor extends StatelessWidget {
  final double metres;

  const _Floor({required this.metres});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Roughly a storey. Deliberately coarse: the useful question is "same floor
    // or not", and a barometer indoors cannot honestly answer anything finer
    // than that with doors opening and air conditioning running.
    final floors = (metres / 3.2).round();
    final (icon, text) = switch (floors) {
      0 => (Icons.horizontal_rule, 'Same floor'),
      < 0 => (Icons.arrow_downward, '${floors.abs()} floor${floors.abs() == 1 ? '' : 's'} below'),
      _ => (Icons.arrow_upward, '$floors floor${floors == 1 ? '' : 's'} up'),
    };
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 16, color: theme.hintColor),
        const SizedBox(width: 6),
        Text(text,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor)),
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
  final String peerName;

  const _Footer({required this.live, required this.state, required this.peerName});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final since = state?.timeSinceRendezvous;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      child: Column(
        children: [
          FilledButton.icon(
            onPressed: state == null
                ? null
                : () => live.act(UserAction.rendezvous),
            icon: const Icon(Icons.join_full),
            label: const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text("We're together"),
            ),
          ),
          const SizedBox(height: 8),
          // Always available, not only before the first alignment. Heading is
          // the quantity that decays fastest, and a user watching the arrow
          // point somewhere they know is wrong needs a way to say so without
          // restarting the session and losing the recording.
          OutlinedButton.icon(
            onPressed: state == null ? null : () => live.act(UserAction.align),
            icon: const Icon(Icons.explore),
            label: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                state?.aligned == true ? 'Line up again' : 'Line up the phones',
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            since == null
                ? 'Drift grows until you next stand together.'
                : 'Last reset ${RadarReadout.formatAge(since)} ago.',
            style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
          ),
        ],
      ),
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
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: colour.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colour.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 20, color: colour),
          const SizedBox(width: 12),
          Expanded(
            child: Text(text, style: theme.textTheme.bodySmall),
          ),
          if (action != null) ...[
            const SizedBox(width: 8),
            TextButton(onPressed: action!.$2, child: Text(action!.$1)),
          ],
        ],
      ),
    );
  }
}
