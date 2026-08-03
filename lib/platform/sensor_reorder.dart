import '../core/events.dart';
import '../core/types.dart';
import 'sensor_batch.dart';

/// Which sensor a buffered event came from.
///
/// Only used to decide what gates the watermark, so it deliberately does not
/// enumerate every event type — anything that is not one of the estimator's
/// three inputs is [other] and rides along.
enum _Stream { imu, mag, attitude, other }

_Stream _streamOf(Event e) => switch (e) {
      ImuEvent() => _Stream.imu,
      MagEvent() => _Stream.mag,
      AttitudeEvent() => _Stream.attitude,
      _ => _Stream.other,
    };

/// Restores global timestamp order across batches that are each ordered
/// internally but not with respect to one another.
///
/// ## Why this exists
///
/// Turning on the sensor hub's hardware FIFO is the single largest battery win
/// available for a six-hour night: with `maxReportLatencyUs` set, the sensor hub
/// accumulates samples on its own low-power core and the application processor
/// stays suspended between drains, instead of waking ~10 times a second for the
/// whole night.
///
/// The cost is that the hub drains each sensor's FIFO on its own schedule. One
/// delivery can carry accelerometer samples covering the last five seconds
/// alongside magnetometer samples covering the five seconds *before* that, and
/// the next delivery fills the gap. Within any one sensor the order is perfect;
/// across sensors it is not.
///
/// `decodeSensorBatch` already merges the per-sensor arrays *within* a batch.
/// What it cannot fix is order *between* batches, because by the time the late
/// magnetometer samples arrive the accelerometer samples that follow them have
/// already been dispatched to the engine.
///
/// ## Why not just let the engine cope
///
/// It would. `Engine` processes a late event without rewinding its clock. But it
/// also *counts* every out-of-order event, and that counter is the only tripwire
/// for a native adapter that has started stamping samples with arrival time
/// instead of the hardware clock — the failure that silently destroys step
/// timing and is invisible in the data afterwards. FIFO batching would trip it
/// on every single flush and leave the diagnostic permanently red, which is the
/// same as not having it. Restoring order here keeps the counter meaning what it
/// has always meant.
///
/// ## How
///
/// A k-way merge watermark. An event may be released once every gating stream
/// has reported at least as far as its timestamp — at that point no future
/// delivery can contain anything older. Everything newer waits.
///
/// GNSS and pressure do not gate. A GNSS receiver indoors stops producing fixes
/// altogether, and the A55 has no barometer at all; letting either hold the
/// watermark would stall the estimator behind a sensor that is legitimately
/// silent. They are still *subject* to the watermark, so they come out in order —
/// they simply do not hold it back.
class SensorReorderBuffer {
  /// How far behind the newest sample the watermark may fall before order is
  /// abandoned and events are released anyway.
  ///
  /// The backstop for a gating stream that stops entirely — a magnetometer that
  /// faults, or a rate the platform silently dropped to zero. Without it a dead
  /// sensor deadlocks the estimator, which is a far worse failure than the
  /// out-of-order events this class exists to prevent.
  final Duration maxHoldback;

  /// How long a gating stream may be silent before it stops gating.
  ///
  /// Distinct from [maxHoldback]: this one drops the dead stream from the
  /// watermark until it reports again, so the buffer goes back to working
  /// properly on the streams that remain rather than repeatedly hitting the
  /// backstop.
  final Duration streamTimeout;

  /// **Both thresholds must exceed the FIFO latency in force**, and this is the
  /// trap in the whole class: a hub draining every 5 s legitimately leaves one
  /// stream's frontier 5 s behind another's, and a [streamTimeout] under that
  /// expires a perfectly healthy sensor on every single drain — which silently
  /// turns the buffer off rather than failing. Prefer [SensorReorderBuffer.forLatency]
  /// to setting these by hand.
  SensorReorderBuffer({
    this.maxHoldback = const Duration(seconds: 20),
    this.streamTimeout = const Duration(seconds: 10),
  });

  /// Thresholds derived from the FIFO latency actually requested, so the two
  /// cannot drift apart when the duty cycle changes one of them.
  ///
  /// Two drains of slack before a stream stops gating, four before order is
  /// abandoned; a floor of a second each keeps the low-latency foreground case
  /// (`latency == 0`) from expiring streams between consecutive 100 ms batches.
  factory SensorReorderBuffer.forLatency(Duration latency) {
    Duration atLeast(int seconds, int multiple) {
      final scaled = latency * multiple;
      final floor = Duration(seconds: seconds);
      return scaled > floor ? scaled : floor;
    }

    return SensorReorderBuffer(
      streamTimeout: atLeast(2, 2),
      maxHoldback: atLeast(4, 4),
    );
  }

  /// Held events, kept sorted by timestamp.
  ///
  /// A list with an insertion sort rather than a heap on purpose. Deliveries
  /// arrive already sorted and almost entirely newer than what is held, so the
  /// insertion point is at or near the end and each insert is O(1) in practice.
  final List<Event> _pending = [];

  /// Newest timestamp seen per gating stream.
  final Map<_Stream, Micros> _frontier = {};

  Micros _newestSeen = 0;
  Micros _lastReleased = -1;
  int _outOfOrderReleases = 0;
  int _backstopReleases = 0;

  /// Events released after one already released with a later timestamp.
  ///
  /// Should be zero. Non-zero means a sample arrived later than [maxHoldback]
  /// after the events around it, which is the same class of fault the engine's
  /// own counter watches for — reported here as well because this layer sees the
  /// cause and the engine only sees the symptom.
  int get outOfOrderReleases => _outOfOrderReleases;

  /// Times the [maxHoldback] backstop had to fire. Non-zero means a gating
  /// sensor went quiet for longer than the buffer is willing to wait.
  int get backstopReleases => _backstopReleases;

  /// How many events are currently held back.
  int get pendingCount => _pending.length;

  /// The current watermark: the timestamp up to which order is guaranteed.
  Micros get watermark => _watermark().t;

  /// Accepts a decoded batch and returns whatever is now safe to dispatch, in
  /// timestamp order.
  ///
  /// The returned list is frequently empty for the first few deliveries after a
  /// rate change, while the slowest gating stream catches up. That is the buffer
  /// working, not stalling.
  List<Event> add(SensorBatch batch) {
    for (final e in batch.events) {
      final stream = _streamOf(e);
      if (stream != _Stream.other) {
        final known = _frontier[stream];
        // Max, not assignment: within a stream the hub is ordered, but a
        // backstop release may already have moved this frontier past a straggler
        // and moving it backwards would re-open a window that was closed.
        if (known == null || e.t > known) _frontier[stream] = e.t;
      }
      if (e.t > _newestSeen) _newestSeen = e.t;
      _insert(e);
    }
    _expireStalledStreams();
    final mark = _watermark();
    if (mark.viaBackstop) _backstopReleases++;
    return _drain(mark.t);
  }

  /// Releases everything held, in order, regardless of the watermark.
  ///
  /// For session teardown: the last few hundred milliseconds of a recording are
  /// still data, and dropping them would put a ragged edge on every log at
  /// exactly the point the closing ground-truth mark is taken.
  List<Event> flush() => _drain(_newestSeen);

  void reset() {
    _pending.clear();
    _frontier.clear();
    _newestSeen = 0;
    _lastReleased = -1;
    _outOfOrderReleases = 0;
    _backstopReleases = 0;
  }

  void _insert(Event e) {
    // Scan from the end: deliveries are sorted and mostly newer than what is
    // held, so this lands immediately for the common case.
    var i = _pending.length;
    while (i > 0 && _pending[i - 1].t > e.t) {
      i--;
    }
    _pending.insert(i, e);
  }

  /// The lowest frontier among gating streams, or the newest sample seen when
  /// nothing is gating.
  ///
  /// Pure: [watermark] is a diagnostic the debug screen reads on every rebuild,
  /// and a getter that advanced a counter would report a backstop rate
  /// proportional to how often someone was looking at it.
  ({Micros t, bool viaBackstop}) _watermark() {
    Micros? low;
    for (final t in _frontier.values) {
      if (low == null || t < low) low = t;
    }
    if (low == null) return (t: _newestSeen, viaBackstop: false);

    final backstop = _newestSeen - maxHoldback.inMicroseconds;
    if (backstop > low) return (t: backstop, viaBackstop: true);
    return (t: low, viaBackstop: false);
  }

  /// Drops streams that have gone quiet, so one dead sensor does not hold the
  /// watermark down for the rest of the session.
  void _expireStalledStreams() {
    final cutoff = _newestSeen - streamTimeout.inMicroseconds;
    _frontier.removeWhere((_, t) => t < cutoff);
  }

  List<Event> _drain(Micros upTo) {
    if (_pending.isEmpty) return const [];

    var n = 0;
    while (n < _pending.length && _pending[n].t <= upTo) {
      n++;
    }
    if (n == 0) return const [];

    final out = _pending.sublist(0, n);
    _pending.removeRange(0, n);

    for (final e in out) {
      if (e.t < _lastReleased) _outOfOrderReleases++;
      _lastReleased = e.t;
    }
    return out;
  }
}
