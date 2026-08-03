import 'package:flutter/material.dart';

/// A labelled block of `(name, value)` rows. The debug screens are almost
/// entirely made of these, and the fixed label column is what makes a number
/// that changed easy to spot while walking.
class Section extends StatelessWidget {
  final String title;
  final List<(String, String)> rows;
  final Widget? trailing;

  const Section({super.key, required this.title, required this.rows, this.trailing});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(title, style: theme.textTheme.titleMedium),
                ?trailing,
              ],
            ),
            const SizedBox(height: 8),
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 140,
                      child: Text(label,
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: theme.hintColor)),
                    ),
                    Expanded(
                      child: Text(value,
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(fontFeatures: const [])),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
