import 'dart:collection';
import 'dart:math' as math;

/// One point on a chart.
///
/// [t] is seconds since the session started rather than a wall clock. The whole
/// debug surface shares that origin, which is what lets a strip chart, the
/// timeline and a `.olog` replay be read against each other — and it sidesteps
/// the clock-skew problem the engine already has to deal with between two
/// phones.
class SeriesPoint {
  final double t;
  final double value;

  /// Half-width of the uncertainty band at this point, or null where the series
  /// does not carry one.
  final double? sigma;

  const SeriesPoint(this.t, this.value, {this.sigma});
}

/// A fixed-capacity, append-only history of one signal.
///
/// The debug screens sample at sensor rates over sessions that run for hours,
/// so an unbounded `List` is a memory leak with a UI attached. This drops the
/// oldest point once it is full, which is the correct behaviour for a live
/// strip chart: what is on screen is a window, and anything older than the
/// window is not being drawn anyway.
///
/// Deliberately dumb — no interpolation, no resampling, no smoothing. Every one
/// of those is a decision about what the data means, and those decisions belong
/// in the engine or in the caller, not in a chart's storage. A chart that
/// quietly smooths is a chart that hides the noise you opened it to see.
class TimeSeries {
  final int capacity;

  /// What this series is, for the legend and the axis label.
  final String name;

  /// Appended to every axis tick — 'm', 'dBm', 'Hz', '°'.
  final String unit;

  final ListQueue<SeriesPoint> _points;

  TimeSeries({
    required this.name,
    this.unit = '',
    this.capacity = 900,
  }) : _points = ListQueue<SeriesPoint>(capacity);

  UnmodifiableListView<SeriesPoint> get points =>
      UnmodifiableListView(_points);

  bool get isEmpty => _points.isEmpty;

  bool get isNotEmpty => _points.isNotEmpty;

  int get length => _points.length;

  SeriesPoint? get latest => _points.isEmpty ? null : _points.last;

  /// Adds a point, evicting the oldest if full.
  ///
  /// Out-of-order timestamps are accepted rather than rejected. The sensor
  /// streams genuinely do deliver them — `EngineStats.outOfOrderEvents` counts
  /// exactly that — and a chart that silently drops those points would hide the
  /// very defect the debug screen exists to expose. They draw as a visible
  /// backwards kink, which is the honest rendering.
  void add(double t, double value, {double? sigma}) {
    if (value.isNaN || value.isInfinite) return;
    if (_points.length >= capacity) _points.removeFirst();
    _points.addLast(SeriesPoint(t, value, sigma: sigma));
  }

  void clear() => _points.clear();

  /// The value range over points at or after [fromT], padded so a flat line
  /// does not collapse to zero height.
  ///
  /// Includes the sigma bands where present — a band clipped by the axis is
  /// worse than no band, because it reads as a band that stops.
  ({double min, double max}) range({double fromT = double.negativeInfinity}) {
    double lo = double.infinity;
    double hi = double.negativeInfinity;
    for (final p in _points) {
      if (p.t < fromT) continue;
      final s = p.sigma ?? 0;
      lo = math.min(lo, p.value - s);
      hi = math.max(hi, p.value + s);
    }
    if (lo == double.infinity) return (min: 0, max: 1);
    if ((hi - lo).abs() < 1e-9) return (min: lo - 0.5, max: hi + 0.5);
    final pad = (hi - lo) * 0.08;
    return (min: lo - pad, max: hi + pad);
  }
}

/// Something that happened at an instant, drawn as a vertical rule on a chart
/// or a marker on a timeline lane.
///
/// This is the piece the old debug screen had no equivalent of at all. A
/// rendezvous shows up in the numbers as a sigma that suddenly drops, and
/// without the event marked alongside it there is no way to tell that drop from
/// the filter converging on its own — which is precisely the distinction
/// anybody debugging the fusion needs to make.
class SeriesEvent {
  final double t;
  final String label;

  /// Longer than an instant — a walk-together window, a stretch with no link.
  /// Null for point events.
  final double? endT;

  const SeriesEvent(this.t, this.label, {this.endT});

  bool get isSpan => endT != null && endT! > t;
}

/// A contiguous stretch during which some enum held one value.
///
/// The timeline's tier, link-state and motion lanes are all sequences of these.
/// Built by [SpanRecorder] rather than by hand so that the "did the value
/// change" logic exists once.
class StateSpan<T> {
  final double startT;

  /// Null while the span is still open — i.e. this is the current state.
  final double? endT;

  final T value;

  const StateSpan({required this.startT, required this.value, this.endT});

  double endOr(double now) => endT ?? now;

  StateSpan<T> closedAt(double t) =>
      StateSpan(startT: startT, value: value, endT: t);
}

/// Turns a stream of "the value is X at time T" into a list of spans.
///
/// Only records a boundary when the value actually changes, so a lane that sat
/// in one state for an hour is one span rather than fifty thousand identical
/// samples. That matters: the timeline is drawn every frame.
class SpanRecorder<T> {
  final int maxSpans;
  final List<StateSpan<T>> _spans = [];

  SpanRecorder({this.maxSpans = 400});

  List<StateSpan<T>> get spans => List.unmodifiable(_spans);

  T? get current => _spans.isEmpty ? null : _spans.last.value;

  void observe(double t, T value) {
    if (_spans.isNotEmpty && _spans.last.value == value) return;
    if (_spans.isNotEmpty) {
      _spans[_spans.length - 1] = _spans.last.closedAt(t);
    }
    _spans.add(StateSpan(startT: t, value: value));
    // Drops from the front, same reasoning as TimeSeries: the oldest hour of a
    // long session is not on screen and not worth holding.
    if (_spans.length > maxSpans) _spans.removeAt(0);
  }

  void clear() => _spans.clear();
}
