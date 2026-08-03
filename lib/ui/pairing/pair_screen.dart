import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../ble/ephemeral_id.dart';
import '../../session/paired_session.dart';
import '../../session/pairing_payload.dart';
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

  const PairScreen({super.key, required this.onPaired});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Pair with your friend')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text('Do this outside, before you go in.',
                style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              'One of you shows a code and the other scans it. That is the only '
              'thing the two phones ever send each other directly — after this '
              'they only exchange where they think they are.',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.hintColor),
            ),
            const SizedBox(height: 32),
            FilledButton.icon(
              onPressed: () => _create(context),
              icon: const Icon(Icons.qr_code_2),
              label: const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('Show a code'),
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: () => _join(context),
              icon: const Icon(Icons.qr_code_scanner),
              label: const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('Scan their code'),
              ),
            ),
            const SizedBox(height: 32),
            _Note(
              icon: Icons.wifi_off,
              text: 'No internet, no account, no server. The pairing lives on '
                  'these two phones and expires in 12 hours.',
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _create(BuildContext context) async {
    final session = await Navigator.of(context).push<PairedSession>(
      MaterialPageRoute(builder: (_) => const _ShowCodeScreen()),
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

/// Generates a key and puts it on screen as a QR code.
class _ShowCodeScreen extends StatefulWidget {
  const _ShowCodeScreen();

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

  final TextEditingController _myName = TextEditingController();
  final TextEditingController _theirName = TextEditingController();

  @override
  void dispose() {
    _myName.dispose();
    _theirName.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final payload =
        PairingPayload(key: _key, name: _myName.text.trim()).encode();

    return Scaffold(
      appBar: AppBar(title: const Text('Show this to your friend')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Center(
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  // White regardless of theme. A dark-on-dark QR code does not
                  // scan, and this screen is used at night with the brightness
                  // turned down.
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: QrImageView(
                  data: payload,
                  version: QrVersions.auto,
                  size: 240,
                  backgroundColor: Colors.white,
                  // The key is the entire payload, so a code that scans as
                  // something *almost* right is worse than one that does not
                  // scan at all. High correction keeps it readable on a dim
                  // screen at an angle.
                  errorCorrectionLevel: QrErrorCorrectLevel.H,
                ),
              ),
            ),
            const SizedBox(height: 24),
            TextField(
              controller: _myName,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                labelText: 'Your name',
                helperText: 'Shown on their phone. Goes into the code above.',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _theirName,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                labelText: 'Their name',
                helperText: 'Shown on this phone. Never sent anywhere.',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 24),
            FilledButton(
              onPressed: _done,
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('They have scanned it'),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Your phone cannot tell when the code has been read — nothing is '
              'sent back. Tap once they say they have it.',
              style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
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

class _Note extends StatelessWidget {
  final IconData icon;
  final String text;

  const _Note({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 18, color: theme.hintColor),
        const SizedBox(width: 12),
        Expanded(
          child: Text(text,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor)),
        ),
      ],
    );
  }
}
