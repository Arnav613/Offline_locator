@Tags(['real-log'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/replay/file_sink.dart';
import 'package:offline_location/platform/sensor_batch.dart';
import 'package:offline_location/platform/sensor_reorder.dart';

/// The claim Phase 6 rests on: **turning on hardware FIFO batching changes when
/// samples arrive and nothing else.**
///
/// It is worth asserting against the real walk rather than a synthetic, because
/// the thing that could break it is subtle and data-dependent. The engine is not
/// a pure function of the multiset of events — the step detector carries filter
/// state across samples, and `HeadingTracker` integrates — so feeding it the same
/// events in a different order gives a different answer. The reorder buffer's
/// entire job is to make sure that does not happen, and the only convincing proof
/// is the trajectory coming out bit-identical over fifteen minutes of real
/// walking.
///
/// A weaker version of this test — same events, same *set*, positions close to
/// within a metre — would pass even with the buffer removed entirely, because a
/// few hundred out-of-order samples move the closing position by less than that.
/// So this asserts exact equality.
const _logPath = 'logs/2026-08-01_183725.olog';

/// Splits a log's events into deliveries that imitate a sensor hub draining each
/// sensor's FIFO on its own schedule.
///
/// ## Draining by time, not by sample count
///
/// The obvious simulation — take N samples from each stream per round — is
/// wrong, and wrong in a way that quietly invalidates the test. Streams run at
/// different rates (125 Hz IMU against 20 Hz magnetometer here), so a fixed
/// sample count advances them at different *wall-clock* speeds and they diverge
/// without bound: by the end of a fifteen-minute log the attitude stream sits
/// minutes behind the accelerometer. No sensor hub behaves that way — the whole
/// contract of `maxReportLatencyUs` is that nothing is held longer than it — and
/// the reorder buffer correctly gives up on a stream that far behind, so the test
/// measures the backstop rather than the merge.
///
/// Each stream is therefore drained up to a *target time* that advances by
/// [latency] each round, staggered per stream by up to one full latency so they
/// slide against one another the way real FIFOs do. That reproduces the failure
/// this all exists for — a delivery carrying accelerometer samples from the last
/// five seconds alongside magnetometer samples from the five seconds before —
/// while keeping the divergence bounded, which is the part that makes it a fair
/// model.
List<SensorBatch> _simulateFifoBursts(
  List<Event> events, {
  Duration latency = const Duration(seconds: 5),
}) {
  final perStream = <String, List<Event>>{};
  // Original position of every event, so deliveries can be sorted by
  // (timestamp, arrival) rather than timestamp alone.
  //
  // Sorting on the timestamp by itself is not good enough, and the reason is
  // worth keeping: `List.sort` is not stable, samples from different sensors do
  // share timestamps, and permuting two events at the same microsecond changes
  // the trajectory by a few centimetres over fifteen minutes. That is far too
  // small to matter to the product and far too large to ignore in a test
  // claiming exact equality — and it would be measuring an artefact of this
  // function, not of the buffer. The real pipeline makes the matching guarantee
  // deliberately: see `_mergeSorted` in sensor_batch.dart, which uses a
  // strictly-less comparison precisely so a replay is reproducible.
  final order = Map<Event, int>.identity();

  for (final e in events) {
    // Only the streams a sensor hub actually buffers. User actions and link
    // events do not come from the hub and are not part of this path.
    final key = switch (e) {
      ImuEvent() => 'imu',
      MagEvent() => 'mag',
      AttitudeEvent() => 'att',
      BaroEvent() => 'baro',
      GpsEvent() => 'gps',
      _ => 'skip',
    };
    if (key == 'skip') continue;
    order[e] = order.length;
    (perStream[key] ??= []).add(e);
  }
  if (perStream.isEmpty) return const [];

  int byTimeThenArrival(Event a, Event b) =>
      a.t != b.t ? a.t.compareTo(b.t) : order[a]!.compareTo(order[b]!);

  // Fractions of one latency by which each stream's drain lags the round. Fixed
  // rather than random so a failure is reproducible.
  const lag = {'imu': 0.0, 'att': 0.6, 'mag': 0.9, 'baro': 0.3, 'gps': 0.5};

  final step = latency.inMicroseconds;
  final cursors = {for (final k in perStream.keys) k: 0};
  final start = events.first.t;
  final end = events.last.t;

  final batches = <SensorBatch>[];
  for (var round = 1; ; round++) {
    final now = start + round * step;
    final delivery = <Event>[];

    for (final entry in perStream.entries) {
      final list = entry.value;
      var at = cursors[entry.key]!;
      final target = now - ((lag[entry.key] ?? 0.0) * step).round();
      while (at < list.length && list[at].t <= target) {
        delivery.add(list[at]);
        at++;
      }
      cursors[entry.key] = at;
    }

    if (delivery.isNotEmpty) {
      // Sorted within the delivery, which is what `decodeSensorBatch`
      // guarantees and all it guarantees.
      delivery.sort(byTimeThenArrival);
      batches.add(SensorBatch(events: delivery));
    }

    if (now > end + step) break;
  }

  // Anything the staggered targets left behind.
  final tail = <Event>[];
  for (final entry in perStream.entries) {
    tail.addAll(entry.value.sublist(cursors[entry.key]!));
  }
  if (tail.isNotEmpty) {
    tail.sort(byTimeThenArrival);
    batches.add(SensorBatch(events: tail));
  }

  return batches;
}

void main() {
  final file = File(_logPath);
  if (!file.existsSync()) {
    test('batching equivalence', () {}, skip: 'no $_logPath on this machine');
    return;
  }

  late List<Event> sensorEvents;
  late DeviceCapabilities capabilities;

  setUpAll(() async {
    final log = await readLogFile(_logPath);
    capabilities = log.header.capabilities;
    sensorEvents = log.events
        .where((e) =>
            e is ImuEvent ||
            e is MagEvent ||
            e is AttitudeEvent ||
            e is BaroEvent ||
            e is GpsEvent)
        .toList(growable: false);
  });

  test('the FIFO simulation really does reorder, or this test proves nothing', () {
    final batches = _simulateFifoBursts(sensorEvents);
    final flat = [for (final b in batches) ...b.events];

    // Counted the way the engine counts it — events arriving behind the running
    // maximum — rather than as adjacent inversions, which would report roughly
    // one per delivery and badly understate the disorder. Every sample in a
    // late-draining magnetometer burst is out of order against the accelerometer
    // samples already through, and it is all of them the buffer has to hold.
    var late = 0;
    var high = flat.first.t;
    for (final e in flat) {
      if (e.t < high) {
        late++;
      } else {
        high = e.t;
      }
    }

    expect(batches.length, greaterThan(100));
    expect(late, greaterThan(10000),
        reason: 'the simulated bursts arrive in order, so the buffer is untested');
  });

  test('a batched session produces the identical trajectory to an unbatched one', () {
    final direct = Engine(selfCapabilities: capabilities);
    for (final e in sensorEvents) {
      direct.handle(e);
    }

    final batched = Engine(selfCapabilities: capabilities);
    final buffer = SensorReorderBuffer.forLatency(const Duration(seconds: 5));
    for (final batch in _simulateFifoBursts(sensorEvents)) {
      for (final e in buffer.add(batch)) {
        batched.handle(e);
      }
    }
    for (final e in buffer.flush()) {
      batched.handle(e);
    }

    final a = direct.snapshot();
    final b = batched.snapshot();

    expect(b.stepCount, a.stepCount);
    expect(b.selfPosition.x, a.selfPosition.x);
    expect(b.selfPosition.y, a.selfPosition.y);
    expect(b.selfHeading, a.selfHeading);
    expect(buffer.outOfOrderReleases, 0);
  });

  test('the engine sees no out-of-order events through the buffer', () {
    // The tripwire this whole design exists to protect: the engine's
    // out-of-order counter has to keep meaning "an adapter is timestamping
    // wrongly" rather than "batching is on".
    final engine = Engine(selfCapabilities: capabilities);
    final buffer = SensorReorderBuffer.forLatency(const Duration(seconds: 5));

    for (final batch in _simulateFifoBursts(sensorEvents)) {
      for (final e in buffer.add(batch)) {
        engine.handle(e);
      }
    }
    for (final e in buffer.flush()) {
      engine.handle(e);
    }

    expect(engine.snapshot().stats.outOfOrderEvents, 0);
  });

  test('without the buffer the same deliveries trip the counter', () {
    // The control. If this ever passes with zero, the simulation has stopped
    // reordering and the three tests above are vacuous.
    final engine = Engine(selfCapabilities: capabilities);
    for (final batch in _simulateFifoBursts(sensorEvents)) {
      for (final e in batch.events) {
        engine.handle(e);
      }
    }

    expect(engine.snapshot().stats.outOfOrderEvents, greaterThan(1000));
  });
}
