import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../ble/ephemeral_id.dart';
import '../../session/paired_session.dart';
import '../../session/pairing_payload.dart';
import '../design/brand_mark.dart';
import '../design/design.dart';
import 'nearby_screen.dart';
import 'scan_screen.dart';

/// Pairing: one phone shows a code, the other reads it.
///
/// This is the only moment the two devices exchange anything but dead-reckoned
/// coordinates, and it happens over a camera rather than a radio on purpose.
/// The shared key never touches the air, so there is no exchange to intercept
/// and no server to trust — which is also what makes everything afterwards
/// anonymous, since the BLE advertisement carries nothing but a rotating tag
/// derived from this key.
class PairScreen extends StatelessWidget {
  /// Called once a session exists on this device. The caller decides what
  /// happens next — in the normal flow, the calibration walk.
  final ValueChanged<PairedSession> onPaired;

  /// Opens settings.
  ///
  /// Present because this screen is the whole app for anyone who has not paired
  /// yet. Without it there is no way to reach settings on a fresh install —
  /// which is where the name that this screen broadcasts is set, so the one
  /// thing you might want to fix before pairing was behind the pairing.
  final VoidCallback? onOpenSettings;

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
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pair with your friend'),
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
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.xs),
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
                    'You both tap Find nearby, then check the same digits come '
                    'up on both phones.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: context.mutedColor),
                  ),
                ],
              ),
            ),
            const SectionGap(),
            // One primary way in, not two equal halves. The QR pair used to be
            // given equal weight because exactly one of them was right for the
            // phone in your hand and the app could not tell which — that
            // question no longer exists, because this path is symmetric: both
            // people do the same thing.
            FilledButton.icon(
              onPressed: () => _findNearby(context),
              style:
                  FilledButton.styleFrom(minimumSize: const Size.fromHeight(56)),
              icon: const Icon(Icons.bluetooth_searching),
              label: const Text('Find nearby'),
            ),
            const SizedBox(height: Spacing.md),
            // Kept, and demoted rather than deleted. Some older Android devices
            // report `canAdvertise == false` and can never be discovered by
            // scanning; for a pair including one of those this is not a
            // fallback, it is the only way to pair at all.
            _Fallback(
              onShow: () => _create(context),
              onScan: () => _join(context),
            ),
          ],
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

  Future<void> _create(BuildContext context) async {
    final session = await Navigator.of(context).push<PairedSession>(
      MaterialPageRoute(builder: (_) => _ShowCodeScreen(userName: userName)),
    );
    if (session != null) onPaired(session);
  }

  Future<void> _join(BuildContext context) async {
    final payload = await Navigator.of(context).push<PairingPayload>(
      MaterialPageRoute(builder: (_) => const ScanScreen()),
    );
    if (payload == null) return;
    onPaired(PairedSession(
      key: payload.key,
      pairedAt: DateTime.now(),
      peerName: payload.name.isEmpty ? 'your friend' : payload.name,
    ));
  }
}

/// One of the two pairing routes, as a tappable tile.
class _Choice extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _Choice({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      onTap: onTap,
      outlined: true,
      padding: const EdgeInsets.symmetric(
          horizontal: Spacing.md, vertical: Spacing.lg),
      child: Column(
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.12),
              shape: BoxShape.circle,
            ),
            child: Icon(icon, size: 28, color: theme.colorScheme.primary),
          ),
          const SizedBox(height: Spacing.sm),
          Text(
            title,
            textAlign: TextAlign.center,
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 2),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.mutedColor),
          ),
        ],
      ),
    );
  }
}

/// Generates a key and puts it on screen as a QR code.
class _ShowCodeScreen extends StatefulWidget {
  final String userName;

  const _ShowCodeScreen({required this.userName});

  @override
  State<_ShowCodeScreen> createState() => _ShowCodeScreenState();
}

class _ShowCodeScreenState extends State<_ShowCodeScreen> {
  /// Generated once, in [initState] rather than in [build].
  ///
  /// A key regenerated on every rebuild would change under the camera mid-scan,
  /// and the two phones would end up holding different secrets while both
  /// believed they were paired — which presents as the link never coming up,
  /// with nothing anywhere saying why.
  late final SessionKey _key = SessionKey.generate();

  final TextEditingController _theirName = TextEditingController();

  @override
  void dispose() {
    _theirName.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final payload = PairingPayload(key: _key, name: widget.userName).encode();

    return Scaffold(
      appBar: AppBar(title: const Text('Show this to your friend')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              Spacing.md, Spacing.xs, Spacing.md, Spacing.xl),
          children: [
            Center(child: _CodeCard(payload: payload)),
            const SizedBox(height: Spacing.md),
            // The screen has no way of knowing whether it has been scanned, so
            // it says so instead of sitting there looking like it is waiting
            // for something it can detect. The animated mark is the honest
            // version of a progress indicator: it says the app is alive, not
            // that anything is happening.
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const BrandMark(size: 24, animated: true),
                const SizedBox(width: Spacing.xs),
                Flexible(
                  child: Text(
                    'Waiting for them to scan it',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: context.mutedColor),
                  ),
                ),
              ],
            ),
            const SectionGap(),
            AppCard(
              // Your own name lives in Settings and travels in the code above;
              // theirs arrives over the link once you are connected. This is a
              // manual override for the case where it has not, not something
              // anyone has to fill in.
              child: TextField(
                controller: _theirName,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(
                  labelText: 'Their name (optional)',
                ),
              ),
            ),
            const SizedBox(height: Spacing.lg),
            FilledButton(
              onPressed: _done,
              style:
                  FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              child: const Text('They have scanned it'),
            ),
          ],
        ),
      ),
    );
  }

  void _done() {
    final their = _theirName.text.trim();
    Navigator.of(context).pop(PairedSession(
      key: _key,
      pairedAt: DateTime.now(),
      peerName: their.isEmpty ? 'your friend' : their,
    ));
  }
}

/// The QR code, framed.
///
/// The white field is not a style choice and must survive any theme change: a
/// dark-on-dark QR code does not scan, and this screen is used at night with
/// the brightness turned down. See [FixedSurfaces], which is where those two
/// colours are named precisely so a later sweep for "unthemed colours" does not
/// helpfully break scanning.
class _CodeCard extends StatelessWidget {
  final String payload;

  const _CodeCard({required this.payload});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: FixedSurfaces.qrBackground,
        borderRadius: BorderRadius.circular(Radii.lg),
        boxShadow: [
          BoxShadow(
            color: Theme.of(context)
                .colorScheme
                .primary
                .withValues(alpha: 0.18),
            blurRadius: 32,
            spreadRadius: -8,
          ),
        ],
      ),
      child: QrImageView(
        data: payload,
        version: QrVersions.auto,
        size: 240,
        backgroundColor: FixedSurfaces.qrBackground,
        eyeStyle: const QrEyeStyle(
          eyeShape: QrEyeShape.square,
          color: FixedSurfaces.qrForeground,
        ),
        dataModuleStyle: const QrDataModuleStyle(
          dataModuleShape: QrDataModuleShape.square,
          color: FixedSurfaces.qrForeground,
        ),
        // The key is the entire payload, so a code that scans as something
        // *almost* right is worse than one that does not scan at all. High
        // correction keeps it readable on a dim screen at an angle.
        errorCorrectionLevel: QrErrorCorrectLevel.H,
      ),
    );
  }
}

/// The QR pair, folded away behind a disclosure.
///
/// Present but not offered. Almost nobody should need these now, and the ones
/// who do — a pair including a phone that cannot advertise — need them badly,
/// so they must stay reachable without a reinstall.
class _Fallback extends StatelessWidget {
  final VoidCallback onShow;
  final VoidCallback onScan;

  const _Fallback({required this.onShow, required this.onScan});

  @override
  Widget build(BuildContext context) => ExpansionTile(
        tilePadding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
        title: const Text(
          'Cannot find each other?',
          textAlign: TextAlign.center,
        ),
        subtitle: Text(
          'Pair with a QR code instead',
          textAlign: TextAlign.center,
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: context.mutedColor),
        ),
        children: [
          Row(
            children: [
              Expanded(
                child: _Choice(
                  icon: Icons.qr_code_2,
                  title: 'Show a code',
                  subtitle: 'They scan it',
                  onTap: onShow,
                ),
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: _Choice(
                  icon: Icons.qr_code_scanner,
                  title: 'Scan theirs',
                  subtitle: 'They show it',
                  onTap: onScan,
                ),
              ),
            ],
          ),
        ],
      );
}
