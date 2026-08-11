import 'package:flutter/material.dart';

import '../../core/engine_state.dart';
import '../../core/fusion/source_selection.dart';
import '../../core/model.dart';
import '../../session/app_settings.dart';
import '../design/design.dart';

/// "Why does it think that?", answered in plain language.
///
/// The engine computes about fifty values and the radar shows eight. The
/// missing forty-two are not secret — they are the reason the eight say what
/// they say — but almost none of them are things a person standing in a bar
/// wants to read. `frameOffsetRad` is not an answer to any question a user has.
///
/// So this is the middle layer between the radar's eight and the developer
/// screen's fifty: every panel takes engine quantities and states them as a
/// fact about the room, with the fix attached where there is one. A user who
/// pulls this up should come away knowing whether to trust the arrow and what
/// to do if not — and nothing else.
class DetailSheet extends StatelessWidget {
  final EngineState state;
  final String peerName;
  final AppSettings settings;

  /// The two corrections that can be started from here. Same actions as the
  /// radar's buttons — this sheet explains the problem, so it must also be able
  /// to offer the fix rather than telling the user to close it and look
  /// elsewhere.
  final VoidCallback onRendezvous;
  final VoidCallback onAlign;

  const DetailSheet({
    super.key,
    required this.state,
    required this.peerName,
    required this.settings,
    required this.onRendezvous,
    required this.onAlign,
  });

  /// Opens the sheet. Draggable rather than fixed because its length varies a
  /// lot — a pair outdoors with a GPS fix have far less to explain than a pair
  /// indoors running on dead reckoning.
  static Future<void> show(
    BuildContext context, {
    required EngineState state,
    required String peerName,
    required AppSettings settings,
    required VoidCallback onRendezvous,
    required VoidCallback onAlign,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.72,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        expand: false,
        builder: (context, controller) => DetailSheet(
          state: state,
          peerName: peerName,
          settings: settings,
          onRendezvous: onRendezvous,
          onAlign: onAlign,
        )._body(context, controller),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => _body(context, null);

  Widget _body(BuildContext context, ScrollController? controller) {
    return ListView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(
          Spacing.md, 0, Spacing.md, Spacing.xl),
      children: [
        _Headline(state: state, peerName: peerName),
        const SectionGap(),
        const SectionHeader(
          title: 'How sure we are',
          icon: Icons.adjust,
        ),
        AppCard(child: _Confidence(state: state, settings: settings)),
        const SectionGap(),
        const SectionHeader(
          title: 'What is doing the work',
          subtitle: 'The app uses whatever is available and says which.',
          icon: Icons.settings_input_antenna,
        ),
        AppCard(child: _Sources(state: state, peerName: peerName)),
        const SectionGap(),
        const SectionHeader(title: 'Drift', icon: Icons.trending_up),
        AppCard(
          child: _Drift(
            state: state,
            settings: settings,
            onRendezvous: () {
              Navigator.of(context).maybePop();
              onRendezvous();
            },
            onAlign: () {
              Navigator.of(context).maybePop();
              onAlign();
            },
          ),
        ),
        if (state.relativeAltitudeM != null) ...[
          const SectionGap(),
          const SectionHeader(title: 'Which floor', icon: Icons.stairs),
          AppCard(
            child: _Floors(
              metres: state.relativeAltitudeM!,
              peerName: peerName,
            ),
          ),
        ],
      ],
    );
  }
}

/// The one-sentence summary, before any of the detail.
class _Headline extends StatelessWidget {
  final EngineState state;
  final String peerName;

  const _Headline({required this.state, required this.peerName});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colour = context.appColors.forTier(state.tier);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: colour.withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          child: Icon(tierIcon(state.tier), size: 20, color: colour),
        ),
        const SizedBox(width: Spacing.sm),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Finding $peerName',
                style: theme.textTheme.titleMedium,
              ),
              const SizedBox(height: 2),
              Text(
                tierExplanation(state.tier),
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

/// Distance confidence, and — separately — whether the direction is worth
/// anything.
///
/// Two bars rather than one because they fail independently and for different
/// reasons. The distance can be excellent while the arrow is meaningless: a
/// rendezvous fixes position and says nothing about which way either phone
/// thinks north is. Collapsing them into a single "accuracy" number would hide
/// exactly the case the user most needs to know about.
class _Confidence extends StatelessWidget {
  final EngineState state;
  final AppSettings settings;

  const _Confidence({required this.state, required this.settings});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;

    // Angular error at the current range, expressed as the width of the
    // uncertainty wedge — degrees mean more here than radians of heading sigma.
    final coneDeg = state.uncertaintyConeRad * 2 * 180 / 3.14159265358979;
    final headingOk = state.headingConfident;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('How far', style: theme.textTheme.titleSmall),
        const SizedBox(height: Spacing.xs),
        ConfidenceBar(sigmaM: state.relativeSigmaM),
        const Divider(height: Spacing.lg),
        Row(
          children: [
            Expanded(
              child: Text('Which way', style: theme.textTheme.titleSmall),
            ),
            StatusDot(
              status: !headingOk
                  ? HealthStatus.dead
                  : coneDeg > 120
                      ? HealthStatus.degraded
                      : HealthStatus.ok,
            ),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        Text(
          !headingOk
              // The relative estimate may be perfectly good; it is *our own*
              // facing that is not, and the arrow is drawn relative to it.
              ? 'This phone is not sure which way it is facing, so there is no '
                  'arrow. Walking a few steps is what fixes it — direction of '
                  'travel can be measured indoors, and a compass bearing '
                  'cannot.'
              : coneDeg > 120
                  ? 'The direction has gone vague — the arrow covers about '
                      '${coneDeg.round()}° of the room.'
                  : 'Good to about ${coneDeg.round()}° either way.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: headingOk ? context.mutedColor : colors.statusDead,
          ),
        ),
      ],
    );
  }
}

/// Who is supplying each half of the answer, in one line.
///
/// Worth stating at the top of the list rather than leaving to be inferred from
/// the rows below it, because the interesting cases are the mixed ones: the two
/// quantities are chosen independently, and "the distance is from Bluetooth,
/// the direction is from satellites" is a real state that no single row can
/// describe.
class _Attribution extends StatelessWidget {
  final EngineState state;

  const _Attribution({required this.state});

  /// Plain words for a source. The enum names are not the point — a user does
  /// not need to know the app calls dead reckoning `steps` internally, only
  /// that their footsteps are what is being counted.
  static String _name(EstimateSource? s) => switch (s) {
        EstimateSource.uwb => 'ultra-wideband',
        EstimateSource.satellites => 'satellites',
        EstimateSource.radio => 'Bluetooth',
        EstimateSource.steps => 'your steps',
        null => 'nothing yet',
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Text(
        'Distance from ${_name(state.rangeSource)} · '
        'direction from ${_name(state.bearingSource)}.',
        style: theme.textTheme.bodyMedium,
      ),
    );
  }
}

/// Which inputs are contributing right now.
///
/// The list is fixed rather than filtered so absence is visible. A user who can
/// see that UWB exists and is greyed out understands why another pair of phones
/// behaves better than theirs; a user shown only what is running cannot.
class _Sources extends StatelessWidget {
  final EngineState state;
  final String peerName;

  const _Sources({required this.state, required this.peerName});

  @override
  Widget build(BuildContext context) {
    final caps = state.selfCapabilities;
    final connected = state.linkState == LinkState.connected;

    // Which half of the answer each source is actually supplying. Keyed off the
    // sources rather than the tier, because the tier now names only where the
    // *direction* came from — so a radio carrying the distance would otherwise
    // report itself as idle while it was doing the work.
    final uwbRange = state.rangeSource == EstimateSource.uwb;
    final uwbBearing = state.bearingSource == EstimateSource.uwb;

    return Column(
      children: [
        _Attribution(state: state),
        const Divider(),
        StatusRow(
          status: !caps.hasUwb
              ? HealthStatus.unsupported
              : uwbRange || uwbBearing
                  ? HealthStatus.ok
                  : HealthStatus.unknown,
          label: 'Ultra-wideband',
          detail: !caps.hasUwb
              ? 'This phone does not have it. Nothing is wrong — most do not.'
              : uwbRange && uwbBearing
                  ? 'Measuring the distance directly, to within centimetres.'
                  : uwbRange
                      // The pocket case. The radio would not give a direction,
                      // which is also the reason its distance is trusted less.
                      ? 'Measuring the distance, but it cannot work out a '
                          'direction — usually a phone in a pocket.'
                      : uwbBearing
                          ? 'Giving the direction.'
                          : 'Available, but not ranging at the moment.',
        ),
        const Divider(),
        StatusRow(
          status: state.rangeFromSatellites || state.bearingFromSatellites
              ? HealthStatus.ok
              : caps.hasGps
                  ? HealthStatus.unknown
                  : HealthStatus.unsupported,
          label: 'Satellites',
          detail: state.bearingFromSatellites
              ? 'Both phones can see the sky, so this estimate does not drift.'
              : state.rangeFromSatellites
                  // Distance without direction: the rotation from this phone's
                  // frame to true north is fitted from walking, so standing
                  // still leaves the gap known and the direction not.
                  ? 'Both phones can see the sky, so the distance does not '
                      'drift. Walk a few steps and the direction will follow.'
                  : state.globalActive
                      ? 'Both phones have a fix, but the step count is more '
                          'precise right now.'
                      : 'No fix on both phones — normal indoors, and what '
                          'everything else here is for.',
        ),
        const Divider(),
        StatusRow(
          status: connected
              ? HealthStatus.ok
              : state.linkState == LinkState.connecting ||
                      state.linkState == LinkState.scanning
                  ? HealthStatus.degraded
                  : HealthStatus.dead,
          pulsing: state.linkState == LinkState.scanning ||
              state.linkState == LinkState.connecting,
          label: 'Bluetooth link',
          detail: switch (state.linkState) {
            LinkState.connected => state.bleRangeM == null
                ? 'Connected to $peerName. Exchanging positions.'
                : 'Connected. Signal strength puts you about '
                    '${state.bleRangeM!.round()} m apart, which corrects the '
                    'step counting.',
            LinkState.scanning => 'Looking for $peerName…',
            LinkState.connecting => 'Connecting…',
            LinkState.disconnected =>
              'Dropped. Everything below still works — it just stops being '
                  'corrected.',
            LinkState.idle => 'Not started.',
          },
        ),
        const Divider(),
        StatusRow(
          status: state.stepCount > 0
              ? HealthStatus.ok
              : HealthStatus.unknown,
          label: 'Counting your steps',
          detail: state.stepCount == 0
              ? 'No steps yet. This is how the app tracks you where there is '
                  'no signal at all.'
              : '${state.stepCount} steps so far'
                  '${state.calibrated ? ', at your measured stride' : ', at an assumed stride'}'
                  '.',
        ),
      ],
    );
  }
}

/// How stale the estimate has become, and the two things that reset it.
///
/// Drift is the defining property of dead reckoning and the one thing users
/// have no intuition for: the estimate does not get *wrong*, it gets wrong
/// *slowly*, and the only signal was previously a single line of small text on
/// the radar reading "last reset 40 min ago".
class _Drift extends StatelessWidget {
  final EngineState state;
  final AppSettings settings;
  final VoidCallback onRendezvous;
  final VoidCallback onAlign;

  const _Drift({
    required this.state,
    required this.settings,
    required this.onRendezvous,
    required this.onAlign,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final since = state.timeSinceRendezvous;
    final drift = state.fusionDriftM;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MetricRow(
          label: 'Since you last stood together',
          value: since == null ? 'never' : _age(since),
          numeric: since != null,
          valueColor: since == null || since > const Duration(minutes: 20)
              ? context.appColors.statusDegraded
              : null,
        ),
        if (drift != null)
          MetricRow(
            label: 'Step counting vs satellites',
            note: 'How far the dead reckoning has wandered from the truth',
            value: formatDistance(drift, imperial: settings.useImperial),
          ),
        const SizedBox(height: Spacing.xs),
        Text(
          state.rangeFromSatellites && state.bearingFromSatellites
              // Worth saying out loud, because it changes what the number
              // means rather than only how big it is. Both halves have to be
              // coming from satellites to claim nothing is drifting — a
              // step-counted direction beside a satellite distance is very much
              // still drifting, in the half that decides where the arrow points.
              ? 'Both phones can see satellites, so nothing here is drifting '
                  'right now.'
              : since == null
                  ? 'The estimate has been growing vaguer since the session '
                      'started. Standing together for a moment sets it back '
                      'to zero.'
                  : 'It grows again from here. Standing together resets the '
                      'distance; walking a few steps side by side resets which '
                      'way is which.',
          style:
              theme.textTheme.bodySmall?.copyWith(color: context.mutedColor),
        ),
        const SizedBox(height: Spacing.sm),
        Row(
          children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: onRendezvous,
                icon: const Icon(Icons.join_full, size: 18),
                label: const Text("We're together"),
              ),
            ),
            const SizedBox(width: Spacing.xs),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: onAlign,
                icon: const Icon(Icons.explore, size: 18),
                label: const Text('Line up'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  static String _age(Duration d) {
    if (d.inMinutes < 1) return '${d.inSeconds}s';
    if (d.inHours < 1) return '${d.inMinutes} min';
    return '${d.inHours}h ${d.inMinutes % 60}m';
  }
}

/// The storey difference, drawn.
///
/// Deliberately coarse: the useful question is "same floor or not", and a
/// barometer indoors cannot honestly answer anything finer than that with doors
/// opening and air conditioning running. The diagram exists because "3 floors
/// up" is a sentence people misread as "3rd floor" surprisingly often.
class _Floors extends StatelessWidget {
  final double metres;
  final String peerName;

  const _Floors({required this.metres, required this.peerName});

  /// Roughly a storey.
  static const double metresPerFloor = 3.2;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;
    final floors = (metres / metresPerFloor).round();

    // Three rungs at most either way. Past that the diagram stops being a
    // picture of a building and starts being a scrollbar.
    final span = floors.abs().clamp(1, 3);

    return Row(
      children: [
        Column(
          children: [
            for (var i = span; i >= -span; i--)
              _Rung(
                isSelf: i == 0,
                isPeer: i == floors.clamp(-span, span) && floors != 0,
                selfColor: theme.colorScheme.primary,
                peerColor: colors.seriesPeer,
              ),
          ],
        ),
        const SizedBox(width: Spacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                switch (floors) {
                  0 => 'Same floor',
                  < 0 => '${floors.abs()} floor'
                      '${floors.abs() == 1 ? '' : 's'} below you',
                  _ => '$floors floor${floors == 1 ? '' : 's'} above you',
                },
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: Spacing.xxs),
              Text(
                floors == 0
                    ? 'Both phones read about the same air pressure, so $peerName '
                        'is on your level.'
                    : 'From air pressure, which is why it is rounded to whole '
                        'floors — a door opening moves it by a metre.',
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

class _Rung extends StatelessWidget {
  final bool isSelf;
  final bool isPeer;
  final Color selfColor;
  final Color peerColor;

  const _Rung({
    required this.isSelf,
    required this.isPeer,
    required this.selfColor,
    required this.peerColor,
  });

  @override
  Widget build(BuildContext context) {
    final marked = isSelf || isPeer;
    final colour = isSelf ? selfColor : peerColor;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 4,
            decoration: BoxDecoration(
              color: marked
                  ? colour
                  : Theme.of(context).colorScheme.outlineVariant,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: Spacing.xxs),
          SizedBox(
            width: 16,
            child: marked
                ? Icon(
                    isSelf ? Icons.person : Icons.person_outline,
                    size: 14,
                    color: colour,
                  )
                : null,
          ),
        ],
      ),
    );
  }
}
