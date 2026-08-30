import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'palette.dart';

/// The app's mark, drawn rather than shipped as a PNG.
///
/// Two nodes and the arcs between them: one phone reaching for another. It says
/// what the app is in the only vocabulary a 48 px launcher icon has — there is
/// no room for a map, a compass rose or a person, and every one of those would
/// promise something this app deliberately does not do.
///
/// Vector, and in `lib/` rather than in the tool that rasterises it, for two
/// reasons. The launcher icon PNGs are generated from exactly this code
/// (`tool/generate_icon.dart`), so the icon on the home screen and the mark on
/// the pairing card cannot drift apart. And the in-app uses need it live: the
/// onboarding illustration animates the arcs outward, which a PNG cannot do.
class BrandMarkPainter extends CustomPainter {
  /// The near node and the arcs.
  final Color primary;

  /// The far node — the one being looked for.
  final Color accent;

  /// How far the sonar arcs have travelled, 0 to 1. At 0 they sit on the near
  /// node; at 1 they have reached the far one and faded out.
  ///
  /// The static mark uses a fixed value that places them mid-flight, which is
  /// the pose that reads as "reaching" rather than as "arrived".
  final double sweep;

  /// Fills the canvas with the brand gradient. On for the launcher icon, which
  /// needs its own field; off in-app, where the mark sits on a themed surface.
  final bool background;

  const BrandMarkPainter({
    required this.primary,
    required this.accent,
    this.sweep = 0.55,
    this.background = false,
  });

  /// The gradient behind the mark on the launcher icon and splash.
  static const List<Color> backgroundColors = [
    Color(0xFF16233D),
    Color(0xFF0B0D12),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    final centre = Offset(size.width / 2, size.height / 2);

    if (background) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: backgroundColors,
          ).createShader(Offset.zero & size),
      );
    }

    // The two nodes sit on a diagonal rather than level. A horizontal pair
    // reads as an equals sign at small sizes; the tilt keeps them legible as
    // two separate things.
    final offset = Offset(s * 0.21, -s * 0.13);
    final near = centre - offset;
    final far = centre + offset;

    _paintArcs(canvas, near, far, s);
    _paintNode(canvas, far, s * 0.072, accent, hollow: true);
    _paintNode(canvas, near, s * 0.088, primary);
  }

  /// Three arcs travelling from the near node toward the far one.
  ///
  /// Arcs rather than full rings, and aimed at the far node, because a full
  /// ring is a broadcast and this app is a link between two specific phones.
  void _paintArcs(Canvas canvas, Offset near, Offset far, double s) {
    final direction = math.atan2(far.dy - near.dy, far.dx - near.dx);
    const half = math.pi / 3.6;

    for (var i = 0; i < 3; i++) {
      // Staggered so the three read as a sequence travelling outward rather
      // than as a static target symbol.
      final phase = (sweep + i / 3) % 1.0;
      final radius = s * (0.13 + phase * 0.30);

      // Fades in off the node and out before the far one, so neither end looks
      // like the arc is colliding with something. The floor keeps the outermost
      // arc from going muddy: an arc at 20% alpha over a near-black field is
      // not a faint arc, it is a smear, and at launcher-icon size it reads as
      // a rendering artefact rather than as motion.
      final alpha = 0.45 + math.sin(phase * math.pi) * 0.55;

      canvas.drawArc(
        Rect.fromCircle(center: near, radius: radius),
        direction - half,
        half * 2,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = s * 0.038
          // Only part-way to the accent. Travelling the full ramp lands the
          // outer arc on a desaturated brown — the midpoint between violet and
          // amber runs through mud, and stopping short keeps every arc reading
          // as the same family.
          ..color = Color.lerp(primary, accent, phase * 0.45)!
              .withValues(alpha: alpha.clamp(0.0, 1.0)),
      );
    }
  }

  void _paintNode(
    Canvas canvas,
    Offset at,
    double radius,
    Color colour, {
    bool hollow = false,
  }) {
    // A soft halo. Without it the nodes read as flat dots against the gradient
    // and the whole mark loses its depth at icon sizes.
    canvas.drawCircle(
      at,
      radius * 2.1,
      Paint()
        ..color = colour.withValues(alpha: 0.22)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, radius * 0.9),
    );

    if (hollow) {
      // The far node is an outline: it is where the *other* phone is, which is
      // a belief rather than a fact. Solid would overclaim, which is the same
      // judgement the radar makes about when to draw its arrow.
      canvas.drawCircle(
        at,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = radius * 0.46
          ..color = colour,
      );
      return;
    }
    canvas.drawCircle(at, radius, Paint()..color = colour);
  }

  @override
  bool shouldRepaint(BrandMarkPainter old) =>
      old.sweep != sweep ||
      old.primary != primary ||
      old.accent != accent ||
      old.background != background;
}

/// The mark as a widget, at a given size.
///
/// [animated] runs the arcs continuously — used on the pairing screen while
/// waiting, and in onboarding. Everywhere else the mark holds still, because a
/// logo that never stops moving is a logo nobody can stop looking at.
class BrandMark extends StatefulWidget {
  final double size;
  final bool animated;
  final Color? primary;
  final Color? accent;

  const BrandMark({
    super.key,
    this.size = 64,
    this.animated = false,
    this.primary,
    this.accent,
  });

  @override
  State<BrandMark> createState() => _BrandMarkState();
}

class _BrandMarkState extends State<BrandMark>
    with SingleTickerProviderStateMixin {
  /// Made on demand, because most marks on screen are static and a ticker
  /// nobody drives is a frame callback per mark forever.
  ///
  /// **Nullable rather than `late final`.** A lazy field read from `dispose`
  /// builds the thing it is disposing, and building an [AnimationController]
  /// there needs a [TickerMode] lookup on an element that has already been
  /// deactivated — which asserts in debug and, with assertions off, quietly
  /// makes a controller only to throw it away. Every read below goes through
  /// the null check so nothing can create one on the way out.
  AnimationController? _controller;

  AnimationController get _c => _controller ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 2600),
      );

  @override
  void initState() {
    super.initState();
    if (widget.animated) _c.repeat();
  }

  @override
  void didUpdateWidget(BrandMark old) {
    super.didUpdateWidget(old);
    if (widget.animated) {
      if (!_c.isAnimating) _c.repeat();
    } else {
      // Deliberately not `_c`: a mark that was never animated has no controller
      // and must not grow one just to be told to stop.
      if (_controller?.isAnimating ?? false) _controller!.stop();
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final primary = widget.primary ?? scheme.primary;
    final accent = widget.accent ?? kBrandSignal;

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: widget.animated
          ? AnimatedBuilder(
              animation: _c,
              builder: (context, _) => CustomPaint(
                painter: BrandMarkPainter(
                  primary: primary,
                  accent: accent,
                  sweep: _c.value,
                ),
              ),
            )
          : CustomPaint(
              painter: BrandMarkPainter(primary: primary, accent: accent),
            ),
    );
  }
}
