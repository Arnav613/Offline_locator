import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../session/pairing_payload.dart';
import '../design/design.dart';

/// Reads the other phone's pairing code.
///
/// Pops a [PairingPayload] on success, or null if the user backed out.
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen>
    with SingleTickerProviderStateMixin {
  final MobileScannerController _controller = MobileScannerController(
    // QR only. A camera pointed across a bar will find barcodes on bottles and
    // loyalty cards, and every one of those is a detection this screen has to
    // reject and re-arm from.
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );

  /// Drives the scan line inside the reticle.
  late final AnimationController _sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2000),
  )..repeat(reverse: true);

  /// Set once a code has been accepted, so the pop happens exactly once.
  ///
  /// The detector keeps firing while the route animates away, and popping twice
  /// takes the screen underneath with it.
  bool _handled = false;

  /// Why the last scan was rejected, shown until the next detection.
  String? _rejected;

  bool _torch = false;

  @override
  void dispose() {
    _sweep.dispose();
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
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        // Fixed white, like everything else over the preview: the scene behind
        // it is whatever the room happens to look like, and the theme has no
        // say in that. See [FixedSurfaces].
        foregroundColor: FixedSurfaces.cameraForeground,
        title: const Text('Scan their code'),
        actions: [
          IconButton(
            onPressed: () {
              setState(() => _torch = !_torch);
              _controller.toggleTorch();
            },
            icon: Icon(_torch ? Icons.flashlight_on : Icons.flashlight_off),
            tooltip: 'Torch',
          ),
          const SizedBox(width: Spacing.xxs),
        ],
      ),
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
          // still works rather than mysteriously not working. The scrim is
          // what makes the frame legible against an arbitrary scene; without it
          // a white outline over a white phone screen is invisible.
          IgnorePointer(
            child: AnimatedBuilder(
              animation: _sweep,
              builder: (context, _) => CustomPaint(
                painter: _ReticlePainter(
                  progress: _sweep.value,
                  accent: theme.colorScheme.primary,
                ),
              ),
            ),
          ),
          Positioned(
            left: Spacing.lg,
            right: Spacing.lg,
            bottom: Spacing.xl,
            child: SafeArea(
              child: _Banner(
                text: _rejected ?? 'Point this at the code on their phone.',
                error: _rejected != null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The dimmed surround, the corner brackets and the scan line.
class _ReticlePainter extends CustomPainter {
  final double progress;
  final Color accent;

  const _ReticlePainter({required this.progress, required this.accent});

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.width * 0.68;
    final rect = Rect.fromCenter(
      center: Offset(size.width / 2, size.height * 0.44),
      width: side,
      height: side,
    );
    final rrect =
        RRect.fromRectAndRadius(rect, const Radius.circular(Radii.lg));

    // Everything outside the frame, dimmed. Even-odd so the window is punched
    // out of a full-screen rectangle in one draw.
    canvas.drawPath(
      Path.combine(
        PathOperation.difference,
        Path()..addRect(Offset.zero & size),
        Path()..addRRect(rrect),
      ),
      Paint()..color = FixedSurfaces.cameraScrim,
    );

    // Corner brackets rather than a full outline: a closed rectangle reads as a
    // hard scan window that a code must be inside, which is not how this works.
    final bracket = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round
      ..color = FixedSurfaces.cameraForeground;
    const arm = 28.0;
    for (final (corner, dx, dy) in [
      (rect.topLeft, 1.0, 1.0),
      (rect.topRight, -1.0, 1.0),
      (rect.bottomLeft, 1.0, -1.0),
      (rect.bottomRight, -1.0, -1.0),
    ]) {
      canvas.drawLine(
          corner + Offset(dx * Radii.lg, 0), corner + Offset(dx * arm, 0), bracket);
      canvas.drawLine(
          corner + Offset(0, dy * Radii.lg), corner + Offset(0, dy * arm), bracket);
    }

    // The scan line. Purely an "I am looking" signal — nothing is actually
    // scanned line by line — which is why it is soft and slow rather than a
    // crisp bar racing up and down.
    final y = rect.top + rect.height * progress;
    canvas.save();
    canvas.clipRRect(rrect);
    canvas.drawRect(
      Rect.fromLTRB(rect.left, y - 18, rect.right, y + 18),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            accent.withValues(alpha: 0),
            accent.withValues(alpha: 0.45),
            accent.withValues(alpha: 0),
          ],
        ).createShader(Rect.fromLTRB(rect.left, y - 18, rect.right, y + 18)),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ReticlePainter old) =>
      old.progress != progress || old.accent != accent;
}

/// The camera could not start. Almost always permission, so that case gets its
/// own words rather than an error code.
class _ScannerError extends StatelessWidget {
  final MobileScannerException error;

  const _ScannerError({required this.error});

  @override
  Widget build(BuildContext context) {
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

    // On the app's own surface rather than over a preview, because there is no
    // preview — this replaces it. So it is themed, unlike everything else on
    // this screen.
    return ColoredBox(
      color: Theme.of(context).colorScheme.surface,
      child: EmptyState(
        icon: Icons.no_photography_outlined,
        title: title,
        message: detail,
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  final String text;
  final bool error;

  const _Banner({required this.text, required this.error});

  @override
  Widget build(BuildContext context) {
    final colour =
        error ? Theme.of(context).colorScheme.error : FixedSurfaces.cameraScrim;
    return AnimatedContainer(
      duration: Motion.quick,
      padding: const EdgeInsets.symmetric(
          horizontal: Spacing.md, vertical: Spacing.sm),
      decoration: BoxDecoration(
        color: colour,
        borderRadius: BorderRadius.circular(Radii.sm),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            error ? Icons.error_outline : Icons.qr_code_2,
            size: 18,
            color: FixedSurfaces.cameraForeground,
          ),
          const SizedBox(width: Spacing.xs),
          Flexible(
            child: Text(
              text,
              textAlign: TextAlign.center,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: FixedSurfaces.cameraForeground),
            ),
          ),
        ],
      ),
    );
  }
}
