import 'package:flutter/material.dart';

import '../../session/paired_session.dart';
import '../design/design.dart';
import 'nearby_screen.dart';

/// Pairing: both phones look for each other, and both confirm the same digits.
///
/// This is the only moment the two devices exchange anything but dead-reckoned
/// coordinates. The key is agreed over the air by X25519 and never sent, and
/// the numeric comparison is what closes the relay attack — see
/// `ble/pair_handshake.dart`. There is no server to trust, which is also what
/// makes everything afterwards anonymous: the BLE advertisement carries nothing
/// but a rotating tag derived from this key.
///
/// The QR fallback is gone from this screen. It was a second, asymmetric way in
/// — one phone shows, the other scans — kept for older Android devices that
/// report `canAdvertise == false` and so can never be discovered by scanning.
/// If such a pair turns up, that is the thing to put back; `scan_screen.dart`
/// is still here, and the code that showed a QR is in git history.
class PairScreen extends StatelessWidget {
  /// Called once a session exists on this device. The caller decides what
  /// happens next.
  final ValueChanged<PairedSession> onPaired;

  /// Opens settings.
  ///
  /// Present because this screen is the whole app for anyone who has not paired
  /// yet. Without it there is no way to reach settings on a fresh install —
  /// which is where the name that this screen broadcasts is set, so the one
  /// thing you might want to fix before pairing was behind the pairing.
  final VoidCallback? onOpenSettings;

  /// Goes back to the hub.
  ///
  /// **The only way off this screen that does not involve pairing.** Onboarding
  /// hands the user straight here, and until this existed the sole exit was the
  /// system back gesture — which the stage machine handles but which nothing on
  /// the screen advertises. That stranded a fresh install on pairing and hid
  /// everything reachable from the hub, groups included.
  ///
  /// Null while the hub cannot be shown, which is nothing today; kept optional
  /// so a test can pump this screen on its own.
  final VoidCallback? onBack;

  /// What this phone's owner calls themselves, from [AppSettings.userName].
  ///
  /// Passed in rather than typed here. It used to be a text field on the
  /// show-code screen, which made the user's own name a property of each
  /// pairing — retyped every time, and lost whenever a pairing ended.
  final String userName;

  const PairScreen({
    super.key,
    required this.onPaired,
    required this.userName,
    this.onOpenSettings,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pair with your friend'),
        leading: onBack == null
            ? null
            // Explicit, because a stage is not a route: there is nothing on the
            // navigator to pop and `AppBar` would draw no leading at all.
            : IconButton(
                onPressed: onBack,
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back',
              ),
        actions: [
          if (onOpenSettings != null)
            IconButton(
              onPressed: onOpenSettings,
              icon: const Icon(Icons.settings_outlined),
              tooltip: 'Settings',
            ),
          const SizedBox(width: Spacing.xxs),
        ],
      ),
      body: SafeArea(
        // Centred in the page rather than stacked from the top.
        //
        // This screen is three things — a sentence, a button, and a fallback
        // most pairs never need — and a plain ListView left them huddled under
        // the app bar with the bottom two thirds of the phone empty. It still
        // has to scroll: the fallback is an ExpansionTile, so opening it can
        // outgrow the viewport, and a small phone at a large font size can
        // outgrow it with the tile shut. So the content is given at least the
        // height of the viewport and centred within it — centred when it fits,
        // scrolling when it does not.
        child: LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
                Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: constraints.maxHeight - Spacing.xs - Spacing.xl,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                // The button and the fallback ran the full width under the
                // ListView and should keep doing so; a bare Column would shrink
                // them to their content.
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: Spacing.xs),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Text(
                          'Do this before you go in.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.headlineSmall,
                        ),
                        const SizedBox(height: Spacing.xs),
                        Text(
                          'You both tap Find nearby, then check the same '
                          'digits come up on both phones.',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(color: context.mutedColor),
                        ),
                      ],
                    ),
                  ),
                  const SectionGap(),
                  // One primary way in, not two equal halves. The QR pair used
                  // to be given equal weight because exactly one of them was
                  // right for the phone in your hand and the app could not tell
                  // which — that question no longer exists, because this path is
                  // symmetric: both people do the same thing.
                  FilledButton.icon(
                    onPressed: () => _findNearby(context),
                    style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(56)),
                    icon: const Icon(Icons.bluetooth_searching),
                    label: const Text('Find nearby'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _findNearby(BuildContext context) async {
    final session = await Navigator.of(context).push<PairedSession>(
      MaterialPageRoute(
        builder: (_) => NearbyScreen(
          userName: userName,
          onOpenSettings: onOpenSettings,
          // Popped with the session rather than calling `onPaired` from inside
          // the screen: the route has to come off the stack either way, and
          // routing the result through the pop keeps one exit path instead of
          // two that have to agree.
          onPaired: (s) => Navigator.of(context).pop(s),
        ),
      ),
    );
    if (session != null) onPaired(session);
  }
}
