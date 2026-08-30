import 'package:flutter/material.dart';

import '../theme.dart';
import '../tokens.dart';

/// A screen with nothing on it yet, saying why and what to do about it.
///
/// The app has several genuinely empty states — no pairing, no recordings, a
/// synthetic tab with no run loaded — and all of them previously rendered as
/// either a bare `Text` or nothing at all. An empty screen with no explanation
/// is indistinguishable from a broken one.
class EmptyState extends StatelessWidget {
  /// Drawn above the title. A [CustomPaint] illustration where there is one,
  /// otherwise an [Icon].
  final Widget? illustration;

  final IconData? icon;
  final String title;

  /// One line under the title, saying what would fill this space.
  ///
  /// Optional. Some empty states are self-evident from their title and the
  /// button under it, and a sentence explaining what "Nobody yet" means is
  /// text for its own sake.
  final String? message;

  /// The single thing this state is asking for. Optional: some empty states are
  /// simply waiting and have nothing to offer.
  final (String, VoidCallback)? action;

  const EmptyState({
    super.key,
    required this.title,
    this.message,
    this.illustration,
    this.icon,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (illustration != null)
              illustration!
            else if (icon != null)
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHigh,
                  shape: BoxShape.circle,
                ),
                child: Icon(icon, size: 32, color: context.mutedColor),
              ),
            const SizedBox(height: Spacing.lg),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall,
            ),
            if (message != null) ...[
              const SizedBox(height: Spacing.xs),
              Text(
                message!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: context.mutedColor),
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: Spacing.lg),
              FilledButton(onPressed: action!.$2, child: Text(action!.$1)),
            ],
          ],
        ),
      ),
    );
  }
}
