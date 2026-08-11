import 'package:flutter/material.dart';

import '../../core/model.dart';

/// The brand seed.
///
/// Kept from the original theme. It was the app's only design token, and there
/// is no reason to spend the identity change on a colour nobody was unhappy
/// with; everything else in this file is built around it.
const Color kBrandSeed = Color(0xFF7C5CFF);

/// A secondary brand hue, used for the "found each other" state and for the
/// warm half of the consumer flow.
///
/// Chosen to sit far from the seed on the wheel without being its complement —
/// complements vibrate against each other at small sizes, which is exactly the
/// size everything on the radar is.
const Color kBrandWarm = Color(0xFFFFB35C);

/// The colours the app assigns *meaning* to.
///
/// The rest of the palette comes from [ColorScheme.fromSeed], which is good at
/// producing a coherent set of surfaces and terrible at producing "this sensor
/// is dead" — a seeded scheme has `error` and nothing else, so before this
/// existed the meaningful colours were raw `Colors.greenAccent`-style constants
/// scattered through the widgets. Those ignore the theme entirely: they are the
/// same value in light mode, where several of them are close to invisible.
///
/// Everything here is resolved per brightness and reached through
/// `Theme.of(context).extension<AppColors>()!`, or more conveniently through
/// the `context.appColors` getter at the bottom of this file.
///
/// ## Hue is never the only channel
///
/// Five ranging tiers distinguished only by colour is a readout that says
/// nothing to the ~8% of men with a red/green deficiency, and says nothing to
/// anybody at all in direct sunlight. Every semantic colour here is paired with
/// an icon ([tierIcon], [statusIcon]) and, where it appears as a chip, a text
/// label. The colour is the fast channel, not the only one.
@immutable
class AppColors extends ThemeExtension<AppColors> {
  // --- Ranging tiers -------------------------------------------------------
  // Ordered best to worst. The progression is deliberately not a rainbow: the
  // top three are cool and calm because they are all "working", and the bottom
  // two warm and then hot because they are the only two the user should feel
  // anything about.

  /// UWB. Centimetre truth — the only tier that is genuinely a measurement of
  /// the distance rather than an inference about it.
  final Color tierRanged;

  /// Both phones can see satellites. Does not drift, which is the property that
  /// makes it worth its own colour rather than a shade of the one below.
  final Color tierGlobal;

  /// Connected, dead reckoning with radio range folded in. The normal indoor
  /// case, and therefore the one that must look ordinary rather than degraded.
  final Color tierLinked;

  /// The link is gone; this is the last thing we knew, ageing.
  final Color tierStale;

  /// Nothing recent enough to show.
  final Color tierLost;

  // --- Confidence ----------------------------------------------------------
  // Used by ConfidenceBar and the uncertainty cone. Distinct from the tier
  // colours on purpose: a good tier with a bad sigma is a real state, and if
  // the two scales shared colours it would be unreadable.

  final Color confidenceHigh;
  final Color confidenceMedium;
  final Color confidenceLow;

  // --- Sensor / subsystem health -------------------------------------------

  final Color statusOk;
  final Color statusDegraded;
  final Color statusDead;

  /// A subsystem this device does not have at all — no barometer, no UWB.
  /// Absence is not a fault and must not be drawn as one.
  final Color statusUnsupported;

  // --- Data series ---------------------------------------------------------
  // The debug charts and the track view draw these against each other, so they
  // are defined together and must stay mutually distinguishable.

  /// What the estimator believes. The subject of every plot.
  final Color seriesEstimate;

  /// GPS truth. Deliberately never fed back into the estimate, and drawn in a
  /// colour that reads as a reference rather than as another opinion.
  final Color seriesTruth;

  /// The peer's own reported track.
  final Color seriesPeer;

  /// A raw, unsmoothed input — RSSI before the median filter, for instance.
  /// Drawn faintly under its smoothed version.
  final Color seriesRaw;

  /// A one-sigma band around a series.
  final Color seriesBand;

  /// A correction event marked on a chart or a path: rendezvous, align,
  /// walk-together.
  final Color seriesEvent;

  // --- Chart furniture -----------------------------------------------------

  final Color chartGrid;
  final Color chartAxis;
  final Color chartSurface;

  const AppColors({
    required this.tierRanged,
    required this.tierGlobal,
    required this.tierLinked,
    required this.tierStale,
    required this.tierLost,
    required this.confidenceHigh,
    required this.confidenceMedium,
    required this.confidenceLow,
    required this.statusOk,
    required this.statusDegraded,
    required this.statusDead,
    required this.statusUnsupported,
    required this.seriesEstimate,
    required this.seriesTruth,
    required this.seriesPeer,
    required this.seriesRaw,
    required this.seriesBand,
    required this.seriesEvent,
    required this.chartGrid,
    required this.chartAxis,
    required this.chartSurface,
  });

  /// Dark is the default brightness, so these are the values that were tuned
  /// first; the light set below is derived from them by darkening rather than
  /// by picking again, which is what keeps the two themes recognisably the same
  /// product.
  static const AppColors dark = AppColors(
    tierRanged: Color(0xFF5EEAD4),
    tierGlobal: Color(0xFF7DD3FC),
    tierLinked: Color(0xFFA5B4FC),
    tierStale: Color(0xFFFBBF24),
    tierLost: Color(0xFFFB7185),
    confidenceHigh: Color(0xFF5EEAD4),
    confidenceMedium: Color(0xFFFBBF24),
    confidenceLow: Color(0xFFFB7185),
    statusOk: Color(0xFF4ADE80),
    statusDegraded: Color(0xFFFBBF24),
    statusDead: Color(0xFFFB7185),
    statusUnsupported: Color(0xFF6B7280),
    seriesEstimate: Color(0xFF9F87FF),
    seriesTruth: Color(0xFF4ADE80),
    seriesPeer: Color(0xFFFFB35C),
    seriesRaw: Color(0xFF64748B),
    seriesBand: Color(0x339F87FF),
    seriesEvent: Color(0xFF7DD3FC),
    chartGrid: Color(0x1FFFFFFF),
    chartAxis: Color(0x66FFFFFF),
    chartSurface: Color(0xFF15151E),
  );

  /// Light mode.
  ///
  /// The same hues at lower lightness and higher saturation. Accents that read
  /// well on a near-black surface are washed out on a near-white one — the dark
  /// set's `tierRanged` in particular is close to unreadable as text on white —
  /// so each is darkened until it clears contrast against a light surface
  /// rather than reused as-is.
  static const AppColors light = AppColors(
    tierRanged: Color(0xFF0D9488),
    tierGlobal: Color(0xFF0284C7),
    tierLinked: Color(0xFF4F46E5),
    tierStale: Color(0xFFB45309),
    tierLost: Color(0xFFBE123C),
    confidenceHigh: Color(0xFF0D9488),
    confidenceMedium: Color(0xFFB45309),
    confidenceLow: Color(0xFFBE123C),
    statusOk: Color(0xFF15803D),
    statusDegraded: Color(0xFFB45309),
    statusDead: Color(0xFFBE123C),
    statusUnsupported: Color(0xFF9CA3AF),
    seriesEstimate: Color(0xFF6D48F0),
    seriesTruth: Color(0xFF15803D),
    seriesPeer: Color(0xFFC2620A),
    seriesRaw: Color(0xFF94A3B8),
    seriesBand: Color(0x336D48F0),
    seriesEvent: Color(0xFF0284C7),
    chartGrid: Color(0x14000000),
    chartAxis: Color(0x66000000),
    chartSurface: Color(0xFFF6F5FA),
  );

  /// The colour for a tier, so the radar chip and every debug readout agree.
  Color forTier(RangingTier tier) => switch (tier) {
        RangingTier.ranged => tierRanged,
        RangingTier.global => tierGlobal,
        RangingTier.linked => tierLinked,
        RangingTier.stale => tierStale,
        RangingTier.lost => tierLost,
      };

  /// Grades a one-sigma distance error into the three confidence colours.
  ///
  /// The thresholds are in metres and are about what the number is *for*: under
  /// 5 m you can see the person once you are pointed at them, and past 15 m the
  /// arrow is pointing at a general area rather than a person.
  Color forSigma(double sigmaM) {
    if (sigmaM <= 5) return confidenceHigh;
    if (sigmaM <= 15) return confidenceMedium;
    return confidenceLow;
  }

  @override
  AppColors copyWith({
    Color? tierRanged,
    Color? tierGlobal,
    Color? tierLinked,
    Color? tierStale,
    Color? tierLost,
    Color? confidenceHigh,
    Color? confidenceMedium,
    Color? confidenceLow,
    Color? statusOk,
    Color? statusDegraded,
    Color? statusDead,
    Color? statusUnsupported,
    Color? seriesEstimate,
    Color? seriesTruth,
    Color? seriesPeer,
    Color? seriesRaw,
    Color? seriesBand,
    Color? seriesEvent,
    Color? chartGrid,
    Color? chartAxis,
    Color? chartSurface,
  }) {
    return AppColors(
      tierRanged: tierRanged ?? this.tierRanged,
      tierGlobal: tierGlobal ?? this.tierGlobal,
      tierLinked: tierLinked ?? this.tierLinked,
      tierStale: tierStale ?? this.tierStale,
      tierLost: tierLost ?? this.tierLost,
      confidenceHigh: confidenceHigh ?? this.confidenceHigh,
      confidenceMedium: confidenceMedium ?? this.confidenceMedium,
      confidenceLow: confidenceLow ?? this.confidenceLow,
      statusOk: statusOk ?? this.statusOk,
      statusDegraded: statusDegraded ?? this.statusDegraded,
      statusDead: statusDead ?? this.statusDead,
      statusUnsupported: statusUnsupported ?? this.statusUnsupported,
      seriesEstimate: seriesEstimate ?? this.seriesEstimate,
      seriesTruth: seriesTruth ?? this.seriesTruth,
      seriesPeer: seriesPeer ?? this.seriesPeer,
      seriesRaw: seriesRaw ?? this.seriesRaw,
      seriesBand: seriesBand ?? this.seriesBand,
      seriesEvent: seriesEvent ?? this.seriesEvent,
      chartGrid: chartGrid ?? this.chartGrid,
      chartAxis: chartAxis ?? this.chartAxis,
      chartSurface: chartSurface ?? this.chartSurface,
    );
  }

  @override
  AppColors lerp(AppColors? other, double t) {
    if (other == null) return this;
    Color c(Color a, Color b) => Color.lerp(a, b, t)!;
    return AppColors(
      tierRanged: c(tierRanged, other.tierRanged),
      tierGlobal: c(tierGlobal, other.tierGlobal),
      tierLinked: c(tierLinked, other.tierLinked),
      tierStale: c(tierStale, other.tierStale),
      tierLost: c(tierLost, other.tierLost),
      confidenceHigh: c(confidenceHigh, other.confidenceHigh),
      confidenceMedium: c(confidenceMedium, other.confidenceMedium),
      confidenceLow: c(confidenceLow, other.confidenceLow),
      statusOk: c(statusOk, other.statusOk),
      statusDegraded: c(statusDegraded, other.statusDegraded),
      statusDead: c(statusDead, other.statusDead),
      statusUnsupported: c(statusUnsupported, other.statusUnsupported),
      seriesEstimate: c(seriesEstimate, other.seriesEstimate),
      seriesTruth: c(seriesTruth, other.seriesTruth),
      seriesPeer: c(seriesPeer, other.seriesPeer),
      seriesRaw: c(seriesRaw, other.seriesRaw),
      seriesBand: c(seriesBand, other.seriesBand),
      seriesEvent: c(seriesEvent, other.seriesEvent),
      chartGrid: c(chartGrid, other.chartGrid),
      chartAxis: c(chartAxis, other.chartAxis),
      chartSurface: c(chartSurface, other.chartSurface),
    );
  }
}

/// The icon that travels with each tier's colour.
///
/// Separate from [AppColors] because it does not vary by brightness, and
/// top-level so that the radar chip, the hub card and the debug timeline cannot
/// disagree about which glyph means "GPS".
IconData tierIcon(RangingTier tier) => switch (tier) {
      RangingTier.ranged => Icons.center_focus_strong,
      RangingTier.global => Icons.satellite_alt,
      RangingTier.linked => Icons.bluetooth_connected,
      RangingTier.stale => Icons.history,
      RangingTier.lost => Icons.signal_cellular_nodata,
    };

/// The word for each tier.
///
/// Moved off [TierChip] so that debug readouts, timeline lanes and log labels
/// can all use it without depending on a widget. The original constraint still
/// holds and is the reason this is one function: the tier a user sees at 2am and
/// the tier printed on a diagnostic have to be the same word, or a bug report
/// and the code stop describing the same thing.
String tierLabel(RangingTier tier) => switch (tier) {
      RangingTier.ranged => 'RANGED',
      RangingTier.global => 'GPS',
      RangingTier.linked => 'LINKED',
      RangingTier.stale => 'STALE',
      RangingTier.lost => 'LOST',
    };

/// One sentence saying what the tier actually means, for the places that have
/// room for it — the detail sheet and the hub card.
///
/// These describe where the **direction** comes from, which is what the tier
/// names. The distance can be coming from somewhere else entirely and often is;
/// the detail sheet says which, because it has the room to be exact and this
/// does not.
String tierExplanation(RangingTier tier) => switch (tier) {
      RangingTier.ranged =>
        'Pointing by radio time-of-flight. This is as good as it gets.',
      RangingTier.global =>
        'Both phones can see satellites, so the direction does not drift.',
      RangingTier.linked =>
        'Connected. Pointing by counting steps, corrected by signal strength.',
      RangingTier.stale => 'Out of range. Showing the last thing we knew.',
      RangingTier.lost => 'Nothing recent enough to show.',
    };

/// Fixed colours for surfaces the theme must not touch.
///
/// The camera preview and the QR code are the two places in the app where a
/// colour is not a style choice. A QR code has to be dark-on-light to scan, and
/// controls floating over a live camera feed have to be white with a scrim
/// behind them because the thing underneath is whatever the room happens to
/// look like.
///
/// These were already hardcoded in `scan_screen.dart` and `pair_screen.dart`.
/// Naming them here does not change any pixel; it records that they are
/// deliberate, so the next person sweeping the codebase for unthemed colours
/// does not "fix" them into invisibility.
abstract final class FixedSurfaces {
  /// Foreground on a camera preview.
  static const Color cameraForeground = Color(0xFFFFFFFF);

  /// Secondary text on a camera preview.
  static const Color cameraForegroundMuted = Color(0xB3FFFFFF);

  /// The scrim that makes the above legible over an arbitrary scene.
  static const Color cameraScrim = Color(0x8A000000);

  /// A QR code's quiet zone and modules. Fixed for scannability, in both
  /// themes.
  static const Color qrBackground = Color(0xFFFFFFFF);
  static const Color qrForeground = Color(0xFF12121A);
}

/// Shorthand for the extension lookup, which is otherwise a mouthful at every
/// call site.
extension AppColorsContext on BuildContext {
  /// The semantic colours for the ambient theme.
  ///
  /// Falls back to the built-in set for the ambient brightness rather than
  /// asserting the extension is installed. [AppTheme] always installs it, so in
  /// the app this never fires — but a widget test that pumps a bare
  /// `MaterialApp`, or any future route built under someone else's theme, would
  /// otherwise crash on a colour lookup. A screen rendering in slightly wrong
  /// greens is a bug; a screen that throws instead of rendering is an outage,
  /// and this is not a difference worth an exception over.
  AppColors get appColors {
    final theme = Theme.of(this);
    return theme.extension<AppColors>() ??
        (theme.brightness == Brightness.dark
            ? AppColors.dark
            : AppColors.light);
  }
}
