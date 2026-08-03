import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../session/pairing_payload.dart';

/// Reads the other phone's pairing code.
///
/// Pops a [PairingPayload] on success, or null if the user backed out.
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  final MobileScannerController _controller = MobileScannerController(
    // QR only. A camera pointed across a bar will find barcodes on bottles and
    // loyalty cards, and every one of those is a detection this screen has to
    // reject and re-arm from.
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );

  /// Set once a code has been accepted, so the pop happens exactly once.
  ///
  /// The detector keeps firing while the route animates away, and popping twice
  /// takes the screen underneath with it.
  bool _handled = false;

  /// Why the last scan was rejected, shown until the next detection.
  String? _rejected;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null || raw.isEmpty) continue;
      try {
        final payload = PairingPayload.decode(raw);
        _handled = true;
        Navigator.of(context).pop(payload);
        return;
      } on PairingPayloadException catch (e) {
        // Not fatal, and not worth leaving the screen for: the camera is very
        // likely still pointing at the right phone and simply caught something
        // else first.
        if (mounted) setState(() => _rejected = e.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Scan their code')),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error) => _ScannerError(error: error),
          ),
          // A frame to aim with. The scanner reads the whole preview — this is
          // guidance, not a scan window, so a code held slightly outside it
          // still works rather than mysteriously not working.
          IgnorePointer(
            child: Center(
              child: Container(
                width: 240,
                height: 240,
                decoration: BoxDecoration(
                  border: Border.all(color: Colors.white70, width: 2),
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: 32,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_rejected != null)
                  _Banner(text: _rejected!, color: theme.colorScheme.error)
                else
                  const _Banner(
                    text: 'Point this at the code on their phone.',
                    color: Colors.black54,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The camera could not start. Almost always permission, so that case gets its
/// own words rather than an error code.
class _ScannerError extends StatelessWidget {
  final MobileScannerException error;

  const _ScannerError({required this.error});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (title, detail) = switch (error.errorCode) {
      MobileScannerErrorCode.permissionDenied => (
          'Camera access is off',
          'The camera is used for one QR code and nothing else. Turn it on in '
              'Settings, or have your friend scan your code instead.',
        ),
      MobileScannerErrorCode.unsupported => (
          'This phone cannot scan',
          'Show a code from this phone and scan it with theirs instead.',
        ),
      _ => (
          'The camera would not start',
          'Close the app and try again, or have your friend scan your code '
              'instead.',
        ),
    };

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.no_photography_outlined,
                size: 48, color: theme.hintColor),
            const SizedBox(height: 16),
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.hintColor),
            ),
          ],
        ),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  final String text;
  final Color color;

  const _Banner({required this.text, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: const TextStyle(color: Colors.white),
      ),
    );
  }
}
