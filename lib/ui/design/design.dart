/// The design system, in one import.
///
/// Every screen pulls from here rather than reaching into the individual files,
/// so adding a token or a shared widget is one export and not a sweep through
/// twenty import blocks.
///
/// The one rule that matters: nothing under `lib/core/` may import this, or
/// anything else under `lib/ui/`. The estimator has to stay runnable on a
/// laptop through the replay harness, which means it cannot depend on Flutter's
/// widget layer at all.
library;

export 'charts/series.dart';
export 'charts/sparkline.dart';
export 'charts/strip_chart.dart';
export 'charts/timeline_chart.dart';
export 'palette.dart';
export 'text_styles.dart';
export 'theme.dart';
export 'tokens.dart';
export 'widgets/avatar.dart';
export 'widgets/cards.dart';
export 'widgets/empty_state.dart';
export 'widgets/metrics.dart';
export 'widgets/status.dart';
