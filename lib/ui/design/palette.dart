import 'package:flutter/material.dart';

import '../../core/model.dart';

/// The brand seed.
///
/// Navy. The app is a compass you hold in a dark room, and the two products it
/// sits next to in someone's head — a maps app and a torch — are both blue for
/// the same reason: it is the hue that reads as instrumentation rather than as
/// decoration.
///
/// It replaces a violet that came from nowhere in particular. Violet is what a
/// Material 3 scheme produces when nobody chooses, and a surface generated
/// entirely from an unchosen seed looks generated.
///
/// Light enough to clear 4.5:1 as text on the darkest container, saturated
/// enough not to grey out at the one-pixel widths the radar draws it.
const Color kBrandSeed = Color(0xFF3B6FE0);

/// The second brand colour: arrival.
///
/// It carries one moment — the phones are together, stop walking — plus the
/// confirmations along the way that lead to it. That is a small budget, and
/// spending it on a colour the eye reads as *good news* rather than as
/// *warning* is the point.
///
/// Teal rather than the orange this used to be. Orange against violet was two
/// unrelated hues sharing a screen; teal sits a fixed distance from the navy on
/// the cool side, so the two never fight and arrival still cannot be mistaken
/// for the brand.
const Color kBrandSignal = Color(0xFF23D6B0);

/// The colours the app assigns *meaning* to.
///
/// The rest of the palette comes from [ColorScheme.fromSeed], which is good at
/// producing a coherent set of surfaces and terrible at producing "this sensor
/// is dead" — a seeded scheme has `error` and nothing else, so before this
/// existed the meaningful colours were raw `Colors.greenAccent`-style constants
/// scattered through the widgets, agreeing with nothing and named after their
/// hue rather than after what they meant.
///
/// Everything here is reached through
/// `Theme.of(context).extension<AppColors>()!`, or more conveniently through
/// the `context.appColors` getter at the bottom of this file.
///
/// ## One brightness
///
/// There used to be a light set here as well. It is gone, and so is the
/// Appearance toggle: this app is used at night, in a dark room, often by
/// someone who has been drinking, and a bright screen is both hostile and
/// conspicuous. Maintaining a second set of twenty-one semantic colours for a
/// mode the product does not want was carrying a liability to look thorough.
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
  ///
  /// Sits in the brand's own family, several steps lighter than the seed. That
  /// is deliberate now that the seed is blue: the ordinary working state should
  /// look like the app, and the tier nobody needs to react to is the right
  /// place to spend the quietest colour. Lifted well clear of [kBrandSeed] in
  /// lightness so a chip never disappears into a button behind it.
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

  /// What the estimator believes. The subject of every plot, and so the one
  /// series that follows the brand.
  final Color seriesEstimate;

  /// GPS truth. Deliberately never fed back into the estimate, and drawn in a
  /// colour that reads as a reference rather than as another opinion.
  final Color seriesTruth;

  /// The peer's own reported track.
  ///
  /// The one warm colour left in the app. It survived the move off orange
  /// because a chart is the single place where separation beats brand
  /// coherence: this line is drawn on top of three cool ones, and making it a
  /// fourth cool one to match the theme would cost more than it buys.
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

  /// The app's semantic colours. There is only the one set.
  ///
  /// Retuned around the navy seed rather than carried over. Three of these had
  /// to move and the rest did not: `tierLinked` was a near-indigo that a blue
  /// primary would have swallowed, and `seriesEstimate` and its band were
  /// derived from the old violet, so they follow the seed by construction. The
  /// warm end of the tier ramp is unchanged, because what it means — you should
  /// feel something about this one — did not change with the brand.
  static const AppColors dark = AppColors(
    tierRanged: Color(0xFF5EEAD4),
    tierGlobal: Color(0xFF67C8F0),
    tierLinked: Color(0xFF8FA9F0),
    tierStale: Color(0xFFF0B429),
    tierLost: Color(0xFFF2647A),
    confidenceHigh: Color(0xFF5EEAD4),
    confidenceMedium: Color(0xFFF0B429),
    confidenceLow: Color(0xFFF2647A),
    statusOk: Color(0xFF4ADE80),
    statusDegraded: Color(0xFFF0B429),
    statusDead: Color(0xFFF2647A),
    statusUnsupported: Color(0xFF6B7480),
    seriesEstimate: Color(0xFF7AA0FF),
    seriesTruth: Color(0xFF4ADE80),
    seriesPeer: Color(0xFFE0A96D),
    seriesRaw: Color(0xFF64748B),
    seriesBand: Color(0x337AA0FF),
    seriesEvent: Color(0xFF23D6B0),
    chartGrid: Color(0x1FFFFFFF),
    chartAxis: Color(0x66FFFFFF),
    chartSurface: Color(0xFF141821),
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

  /// A QR code's quiet zone and modules. Fixed for scannability.
  static const Color qrBackground = Color(0xFFFFFFFF);
  static const Color qrForeground = Color(0xFF0F1218);
}

/// Shorthand for the extension lookup, which is otherwise a mouthful at every
/// call site.
extension AppColorsContext on BuildContext {
  /// The app's semantic colours.
  ///
  /// Falls back to the built-in set rather than asserting the extension is
  /// installed. [AppTheme] always installs it, so in the app this never fires —
  /// but a widget test that pumps a bare `MaterialApp`, or any future route
  /// built under someone else's theme, would otherwise crash on a colour
  /// lookup. A screen rendering in slightly wrong greens is a bug; a screen
  /// that throws instead of rendering is an outage, and this is not a
  /// difference worth an exception over.
  AppColors get appColors =>
      Theme.of(this).extension<AppColors>() ?? AppColors.dark;
}
