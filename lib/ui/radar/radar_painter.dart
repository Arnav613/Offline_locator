import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'radar_readout.dart';

/// Draws the direction to the peer, and how sure of it we are.
///
/// Every decision about *whether* to draw something has already been made in
/// [RadarReadout], which is a plain value and can be asserted in a test. This
/// class only draws. Keeping the judgement out of the paint call is what stops
/// "do not point when the heading is bad" from being a rule that lives in a
/// canvas method nobody can check.
///
/// ## The cone is the honest part
///
/// The wedge is the covariance, not decoration. It widens as uncertainty grows
/// relative to distance — being 8 m out at 50 m is a narrow cone; the same 8 m
/// at 10 m covers most of the room. Past a third of a turn the arrow is
/// withdrawn entirely and only the wedge is left, because an arrow that keeps
/// pointing confidently while the estimate rots is the single fastest way to
/// lose a user for good.
///
/// ## What the rings now mean
///
/// They used to be three unlabelled circles at fixed fractions of the dial —
/// decoration that looked like a scale. They are a scale now: the outer ring is
/// a round number of metres chosen to contain the estimate, and the peer is
/// drawn at its actual radius within it. That makes the *distance* visible as a
/// position rather than only as a number underneath, and it makes the arrow
/// stop being the only thing on the dial carrying information.
class RadarPainter extends CustomPainter {
  final RadarReadout readout;

  final Color accent;
  final Color dim;

  /// Where the peer is drawn. Falls back to [accent] when not given, which is
  /// what the existing tests construct.
  final Color? peer;

  /// Sweep phase, 0 to 1, one full turn.
  ///
  /// The sweep exists to say the screen is live. A radar that holds perfectly
  /// still is indistinguishable from a radar that has frozen, and this app
  /// spends a lot of its time showing an estimate that legitimately is not
  /// changing much. Its period is tied to roughly the peer packet rate — see
  /// [Motion.sweep] — so it is one pass per thing learnt rather than an
  /// animation running at a speed unrelated to the data.
  final double sweep;

  /// Arrival, 0 to 1. Drives the convergence flare when the pair are together.
  final double arrival;

  /// Draws the ring distances. Null omits them, which is right when there is no
  /// distance to scale against.
  final TextStyle? labelStyle;

  /// Formats a ring's radius for its label. Supplied by the screen so the dial
  /// honours the user's unit setting without knowing what that setting is.
  final String Function(double metres)? formatDistance;

  /// Everybody else in the group.
  ///
  /// Empty in a pairwise session, which is why nothing about the single-friend
  /// dial changes: the arrow, the hero number and the caption are all still
  /// about [readout] alone. These are drawn *behind* it, smaller and unlabelled
  /// with advice, because they answer "who else is around" and not "where do I
  /// walk". See [RadarDot].
  final List<RadarDot> others;

  const RadarPainter({
    required this.readout,
    required this.accent,
    required this.dim,
    this.peer,
    this.sweep = 0,
    this.arrival = 0,
    this.labelStyle,
    this.formatDistance,
    this.others = const [],
  });

  bool get stale => readout.stale;

  Color get _live => stale ? dim : accent;

  Color get _peerColour => stale ? dim : (peer ?? accent);

  @override
  void paint(Canvas canvas, Size size) {
    final centre = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 8;
    if (radius <= 0) return;

    // The metre value of the outermost ring. Null when there is no usable
    // distance, in which case the rings are drawn unlabelled and mean only
    // "here, and further away than here".
    //
    // Scaled to the *furthest* friend rather than to the focused one. A dial
    // sized for the person you are walking to would pin everybody beyond them
    // to the outer ring, where four friends at 40, 80 and 200 m all read as
    // "far", and the one who is genuinely across the venue stops being
    // distinguishable from the one just past your target.
    final scaleM = _scale(_furthest());

    _paintSweep(canvas, centre, radius);
    _paintRings(canvas, centre, radius, scaleM);

    final bearing = readout.relativeBearing;
    if (bearing == null) {
      _paintUnknown(canvas, centre, radius);
      _paintSelf(canvas, centre);
      return;
    }

    _paintCone(canvas, centre, radius, bearing);
    if (readout.pointing) _paintArrow(canvas, centre, radius, bearing);
    // Behind the focused friend, so the one the arrow is about is never
    // obscured by somebody standing between you on the dial.
    _paintOthers(canvas, centre, radius, scaleM);
    _paintPeer(canvas, centre, radius, bearing, scaleM);
    if (readout.together) _paintArrival(canvas, centre, radius);

    _paintSelf(canvas, centre);
  }

  /// The distance the dial has to reach to hold everybody.
  double? _furthest() {
    var furthest = readout.distanceM;
    for (final dot in others) {
      if (dot.focused || !dot.drawable) continue;
      final d = dot.distanceM!;
      if (furthest == null || d > furthest) furthest = d;
    }
    return furthest;
  }

  /// Everybody who is not the friend the arrow is about.
  ///
  /// A dot that cannot be placed is not drawn at all rather than drawn
  /// somewhere neutral: a mark on a dial is a claim about a direction, and the
  /// honest thing to do without one is to say nothing. The list of who is
  /// present, placed or not, belongs in text under the dial where it can say
  /// *why*.
  void _paintOthers(
    Canvas canvas,
    Offset centre,
    double radius,
    double? scaleM,
  ) {
    if (scaleM == null) return;

    for (final dot in others) {
      if (dot.focused || !dot.drawable) continue;

      final r = (dot.distanceM! / scaleM).clamp(0.0, 1.0) * radius;
      final at = centre + _polar(dot.relativeBearing!, r);

      // A relayed friend carries at least two other people's drift, and the
      // sigma it arrives with already says so — see `RelayRouter.inflatedSigma`.
      // Drawing the halo from that number is what makes "further away through
      // more people" look vaguer instead of merely smaller.
      final sigmaPx =
          (dot.sigmaM.isFinite ? dot.sigmaM / scaleM : 1.0) * radius;
      final blur = sigmaPx.clamp(3.0, radius * 0.5);

      final colour = dot.stale ? dim : (peer ?? accent);
      canvas.drawCircle(
        at,
        blur,
        Paint()
          ..color = colour.withValues(alpha: 0.14)
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, blur * 0.8),
      );
      canvas.drawCircle(
        at,
        3.5,
        Paint()
          ..style = PaintingStyle.fill
          // Dimmer than the focused friend, and hollow when relayed: the ring
          // is the visual shorthand for "this reached you through somebody
          // else", paired with the name and the via-line under the dial.
          ..color = colour.withValues(alpha: dot.relayed ? 0.45 : 0.75),
      );
      if (dot.relayed) {
        canvas.drawCircle(
          at,
          6,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = colour.withValues(alpha: 0.4),
        );
      }
    }
  }

  /// A round outer-ring value that comfortably contains the estimate.
  ///
  /// Snapped to a number a person reads without effort. An axis that says 37 m
  /// is an axis whose ring positions have to be computed rather than seen, and
  /// the whole reason to label the rings is to make the distance readable at a
  /// glance.
  static double? _scale(double? distanceM) {
    if (distanceM == null || !distanceM.isFinite || distanceM <= 0) return null;
    // Headroom, so the peer never sits exactly on the outer ring where it would
    // read as pinned to the edge rather than measured.
    final wanted = distanceM * 1.35;
    const steps = <double>[5, 10, 20, 30, 50, 75, 100, 150, 200, 300, 500, 1000];
    for (final s in steps) {
      if (wanted <= s) return s;
    }
    return null;
  }

  /// The rotating wisp.
  ///
  /// A gradient arc rather than a hard line: a crisp sweeping line reads as a
  /// measurement being taken at that bearing, which is not what is happening —
  /// nothing about this estimate is scanned. A soft trail reads as "running",
  /// which is all it is meant to say.
  void _paintSweep(Canvas canvas, Offset centre, double radius) {
    if (stale) return; // A stale reading is not live, and must not look it.
    final angle = sweep * 2 * math.pi - math.pi / 2;
    const trail = math.pi / 2.2;

    canvas.drawArc(
      Rect.fromCircle(center: centre, radius: radius),
      angle - trail,
      trail,
      true,
      Paint()
        ..shader = SweepGradient(
          startAngle: angle - trail,
          endAngle: angle,
          // Very low. The sweep has to be perceptible as movement and must not
          // be legible as a shape — at higher alpha it reads as a second cone,
          // which is the one misreading that would actively mislead.
          colors: [
            accent.withValues(alpha: 0),
            accent.withValues(alpha: 0.055),
          ],
          transform: GradientRotation(angle - trail),
        ).createShader(Rect.fromCircle(center: centre, radius: radius)),
    );
  }

  void _paintRings(
    Canvas canvas,
    Offset centre,
    double radius,
    double? scaleM,
  ) {
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = dim.withValues(alpha: 0.25);

    for (final fraction in const [0.33, 0.66, 1.0]) {
      canvas.drawCircle(centre, radius * fraction, ring);

      if (scaleM == null || labelStyle == null || formatDistance == null) {
        continue;
      }
      // Labelled up and to the right of the ring, on the diagonal, where the
      // arrow and the cone are least likely to be. Labelling due north would
      // put the text under the sweep on every pass.
      // Straight down from the centre, sitting just inside each ring. Due south
      // is the quietest part of the dial — the peer is as likely to be there as
      // anywhere, but the caption and the distance readout are directly below
      // it on screen, so the eye is already travelling that way and three small
      // numbers in a column read as one scale rather than as three labels
      // scattered around the rim.
      _text(
        canvas,
        formatDistance!(scaleM * fraction),
        centre + Offset(4, radius * fraction - 15),
        labelStyle!.copyWith(color: dim.withValues(alpha: 0.7)),
      );
    }
  }

  /// The wedge, drawn from the centre outward.
  void _paintCone(Canvas canvas, Offset centre, double radius, double bearing) {
    final half = math.min(readout.coneHalfAngle, math.pi);
    final colour = _live;

    // Canvas angles run clockwise from +x; ours run clockwise from "up", which
    // is -y. Hence the quarter turn.
    final start = bearing - half - math.pi / 2;
    final sweepAngle = 2 * half;

    final path = Path()
      ..moveTo(centre.dx, centre.dy)
      ..arcTo(
        Rect.fromCircle(center: centre, radius: radius),
        start,
        sweepAngle,
        false,
      )
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..shader = RadialGradient(
          // Three stops rather than two so the wedge fades out before the rim
          // instead of ending on a visible edge. A cone with a hard outer
          // boundary implies the uncertainty stops there, which is exactly
          // backwards — it is the direction that is bounded, not the range.
          colors: [
            colour.withValues(alpha: 0.34),
            colour.withValues(alpha: 0.12),
            colour.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.62, 1.0],
        ).createShader(Rect.fromCircle(center: centre, radius: radius)),
    );
  }

  /// A needle floating between the user and the peer.
  ///
  /// It used to be a full-width triangle running from the centre out to most of
  /// the dial, which was fine when the arrow was the only thing drawn and is
  /// wrong now: at that size it covers the centre dot, the cone and the peer
  /// node, so the dial had one loud element and three invisible ones. The
  /// arrow's job is to say *which way*; distance is the peer node's job and
  /// spread is the cone's, and it should not be large enough to obscure either.
  void _paintArrow(Canvas canvas, Offset centre, double radius, double bearing) {
    final colour = _live;
    final tip = centre + _polar(bearing, radius * 0.56);
    final backCentre = centre + _polar(bearing, radius * 0.30);

    // Perpendicular offsets for the barbs, rather than a second polar call at
    // an arbitrary angle — this keeps the width constant instead of growing
    // with the arrow's length.
    final across = _polar(bearing + math.pi / 2, radius * 0.075);
    final left = backCentre + across;
    final right = backCentre - across;
    // Notched tail, so it reads as an arrowhead rather than as a triangle.
    final tail = centre + _polar(bearing, radius * 0.36);

    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(left.dx, left.dy)
      ..lineTo(tail.dx, tail.dy)
      ..lineTo(right.dx, right.dy)
      ..close();

    // A soft glow under the arrow. Pure contrast at the centre of a dark screen
    // is where the eye goes, and this is the thing that should own it.
    canvas.drawPath(
      path,
      Paint()
        ..color = colour.withValues(alpha: 0.35)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
    );
    canvas.drawPath(path, Paint()..color = colour);
  }

  /// The peer, at its estimated range, blurred by its uncertainty.
  ///
  /// The blur radius is the sigma in the same units as the dial, so a confident
  /// estimate is a tight dot and a vague one is a cloud you cannot point at.
  /// That is the same statement the cone makes about angle, made about range —
  /// and range error was previously invisible on this screen entirely, present
  /// only as "give or take 12 m" in a sentence underneath.
  void _paintPeer(
    Canvas canvas,
    Offset centre,
    double radius,
    double bearing,
    double? scaleM,
  ) {
    final distance = readout.distanceM;
    if (scaleM == null || distance == null || readout.together) return;

    final r = (distance / scaleM).clamp(0.0, 1.0) * radius;
    final at = centre + _polar(bearing, r);

    final sigmaPx =
        (readout.sigmaM.isFinite ? readout.sigmaM / scaleM : 1.0) * radius;
    // Floored so a very confident estimate still reads as a soft node rather
    // than a hard pixel, and capped so a hopeless one does not wash the whole
    // dial out.
    final blur = sigmaPx.clamp(3.0, radius * 0.5);

    canvas.drawCircle(
      at,
      blur,
      Paint()
        ..color = _peerColour.withValues(alpha: 0.28)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, blur * 0.8),
    );
    canvas.drawCircle(
      at,
      5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = _peerColour,
    );
  }

  /// The moment the pair meet.
  ///
  /// Distance and bearing have both stopped meaning anything by this point —
  /// see the reasoning on [RadarReadout.together] — so the dial stops pretending
  /// to be a dial and becomes one expanding ring. It is the only success this
  /// app has, and it is worth drawing.
  void _paintArrival(Canvas canvas, Offset centre, double radius) {
    final t = arrival.clamp(0.0, 1.0);
    for (var i = 0; i < 2; i++) {
      final phase = (t + i * 0.5) % 1.0;
      canvas.drawCircle(
        centre,
        radius * (0.1 + phase * 0.85),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = _live.withValues(alpha: (1 - phase) * 0.55),
      );
    }
    canvas.drawCircle(
      centre,
      radius * 0.22,
      Paint()
        ..color = _live.withValues(alpha: 0.22)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 16),
    );
  }

  /// No direction to give: either nothing has been heard from the peer, or our
  /// own heading is not worth pointing with. A full faint ring rather than an
  /// arrow — the shape itself says "somewhere around here".
  void _paintUnknown(Canvas canvas, Offset centre, double radius) {
    canvas.drawCircle(
      centre,
      radius * 0.55,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = dim.withValues(alpha: 0.5),
    );
  }

  /// The user, at the centre, always.
  void _paintSelf(Canvas canvas, Offset centre) {
    canvas.drawCircle(
      centre,
      9,
      Paint()..color = (stale ? dim : accent).withValues(alpha: 0.18),
    );
    canvas.drawCircle(centre, 5, Paint()..color = stale ? dim : accent);
  }

  /// Bearing (clockwise from up) to a canvas offset.
  Offset _polar(double bearing, double r) =>
      Offset(r * math.sin(bearing), -r * math.cos(bearing));

  void _text(Canvas canvas, String s, Offset at, TextStyle style) {
    TextPainter(
      text: TextSpan(text: s, style: style),
      textDirection: TextDirection.ltr,
    )
      ..layout()
      ..paint(canvas, at);
  }

  @override
  bool shouldRepaint(RadarPainter old) =>
      old.readout.relativeBearing != readout.relativeBearing ||
      old.readout.coneHalfAngle != readout.coneHalfAngle ||
      old.readout.distanceM != readout.distanceM ||
      old.readout.sigmaM != readout.sigmaM ||
      old.readout.stale != readout.stale ||
      old.readout.pointing != readout.pointing ||
      old.readout.together != readout.together ||
      old.sweep != sweep ||
      old.arrival != arrival ||
      old.accent != accent ||
      old.dim != dim ||
      old.peer != peer ||
      !_sameDots(old.others, others);

  /// Compared field by field rather than by identity, because the dots are
  /// rebuilt from a fresh snapshot on every frame and would otherwise never
  /// compare equal — which would repaint the dial continuously and defeat the
  /// point of having a [shouldRepaint] at all.
  static bool _sameDots(List<RadarDot> a, List<RadarDot> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id ||
          a[i].relativeBearing != b[i].relativeBearing ||
          a[i].distanceM != b[i].distanceM ||
          a[i].sigmaM != b[i].sigmaM ||
          a[i].hops != b[i].hops ||
          a[i].stale != b[i].stale ||
          a[i].focused != b[i].focused) {
        return false;
      }
    }
    return true;
  }
}
