import 'package:flutter/material.dart';

/// The two families, named once.
abstract final class AppFonts {
  /// Prose and UI.
  static const String sans = 'Inter';

  /// Numbers that change.
  static const String mono = 'IBMPlexMono';
}

/// Type roles.
///
/// The app previously used `theme.textTheme.displayMedium` and friends
/// directly, which meant the distance readout and any other large number were
/// the same style by coincidence rather than by decision. These are named for
/// what they are used for, so changing "the big number on the radar" is one
/// edit rather than a search for every `displayMedium`.
abstract final class AppTextStyles {
  /// The base text theme, applied to both brightnesses.
  ///
  /// Colours are deliberately absent — `ThemeData` resolves those against the
  /// scheme. Specifying them here would produce text that is the right shape
  /// and the wrong colour in one of the two themes, which is the failure mode
  /// this whole file exists to prevent.
  static const TextTheme textTheme = TextTheme(
    displayLarge: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 52,
      height: 1.05,
      fontWeight: FontWeight.w700,
      letterSpacing: -1.5,
    ),
    displayMedium: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 40,
      height: 1.1,
      fontWeight: FontWeight.w700,
      letterSpacing: -1,
    ),
    displaySmall: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 32,
      height: 1.15,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.5,
    ),
    headlineMedium: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 26,
      height: 1.2,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.4,
    ),
    headlineSmall: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 21,
      height: 1.25,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.2,
    ),
    titleLarge: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 18,
      height: 1.3,
      fontWeight: FontWeight.w600,
    ),
    titleMedium: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 16,
      height: 1.35,
      fontWeight: FontWeight.w600,
    ),
    titleSmall: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 14,
      height: 1.35,
      fontWeight: FontWeight.w600,
    ),
    bodyLarge: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 16,
      height: 1.5,
      fontWeight: FontWeight.w400,
    ),
    bodyMedium: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 14,
      height: 1.5,
      fontWeight: FontWeight.w400,
    ),
    bodySmall: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 12.5,
      height: 1.45,
      fontWeight: FontWeight.w400,
    ),
    labelLarge: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 15,
      height: 1.2,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.1,
    ),
    labelMedium: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 13,
      height: 1.2,
      fontWeight: FontWeight.w500,
    ),
    labelSmall: TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: 11,
      height: 1.2,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.6,
    ),
  );

  /// Tabular figures, on every one of the mono styles below.
  ///
  /// This is the whole reason a second family is bundled. Proportional digits
  /// have different advance widths, so a value ticking 8 → 11 → 9 shifts
  /// everything after it and a column of debug numbers never aligns. With
  /// tabular figures the glyphs share a width and the readout holds still,
  /// which is the difference between a number you can watch and a number you
  /// have to re-read.
  static const List<FontFeature> _tabular = [FontFeature.tabularFigures()];

  /// The distance on the radar. The largest thing in the app.
  static const TextStyle heroNumeric = TextStyle(
    fontFamily: AppFonts.mono,
    fontSize: 64,
    height: 1,
    fontWeight: FontWeight.w500,
    letterSpacing: -2,
    fontFeatures: _tabular,
  );

  /// The unit beside [heroNumeric] — "m". Sized to sit on its baseline without
  /// competing with it.
  static const TextStyle heroUnit = TextStyle(
    fontFamily: AppFonts.sans,
    fontSize: 22,
    height: 1,
    fontWeight: FontWeight.w500,
  );

  /// A headline figure on a card — a stat tile's value.
  static const TextStyle numericLarge = TextStyle(
    fontFamily: AppFonts.mono,
    fontSize: 24,
    height: 1.1,
    fontWeight: FontWeight.w500,
    letterSpacing: -0.5,
    fontFeatures: _tabular,
  );

  /// The default for a value in a labelled row. Most of the debug surface.
  static const TextStyle numeric = TextStyle(
    fontFamily: AppFonts.mono,
    fontSize: 14,
    height: 1.35,
    fontWeight: FontWeight.w400,
    fontFeatures: _tabular,
  );

  /// Chart axis ticks and other numbers that must stay out of the way.
  static const TextStyle numericSmall = TextStyle(
    fontFamily: AppFonts.mono,
    fontSize: 11,
    height: 1.2,
    fontWeight: FontWeight.w400,
    fontFeatures: _tabular,
  );

  /// Tier chips, section eyebrows, and anything else set in caps.
  ///
  /// Uppercase needs the extra tracking; without it capitals set at 11px read
  /// as a solid block.
  static const TextStyle overline = TextStyle(
    fontFamily: AppFonts.sans,
    fontSize: 11,
    height: 1.2,
    fontWeight: FontWeight.w700,
    letterSpacing: 0.9,
  );
}
