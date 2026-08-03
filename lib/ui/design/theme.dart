// CupertinoPageTransitionsBuilder lives in the cupertino library rather than
// material, so it has to be imported explicitly.
import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'palette.dart';
import 'text_styles.dart';
import 'tokens.dart';

/// The app's two themes.
///
/// Both are built here rather than inline in `MaterialApp` so that the light
/// and the dark are demonstrably the same construction with a different
/// brightness — the usual way themes drift apart is one of them getting a
/// component override the other never receives.
///
/// Dark remains the default. The original reasoning still stands and is worth
/// repeating: this app is used at night, in a dark room, by someone who may
/// well have been drinking, and a bright screen is both hostile and
/// conspicuous. What has changed is only that dark is now a *default* rather
/// than the sole option — the same app gets used in daylight to set itself up,
/// and forcing a black screen on someone doing that is its own kind of rude.
abstract final class AppTheme {
  static ThemeData dark() => _build(Brightness.dark, AppColors.dark);

  static ThemeData light() => _build(Brightness.light, AppColors.light);

  static ThemeData _build(Brightness brightness, AppColors colors) {
    final isDark = brightness == Brightness.dark;

    final scheme = ColorScheme.fromSeed(
      seedColor: kBrandSeed,
      brightness: brightness,
      // The warm secondary carries the "you found each other" moment and the
      // friendlier half of the setup flow. Left to itself, a single-seed scheme
      // makes every accent a neighbour of the seed, and the app ends up
      // entirely violet — coherent, and completely flat.
      secondary: kBrandWarm,
    ).copyWith(
      // Seeded dark surfaces come out a touch blue and a touch light. Pulled
      // down so the radar's glow has something to sit against; a dial drawn on
      // a mid-grey field loses most of its contrast range before it starts.
      surface: isDark ? const Color(0xFF0E0E14) : const Color(0xFFFBFAFF),
      surfaceContainerLowest:
          isDark ? const Color(0xFF0A0A0F) : const Color(0xFFFFFFFF),
      surfaceContainerLow:
          isDark ? const Color(0xFF13131B) : const Color(0xFFF6F5FA),
      surfaceContainer:
          isDark ? const Color(0xFF17171F) : const Color(0xFFF1EFF7),
      surfaceContainerHigh:
          isDark ? const Color(0xFF1D1D26) : const Color(0xFFEAE8F2),
      surfaceContainerHighest:
          isDark ? const Color(0xFF23232E) : const Color(0xFFE3E1ED),
    );

    final textTheme = AppTextStyles.textTheme.apply(
      bodyColor: scheme.onSurface,
      displayColor: scheme.onSurface,
    );

    // The colour for text that is present but secondary — captions, units,
    // "last reset 4 min ago". Used everywhere the old code reached for
    // `theme.hintColor`, which Material 3 does not define meaningfully.
    final muted = scheme.onSurface.withValues(alpha: isDark ? 0.62 : 0.60);

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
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
        // The status bar has to invert with the theme or it disappears into it.
        systemOverlayStyle: isDark
            ? SystemUiOverlayStyle.light.copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: scheme.surface,
                systemNavigationBarIconBrightness: Brightness.light,
              )
            : SystemUiOverlayStyle.dark.copyWith(
                statusBarColor: Colors.transparent,
                systemNavigationBarColor: scheme.surface,
                systemNavigationBarIconBrightness: Brightness.dark,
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
        color: scheme.outlineVariant.withValues(alpha: isDark ? 0.35 : 0.6),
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
          side: BorderSide(color: scheme.outlineVariant),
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
