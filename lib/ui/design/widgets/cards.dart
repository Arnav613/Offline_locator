import 'package:flutter/material.dart';

import '../theme.dart';
import '../tokens.dart';

/// The container everything sits in.
///
/// Every screen in this app was previously building its own `Container` with a
/// hand-written `BoxDecoration`, which is how the codebase ended up with four
/// different corner radii and three different border alphas for what is
/// visually one thing. This is that one thing.
class AppCard extends StatelessWidget {
  final Widget child;

  /// Inset around [child]. Defaults to [Spacing.card].
  final EdgeInsetsGeometry? padding;

  /// Tints the card and gives it a matching border.
  ///
  /// Used for cards that carry a state — a banner about a dead sensor, a
  /// confirmed rendezvous. Null leaves the card neutral, which is the right
  /// answer for the large majority.
  final Color? accent;

  /// Makes the whole card a tap target. The ripple is clipped to the radius.
  final VoidCallback? onTap;

  /// Draws a border on a neutral card. Off by default: on a dark surface the
  /// elevation change alone is enough, and outlining every card produces a
  /// screen that looks like a spreadsheet.
  final bool outlined;

  const AppCard({
    super.key,
    required this.child,
    this.padding,
    this.accent,
    this.onTap,
    this.outlined = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = this.accent;

    final decoration = BoxDecoration(
      color: accent == null
          ? theme.colorScheme.surfaceContainerLow
          // Low alpha on purpose. A tinted card has to read as "this card is
          // about something" without becoming the loudest thing on screen — the
          // accent's job here is to be recognised, not to be read.
          : accent.withValues(alpha: 0.10),
      borderRadius: Radii.cardRadius,
      border: accent != null
          ? Border.all(color: accent.withValues(alpha: 0.35))
          : outlined
              ? Border.all(color: theme.colorScheme.outlineVariant)
              : null,
    );

    final body = Padding(
      padding: padding ?? Spacing.card,
      child: child,
    );

    if (onTap == null) {
      return DecoratedBox(decoration: decoration, child: body);
    }

    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: decoration,
        child: InkWell(
          onTap: onTap,
          borderRadius: Radii.cardRadius,
          child: body,
        ),
      ),
    );
  }
}

/// The label above a group of cards.
///
/// [action] is for the one thing the section can do — "Reset", "Fit to data" —
/// which otherwise ends up as a stray button with no obvious owner.
class SectionHeader extends StatelessWidget {
  final String title;

  /// One line under the title, for sections whose purpose is not obvious from
  /// two words. Most sections do not need it and should not have it.
  final String? subtitle;

  final IconData? icon;
  final Widget? action;

  const SectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xs, top: Spacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: context.mutedColor),
            const SizedBox(width: Spacing.xs),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: theme.textTheme.titleMedium),
                if (subtitle != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      subtitle!,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: context.mutedColor),
                    ),
                  ),
              ],
            ),
          ),
          ?action,
        ],
      ),
    );
  }
}

/// Vertical rhythm between cards in a scrolling column.
///
/// A named widget rather than a `SizedBox(height: 12)` repeated ninety times,
/// so the gap between cards is one number.
class CardGap extends StatelessWidget {
  const CardGap({super.key});

  @override
  Widget build(BuildContext context) => const SizedBox(height: Spacing.sm);
}

/// The gap between one section and the next.
class SectionGap extends StatelessWidget {
  const SectionGap({super.key});

  @override
  Widget build(BuildContext context) => const SizedBox(height: Spacing.lg);
}
