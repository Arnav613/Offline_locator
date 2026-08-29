import 'package:flutter/material.dart';

/// A person, drawn as an initial in a tinted disc.

class Avatar extends StatelessWidget {
  final String name;
  final double size;

  /// Overrides the derived hue. For the one place a person is not being
  /// identified by their name — the user's own profile, which is always the
  /// brand colour because there is only ever one of them.
  final Color? color;

  const Avatar({super.key, required this.name, this.size = 44, this.color});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final tint = color ?? _tint(name, theme.colorScheme);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.15),
        shape: BoxShape.circle,
        border: Border.all(color: tint.withValues(alpha: 0.35)),
      ),
      alignment: Alignment.center,
      child: Text(
        initial(name),
        style: theme.textTheme.titleLarge?.copyWith(
          color: tint,
          fontSize: size * 0.4,
          height: 1,
        ),
      ),
    );
  }

  /// First letter, or a neutral glyph for someone who was never named.
  ///
  /// An "F" in a circle for the default "your friend" reads as a name they
  /// chose, which is worse than admitting there is no name.
  static String initial(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'your friend') return '•';
    return trimmed.characters.first.toUpperCase();
  }

  /// A stable colour per name.
  ///
  /// The point is only that two friends in a list are not the same disc; the
  /// hue carries no meaning and must never be the only way to tell them apart,
  /// which is why the name is always written beside it. Drawn from the theme's
  /// own accents rather than from arbitrary hues so a list of friends still
  /// looks like this app.
  static Color _tint(String name, ColorScheme scheme) {
    final palette = [
      scheme.primary,
      scheme.secondary,
      scheme.tertiary,
    ];
    final hash = name.trim().toLowerCase().codeUnits
        .fold<int>(7, (a, c) => (a * 31 + c) & 0x7fffffff);
    return palette[hash % palette.length];
  }
}
