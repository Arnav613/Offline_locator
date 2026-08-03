import 'package:flutter/material.dart';

import '../../core/model.dart';

/// Names the active tier honestly, including when it is bad. The moment users
/// catch the app displaying confident nonsense, they stop believing the arrow.
///
/// Shared between the radar and the developer screens deliberately: the tier
/// shown to a user at 2am and the tier printed on a debug readout have to be
/// the same words, or a bug report and the code stop describing the same thing.
class TierChip extends StatelessWidget {
  final RangingTier tier;

  const TierChip({super.key, required this.tier});

  @override
  Widget build(BuildContext context) {
    final (label, color) = switch (tier) {
      RangingTier.ranged => ('RANGED', Colors.greenAccent),
      RangingTier.global => ('GPS', Colors.tealAccent),
      RangingTier.linked => ('LINKED', Colors.lightBlueAccent),
      RangingTier.stale => ('STALE', Colors.orangeAccent),
      RangingTier.lost => ('LOST', Colors.redAccent),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(label,
          style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w700)),
    );
  }
}
