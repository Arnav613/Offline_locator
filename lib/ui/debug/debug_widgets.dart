import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../design/design.dart';

/// A labelled block of `(name, value)` rows. The debug screens are almost
/// entirely made of these, and the fixed label column is what makes a number
/// that changed easy to spot while walking.
///
/// Now a thin wrapper over [AppCard] and [MetricRow] rather than its own
/// `Card` and hand-rolled rows. That is what puts every number in the app on
/// tabular figures: values used to be set in the prose face, so a readout
/// ticking 8 → 11 → 9 shifted the text around it and no two rows lined up.
///
/// ## The warning convention
///
/// Several call sites append `<-- something is wrong` to a value string. Rather
/// than make every one of them restructure, [Section] recognises the marker and
/// promotes the row: the arrow is stripped, the remark moves under the label,
/// and the value turns the degraded colour. A warning nobody notices is a
/// warning that did not happen, and these are the rows that matter most.
class Section extends StatelessWidget {
  final String title;
  final List<(String, String)> rows;
  final Widget? trailing;

  /// One line under the title, for sections whose purpose is not obvious.
  final String? subtitle;

  const Section({
    super.key,
    required this.title,
    required this.rows,
    this.trailing,
    this.subtitle,
  });

  /// How call sites flag a row that is reporting a fault.
  static const String warningMarker = '<--';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: theme.textTheme.titleSmall),
                    if (subtitle != null)
                      Text(
                        subtitle!,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: context.mutedColor),
                      ),
                  ],
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: Spacing.xs),
          for (final (label, value) in rows) _row(context, label, value),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, String label, String value) {
    final index = value.indexOf(warningMarker);
    if (index < 0) {
      return MetricRow(label: label, value: value, numeric: _looksNumeric(value));
    }
    return MetricRow(
      label: label,
      note: value.substring(index + warningMarker.length).trim(),
      value: value.substring(0, index).trim(),
      valueColor: context.appColors.statusDegraded,
      numeric: _looksNumeric(value.substring(0, index)),
      trailing: const StatusDot(status: HealthStatus.degraded, size: 8),
    );
  }

  /// Whether to set a value in the monospaced face.
  ///
  /// Crude on purpose. Getting it wrong costs a slightly differently-shaped
  /// string; getting it *right* for the numbers is what makes a column of them
  /// readable, and those are the ones that start with a digit or a sign.
  static bool _looksNumeric(String value) {
    final t = value.trim();
    if (t.isEmpty) return false;
    final c = t.codeUnitAt(0);
    return (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x2B || t == '-';
  }
}

/// Radians to degrees.
///
/// Lives here rather than in `lib/core/` deliberately: the engine works in
/// radians throughout and should never acquire a reason not to. Degrees are a
/// presentation concern, and this is the only place in the app that needs them.
double degrees(double radians) => radians * 180 / math.pi;
