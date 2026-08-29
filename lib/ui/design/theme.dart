import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'palette.dart';
import 'text_styles.dart';
import 'tokens.dart';

/// The app's theme.
///
/// There is one. The app used to build a light theme alongside this from the
/// same `_build`, on the reasoning that setup happens in daylight even if the
/// night is what the product is for. That was true and still cost a second set
/// of every surface, every semantic colour and every component override to
/// serve a mode nobody asked for — and the two drift apart the moment one of
/// them gets an override the other does not.
///
/// So: dark, always. This app is used at night, in a dark room, by someone who
/// may well have been drinking, and a bright screen is both hostile and
/// conspicuous.
abstract final class AppTheme {
  static ThemeData dark() => _build();

  static ThemeData _build() {
    const colors = AppColors.dark;

    final scheme = ColorScheme.fromSeed(
      seedColor: kBrandSeed,
      brightness: Brightness.dark,
      // The teal secondary carries the "you found each other" moment and the
      // confirmations leading to it. Left to itself, a single-seed scheme makes
      // every accent a neighbour of the seed, and the app ends up entirely one
      // blue — coherent, and completely flat.
      secondary: kBrandSignal,
    ).copyWith(
      // Dark grey with a navy cast, not neutral black. Seeded dark surfaces
      // come out both lighter and bluer than this; pulled down so the radar's
      // glow has something to sit against, since a dial drawn on a mid-grey
      // field loses most of its contrast range before it starts.
      //
      // The steps are even rather than perceptually spaced. Five containers
      // that each look like the next one dimmed is what makes a card stack read
      // as one object with depth instead of six unrelated rectangles.
      surface: const Color(0xFF0F1218),
      surfaceContainerLowest: const Color(0xFF0B0D12),
      surfaceContainerLow: const Color(0xFF141821),
      surfaceContainer: const Color(0xFF191E28),
      surfaceContainerHigh: const Color(0xFF1F2531),
      surfaceContainerHighest: const Color(0xFF27303E),
    );

    final textTheme = AppTextStyles.textTheme.apply(
      bodyColor: scheme.onSurface,
      displayColor: scheme.onSurface,
    );

    // The colour for text that is present but secondary — captions, units,
    // "last reset 4 min ago". Used everywhere the old code reached for
    // `theme.hintColor`, which Material 3 does not define meaningfully.
    final muted = scheme.onSurface.withValues(alpha: 0.62);

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      textTheme: textTheme,
      fontFamily: AppFonts.sans,
      hintColor: muted,
      splashFactory: InkSparkle.splashFactory,
      extensions: <ThemeExtension<dynamic>>[colors],

      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        foregroundColor: scheme.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: textTheme.titleLarge,
        // Light glyphs, because the bar sits on the app's own dark surface.
        systemOverlayStyle: SystemUiOverlayStyle.light.copyWith(
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: scheme.surface,
          systemNavigationBarIconBrightness: Brightness.light,
        ),
      ),

      cardTheme: CardThemeData(
        color: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: Radii.cardRadius),
      ),

      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: 0.35),
        thickness: Strokes.hairline,
        space: Spacing.md,
      ),

      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 52),
          padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.md),
          ),
          textStyle: textTheme.labelLarge,
        ),
      ),

      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(0, 48),
          padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          // Tinted with the brand rather than the neutral outline. A grey
          // hairline around a grey button is the default M3 look and reads as
          // an unfinished control; a faint navy edge reads as a chosen one.
          side: BorderSide(color: kBrandSeed.withValues(alpha: 0.45)),
          foregroundColor: scheme.onSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(Radii.md),
          ),
          textStyle: textTheme.labelLarge,
        ),
      ),

      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.xs,
          ),
          textStyle: textTheme.labelMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      ),

      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(foregroundColor: scheme.onSurface),
      ),

      listTileTheme: ListTileThemeData(
        contentPadding: const EdgeInsets.symmetric(
          horizontal: Spacing.md,
          vertical: Spacing.xxs,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
        ),
        titleTextStyle: textTheme.titleMedium,
        subtitleTextStyle: textTheme.bodySmall?.copyWith(color: muted),
        iconColor: muted,
      ),

      chipTheme: ChipThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        side: BorderSide.none,
        labelStyle: textTheme.labelMedium,
        shape: const RoundedRectangleBorder(borderRadius: Radii.pillRadius),
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.sm,
          vertical: Spacing.xxs,
        ),
      ),

      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        modalBackgroundColor: scheme.surfaceContainerLow,
        shape: const RoundedRectangleBorder(borderRadius: Radii.sheetRadius),
        showDragHandle: true,
        dragHandleColor: scheme.outlineVariant,
      ),

      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.lg),
        ),
        titleTextStyle: textTheme.headlineSmall,
        contentTextStyle: textTheme.bodyMedium?.copyWith(color: muted),
      ),

      snackBarTheme: SnackBarThemeData(
        backgroundColor: scheme.inverseSurface,
        contentTextStyle:
            textTheme.bodyMedium?.copyWith(color: scheme.onInverseSurface),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
        ),
      ),

      tabBarTheme: TabBarThemeData(
        labelStyle: textTheme.labelMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
        unselectedLabelStyle: textTheme.labelMedium,
        labelColor: scheme.primary,
        unselectedLabelColor: muted,
        indicatorSize: TabBarIndicatorSize.label,
        dividerColor: Colors.transparent,
      ),

      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? scheme.onPrimary : null,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? scheme.primary : null,
        ),
      ),

      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: scheme.primary,
        linearTrackColor: scheme.surfaceContainerHighest,
        circularTrackColor: scheme.surfaceContainerHighest,
      ),

      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainer,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: Spacing.md,
          vertical: Spacing.sm,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
          borderSide: BorderSide(color: scheme.primary, width: Strokes.thin),
        ),
        hintStyle: textTheme.bodyMedium?.copyWith(color: muted),
        labelStyle: textTheme.bodyMedium?.copyWith(color: muted),
      ),

      // Each platform gets the transition its users already expect. The default
      // on Android is a zoom that reads as heavy next to the rest of the motion
      // here; iOS keeps its edge-swipe-back, which is muscle memory and must
      // not be taken away.
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
        },
      ),
    );
  }
}

/// The muted-text colour, reached the same way everywhere.
///
/// `theme.hintColor` is set to it above, but that name says nothing about what
/// it is for; this reads correctly at the call site.
extension MutedText on BuildContext {
  Color get mutedColor => Theme.of(this).hintColor;
}
