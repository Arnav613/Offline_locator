import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../design/design.dart';

/// The three drawings onboarding uses to say what the app does.
///
/// Drawn rather than shipped as images, for the same reason the brand mark is:
/// they animate, they take their colours from the theme so they work in light
/// and dark, and they cost bytes in the binary rather than in the bundle.
///
/// Each one exists because the sentence beside it is hard to believe without a
/// picture. "It works with no signal" sounds like marketing; two phones with a
/// line between them and no tower in sight is an explanation.
class OnboardingIllustration extends StatefulWidget {
  final OnboardingArt art;
  final double size;

  const OnboardingIllustration({
    super.key,
    required this.art,
    this.size = 200,
  });

  @override
  State<OnboardingIllustration> createState() => _OnboardingIllustrationState();
}

enum OnboardingArt {
  /// Two phones talking directly, with nothing in between.
  peerToPeer,

  /// A path being built out of steps, and the confidence widening along it.
  deadReckoning,

  /// Two tracks converging, and the uncertainty collapsing.
  rendezvous,
}

class _OnboardingIllustrationState extends State<OnboardingIllustration>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 4200),
  )..repeat();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = context.appColors;

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _c,
        builder: (context, _) => CustomPaint(
          painter: _IllustrationPainter(
            art: widget.art,
            t: _c.value,
            primary: theme.colorScheme.primary,
            peer: colors.seriesPeer,
            grid: colors.chartGrid,
            muted: context.mutedColor,
            good: colors.statusOk,
          ),
        ),
      ),
    );
  }
}

class _IllustrationPainter extends CustomPainter {
  final OnboardingArt art;
  final double t;
  final Color primary;
  final Color peer;
  final Color grid;
  final Color muted;
  final Color good;

  const _IllustrationPainter({
    required this.art,
    required this.t,
    required this.primary,
    required this.peer,
    required this.grid,
    required this.muted,
    required this.good,
  });

  @override
  void paint(Canvas canvas, Size size) {
    _backdrop(canvas, size);
    switch (art) {
      case OnboardingArt.peerToPeer:
        _peerToPeer(canvas, size);
      case OnboardingArt.deadReckoning:
        _deadReckoning(canvas, size);
      case OnboardingArt.rendezvous:
        _rendezvous(canvas, size);
    }
  }

  /// A faint grid. Gives the drawings a shared setting, so the three read as
  /// three views of one thing rather than three unrelated diagrams.
  void _backdrop(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = grid
      ..strokeWidth = 1;
    const step = 20.0;
    for (double x = 0; x <= size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y <= size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  /// Two phones reaching each other directly, and a struck-through tower.
  ///
  /// The tower is the point. Every other app that does this needs one, and the
  /// single most common question about this one is "but how, with no signal" —
  /// so the absence has to be drawn rather than described.
  void _peerToPeer(Canvas canvas, Size size) {
    final left = Offset(size.width * 0.22, size.height * 0.62);
    final right = Offset(size.width * 0.78, size.height * 0.62);

    _phone(canvas, left, primary);
    _phone(canvas, right, peer);

    // A packet running back and forth along the link.
    final path = Paint()
      ..color = primary.withValues(alpha: 0.35)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(left, right, path);

    // Ping-pong rather than looping in one direction: this link is a
    // conversation, and a one-way stream would imply one phone tracking the
    // other.
    final phase = t < 0.5 ? t * 2 : (1 - t) * 2;
    final packet = Offset.lerp(left, right, phase)!;
    canvas.drawCircle(packet, 5, Paint()..color = primary);
    canvas.drawCircle(
      packet,
      11,
      Paint()
        ..color = primary.withValues(alpha: 0.3)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
    );

    _crossedTower(canvas, Offset(size.width * 0.5, size.height * 0.22), size);
  }

  void _phone(Canvas canvas, Offset at, Color colour) {
    final rect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: at, width: 26, height: 44),
      const Radius.circular(6),
    );
    canvas.drawRRect(
      rect,
      Paint()
        ..color = colour.withValues(alpha: 0.25)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawRRect(rect, Paint()..color = colour.withValues(alpha: 0.18));
    canvas.drawRRect(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = colour,
    );
  }

  void _crossedTower(Canvas canvas, Offset at, Size size) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round
      ..color = muted.withValues(alpha: 0.35);

    canvas.drawLine(at + const Offset(-10, 22), at + const Offset(-3, -6), paint);
    canvas.drawLine(at + const Offset(10, 22), at + const Offset(3, -6), paint);
    canvas.drawLine(at + const Offset(-6, 8), at + const Offset(6, 8), paint);
    canvas.drawCircle(at + const Offset(0, -10), 4, paint);

    // The strike-through, in the muted colour rather than in red: no signal is
    // the normal condition here, not a fault.
    canvas.drawLine(
      at + const Offset(-20, -20),
      at + const Offset(20, 30),
      Paint()
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round
        ..color = muted.withValues(alpha: 0.65),
    );
  }

  /// A trail of steps, with the confidence around it opening as it goes.
  ///
  /// This is the honest picture of dead reckoning and the thing users need to
  /// have seen once: the estimate does not break, it loosens, and it loosens
  /// with distance walked rather than with time.
  void _deadReckoning(Canvas canvas, Size size) {
    final points = <Offset>[];
    const count = 26;
    for (var i = 0; i < count; i++) {
      final f = i / (count - 1);
      points.add(Offset(
        size.width * (0.14 + f * 0.72),
        size.height * (0.72 - math.sin(f * math.pi * 0.9) * 0.36),
      ));
    }

    // The widening band, drawn first so the trail sits on top of it.
    final upper = Path()..moveTo(points.first.dx, points.first.dy);
    final lower = <Offset>[];
    for (var i = 0; i < points.length; i++) {
      final spread = 3 + (i / points.length) * 26;
      upper.lineTo(points[i].dx, points[i].dy - spread);
      lower.add(Offset(points[i].dx, points[i].dy + spread));
    }
    for (final o in lower.reversed) {
      upper.lineTo(o.dx, o.dy);
    }
    upper.close();
    canvas.drawPath(upper, Paint()..color = primary.withValues(alpha: 0.14));

    // Steps appearing one at a time, so the trail is visibly *built* out of
    // discrete steps rather than drawn as a smooth line.
    final revealed = (t * count * 1.6).floor().clamp(0, count);
    for (var i = 0; i < revealed; i++) {
      final fade = i >= revealed - 3 ? (revealed - i) / 3 : 1.0;
      canvas.drawCircle(
        points[i],
        2.5,
        Paint()..color = primary.withValues(alpha: 0.85 * fade),
      );
    }
    if (revealed > 0) {
      canvas.drawCircle(
        points[revealed - 1],
        6,
        Paint()..color = primary,
      );
    }

    canvas.drawCircle(points.first, 5, Paint()..color = good);
  }

  /// Two paths meeting, and the uncertainty collapsing at the moment they do.
  void _rendezvous(Canvas canvas, Size size) {
    final meet = Offset(size.width * 0.5, size.height * 0.5);
    final a = Offset(size.width * 0.12, size.height * 0.22);
    final b = Offset(size.width * 0.88, size.height * 0.80);

    for (final (start, colour) in [(a, primary), (b, peer)]) {
      final path = Path()..moveTo(start.dx, start.dy);
      // A wandering approach rather than a straight one. Nobody walks in
      // straight lines, and a diagram that says they do makes the drift look
      // like a bug.
      path.cubicTo(
        start.dx + (meet.dx - start.dx) * 0.2,
        start.dy + (meet.dy - start.dy) * 0.9,
        start.dx + (meet.dx - start.dx) * 0.85,
        start.dy + (meet.dy - start.dy) * 0.15,
        meet.dx,
        meet.dy,
      );
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = colour.withValues(alpha: 0.55),
      );
      canvas.drawCircle(start, 5, Paint()..color = colour);
    }

    // The reset: a ring collapsing inward onto the meeting point, then a flash.
    final phase = (t * 1.4) % 1.0;
    if (phase < 0.7) {
      final f = phase / 0.7;
      canvas.drawCircle(
        meet,
        size.width * 0.34 * (1 - f),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = good.withValues(alpha: 0.25 + f * 0.5),
      );
    } else {
      final f = (phase - 0.7) / 0.3;
      canvas.drawCircle(
        meet,
        14 + f * 10,
        Paint()
          ..color = good.withValues(alpha: (1 - f) * 0.4)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
      );
    }
    canvas.drawCircle(meet, 7, Paint()..color = good);
  }

  @override
  bool shouldRepaint(_IllustrationPainter old) =>
      old.t != t || old.art != art || old.primary != primary;
}
