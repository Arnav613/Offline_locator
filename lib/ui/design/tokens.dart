import 'package:flutter/material.dart';

/// The measurements every screen shares.
///
/// Before this file the app had no spacing system: padding was whatever number
/// the widget was written with, and the same visual gap appeared as 8 in one
/// screen and 12 in the next. That is invisible in any single screen and very
/// visible across five of them, because the eye reads inconsistent rhythm as
/// unfinished long before it can say why.
///
/// Nothing here is a preference. A scale exists so that "a bit more space" is a
/// choice between two defined values rather than a free number, which is the
/// only thing that keeps a codebase this size from drifting again.
abstract final class Spacing {
  /// Hairline separation — icon to its label, digit to its unit.
  static const double xxs = 4;

  /// Within a single line of related things.
  static const double xs = 8;

  /// Between rows inside one card.
  static const double sm = 12;

  /// The default. Card padding, list gaps.
  static const double md = 16;

  /// Between cards, and between a section and the next.
  static const double lg = 24;

  /// Screen margins on the setup flow, where the content is a paragraph and
  /// wants breathing room.
  static const double xl = 32;

  /// Around the one thing a screen is about — the dial, the QR code.
  static const double xxl = 48;

  /// Standard page inset. Used by every screen body.
  static const EdgeInsets page = EdgeInsets.symmetric(horizontal: md);

  /// Standard card inset.
  static const EdgeInsets card = EdgeInsets.all(md);
}

/// Corner radii.
///
/// Consumer-warm rather than instrument-sharp: the setup flow is meant to feel
/// approachable, and the radar earns its precision from typography and the
/// drawing itself rather than from hard corners.
abstract final class Radii {
  static const double xs = 8;
  static const double sm = 12;
  static const double md = 16;
  static const double lg = 20;
  static const double xl = 28;

  /// Anything that should read as a pill regardless of its height.
  static const double pill = 999;

  static const BorderRadius cardRadius = BorderRadius.all(Radius.circular(md));
  static const BorderRadius sheetRadius =
      BorderRadius.vertical(top: Radius.circular(xl));
  static const BorderRadius pillRadius = BorderRadius.all(Radius.circular(pill));
}

/// How long things take, and how they get there.
///
/// The durations are grouped by what the motion is *for*, not by length, because
/// the question at a call site is always "is this a state change or a page
/// change" and never "do I want 200 or 250 ms".
abstract final class Motion {
  /// A control acknowledging a touch. Below this and it reads as an instant
  /// jump; much above and the control feels sticky.
  static const Duration instant = Duration(milliseconds: 120);

  /// The default. A value changing, a chip recolouring, a card appearing.
  static const Duration quick = Duration(milliseconds: 220);

  /// Something entering or leaving the screen under its own weight — banners,
  /// sheets.
  static const Duration moderate = Duration(milliseconds: 380);

  /// Deliberately slow, and only for moments that deserve to be watched: the
  /// two dots meeting on arrival, the onboarding illustrations.
  static const Duration slow = Duration(milliseconds: 700);

  /// One turn of the radar sweep.
  ///
  /// Not arbitrary. It is close to the rate at which the peer's position packet
  /// actually arrives, so the sweep is roughly "one pass per thing we learn"
  /// rather than an animation running at a speed unrelated to the data. A sweep
  /// spinning faster than the estimate updates is the screen implying a
  /// liveness it does not have.
  static const Duration sweep = Duration(milliseconds: 2400);

  /// Standard easing. Fast out, slow in — motion that decelerates into place
  /// reads as a thing arriving rather than a thing being drawn.
  static const Curve standard = Curves.easeOutCubic;

  /// For values that can move in either direction and should not overshoot,
  /// such as an animated distance.
  static const Curve smooth = Curves.easeInOut;

  /// Entrances that should feel like they landed.
  static const Curve entrance = Curves.easeOutBack;
}

/// Line weights for everything drawn on a canvas.
///
/// Shared by the radar, the charts and the track view so that a 1 px grid line
/// means the same thing in all three.
abstract final class Strokes {
  /// Grid lines, rings, axes — structure the eye should be able to ignore.
  static const double hairline = 1;

  /// A secondary data series, or a boundary.
  static const double thin = 1.5;

  /// The primary data series.
  static const double regular = 2;

  /// The one line on a chart that matters most.
  static const double thick = 3;
}
