import 'dart:async';

import 'package:flutter/material.dart';

import '../../ble/channel_transport.dart';
import '../../ble/pairing_manager.dart';
import '../../session/paired_session.dart';
import '../design/design.dart';

/// Finds nearby phones over Bluetooth and pairs with the one the user taps.
///
/// ## Why this replaced the QR code as the way in
///
/// A QR code needs two people to negotiate which phone shows and which scans,
/// get the camera permission, and hold two screens at the right angle in a dark
/// room. All of that to move thirty-two bytes between two devices that are
/// already talking to each other over a radio.
///
/// What the QR code *was* good for is the part this has to replace by other
/// means: it was an out-of-band channel, so the secret could simply be printed
/// on it. Nothing here can be printed, because everything both phones say is
/// audible to the room — hence [PairingManager]'s key agreement, and the code
/// on [_ConfirmSheet] that the two people have to actually compare.
///
/// The QR flow is kept as a fallback rather than deleted: a device reporting
/// `canAdvertise == false` can never be discovered, and for that pair it is the
/// only path there is.
class NearbyScreen extends StatefulWidget {
  /// What to advertise as, from `AppSettings.userName`.
  final String userName;

  /// Called with the finished pairing. The caller decides what to do with it.
  final ValueChanged<PairedSession> onPaired;

  /// Opens settings, after leaving this screen.
  ///
  /// Settings is a stage rather than a route (see the machine in `ui/app.dart`)
  /// and this is a route pushed on top of one, so it cannot simply be shown
  /// over the list. Popping first is the right behaviour anyway: leaving this
  /// screen stops the scan and the advertisement, and a phone quietly
  /// broadcasting its name from behind a settings screen is exactly what the
  /// pairing screen promises it does not do.
  final VoidCallback? onOpenSettings;

  const NearbyScreen({
    super.key,
    required this.userName,
    required this.onPaired,
    this.onOpenSettings,
  });

  @override
  State<NearbyScreen> createState() => _NearbyScreenState();
}

class _NearbyScreenState extends State<NearbyScreen> {
  late final PairingManager _manager = PairingManager(
    transport: ChannelBleTransport(),
    userName: widget.userName,
  )..onChanged = _redraw;

  /// Drives [PairingManager.tick].
  ///
  /// The timer lives here rather than in the manager, which owns no clock — the
  /// same rule the link follows, and for the same reason: a timeout expressed
  /// against an injected `now` is testable, and one expressed against a `Timer`
  /// is not.
  Timer? _clock;

  /// Stands in for the sensor clock. This screen runs before any session
  /// exists, so there is no engine time to borrow and the manager only ever
  /// needs *differences* — it is a stopwatch, not a timestamp.
  final Stopwatch _elapsed = Stopwatch()..start();

  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _clock = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _manager.tick(_elapsed.elapsedMicroseconds),
    );
    unawaited(_manager.start());
  }

  @override
  void dispose() {
    _clock?.cancel();
    unawaited(_manager.dispose());
    super.dispose();
  }

  void _redraw() {
    if (!mounted) return;
    setState(() {});

    // Handed over exactly once. `onChanged` fires for every state change and
    // the paired phase persists, so without this the caller would be given the
    // same session on every subsequent redraw.
    if (_manager.phase == PairingPhase.paired && !_finished) {
      _finished = true;
      final result = _manager.result!;
      widget.onPaired(PairedSession(
        key: result.key,
        pairedAt: DateTime.now(),
        // What the advertisement carried, which is truncated and may be empty.
        // The full name arrives over the link within a second of the session
        // starting — see ControlFrameType.peerName — and overwrites this.
        peerName: (_manager.chosenName?.isNotEmpty ?? false)
            ? _manager.chosenName!
            : 'your friend',
      ));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('Find nearby'),
          leading: IconButton(
            onPressed: () => Navigator.of(context).maybePop(),
            icon: Icon(Icons.adaptive.arrow_back),
            tooltip: 'Back',
          ),
          actions: [
            if (widget.onOpenSettings case final open?)
              IconButton(
                onPressed: () {
                  Navigator.of(context).pop();
                  open();
                },
                icon: const Icon(Icons.settings_outlined),
                tooltip: 'Settings',
              ),
            const SizedBox(width: Spacing.xxs),
          ],
        ),
        body: SafeArea(child: _body(context)),
      );

  Widget _body(BuildContext context) => switch (_manager.phase) {
        PairingPhase.failed => _Failure(
            message: _manager.failure ?? 'That did not work.',
            onRetry: () async {
              await _manager.cancel();
              await _manager.start();
            },
          ),
        PairingPhase.confirming => _ConfirmSheet(
            code: _manager.code!,
            name: _manager.chosenName,
            onMatch: _manager.confirm,
            onDiffer: _manager.reject,
          ),
        PairingPhase.connecting ||
        PairingPhase.exchanging =>
          const _Working(message: 'Connecting…'),
        PairingPhase.paired => const _Working(message: 'Paired.'),
        _ => _List(
            phones: _manager.nearby,
            onTap: _manager.choose,
          ),
      };
}

/// The list of phones currently advertising themselves.
class _List extends StatelessWidget {
  final List<DiscoveredPhone> phones;
  final ValueChanged<String> onTap;

  const _List({required this.phones, required this.onTap});

  @override
  Widget build(BuildContext context) {
    if (phones.isEmpty) {
      return const EmptyState(
        icon: Icons.bluetooth_searching,
        title: 'Looking for phones nearby',
        message: 'Ask your friend to open Find nearby too. Both phones have to '
            'be looking at this screen, and the app has to be in the '
            'foreground on each of them.',
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(
          Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
      itemCount: phones.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return const SectionHeader(
            title: 'Nearby',
            subtitle: 'Closest first. Tap the one that is your friend.',
          );
        }
        final phone = phones[i - 1];
        return Padding(
          padding: const EdgeInsets.only(bottom: Spacing.sm),
          child: AppCard(
            child: ListTile(
              onTap: () => onTap(phone.deviceId),
              leading: Icon(_proximityIcon(phone.rssi)),
              title: Text(phone.name.isEmpty ? 'Unnamed phone' : phone.name),
              subtitle: Text(_proximity(phone.rssi)),
              trailing: const Icon(Icons.chevron_right),
            ),
          ),
        );
      },
    );
  }

  /// Signal strength as words rather than as a distance.
  ///
  /// Deliberately not "3 m". Signal strength between two handsets is worth a
  /// metre or two at touching range and nothing at all across a room, and this
  /// list only needs it for ordering and for a rough sense of which row is the
  /// person standing in front of you. Printing a number would invite the user
  /// to believe one.
  static String _proximity(int rssi) => switch (rssi) {
        >= -50 => 'Right here',
        >= -65 => 'Close',
        >= -80 => 'In the room',
        _ => 'Further away',
      };

  static IconData _proximityIcon(int rssi) => switch (rssi) {
        >= -50 => Icons.signal_cellular_alt,
        >= -65 => Icons.signal_cellular_alt_2_bar,
        _ => Icons.signal_cellular_alt_1_bar,
      };
}

/// The numeric comparison.
///
/// **This screen is the security of the whole flow and it only works if the
/// user is genuinely asked to compare.** The key agreement underneath stops
/// anyone listening from learning the key; it does not stop someone sitting in
/// the middle relaying between the two phones, and both screens look perfect
/// while that happens. What the impostor cannot do is make the two codes match.
///
/// So this is written as a question with two real answers, and "they match" is
/// not pre-selected, not the only button, and not styled as the obvious way
/// out. A confirmation dialog people tap through without reading is exactly as
/// good as no confirmation at all.
class _ConfirmSheet extends StatelessWidget {
  final String code;
  final String? name;
  final Future<void> Function() onMatch;
  final Future<void> Function() onDiffer;

  const _ConfirmSheet({
    required this.code,
    required this.name,
    required this.onMatch,
    required this.onDiffer,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final who = (name?.isNotEmpty ?? false) ? name! : 'the other phone';

    return Padding(
      padding: const EdgeInsets.all(Spacing.xl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Does $who show this number?',
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineSmall,
          ),
          const SizedBox(height: Spacing.xl),
          Text(
            // Spaced so it can be read out loud a digit at a time, which is how
            // two people across a table will actually do this.
            code.split('').join(' '),
            textAlign: TextAlign.center,
            style: AppTextStyles.heroNumeric,
          ),
          const SizedBox(height: Spacing.xl),
          Text(
            'If the two numbers are different, someone else is trying to pair '
            'with you. Do not continue.',
            textAlign: TextAlign.center,
            style:
                theme.textTheme.bodyMedium?.copyWith(color: context.mutedColor),
          ),
          const SizedBox(height: Spacing.xl),
          FilledButton(
            onPressed: () => unawaited(onMatch()),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            child: const Text('The numbers match'),
          ),
          const SizedBox(height: Spacing.sm),
          OutlinedButton(
            onPressed: () => unawaited(onDiffer()),
            style:
                OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            child: const Text('They are different'),
          ),
          const SizedBox(height: Spacing.md),
          Text(
            'Waiting for them to confirm too.',
            textAlign: TextAlign.center,
            style:
                theme.textTheme.bodySmall?.copyWith(color: context.mutedColor),
          ),
        ],
      ),
    );
  }
}

class _Working extends StatelessWidget {
  final String message;

  const _Working({required this.message});

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: Spacing.lg),
            Text(message, style: Theme.of(context).textTheme.bodyMedium),
          ],
        ),
      );
}

class _Failure extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const _Failure({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) => EmptyState(
        icon: Icons.error_outline,
        title: 'Not paired',
        message: message,
        action: ('Try again', onRetry),
      );
}
