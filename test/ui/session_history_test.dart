import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/engine_config.dart';
import 'package:offline_location/core/engine_state.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/types.dart';
import 'package:offline_location/ui/debug/session_history.dart';

/// [SessionHistory] is what turns a memoryless engine into something a
/// developer screen can plot, so what is asserted here is that it records the
/// *transitions* — the things that were previously invisible — rather than the
/// instantaneous values, which were always on screen.
///
/// Driven through a real [Engine] rather than hand-built snapshots: the point
/// of the class is that it survives whatever the engine actually emits, and a
/// fixture built from what the engine is believed to emit tests nothing.
void main() {
  /// Runs a session forward at 10 Hz, feeding the history from real snapshots.
  ///
  /// Returns the snapshots as well, so a test can replay one out of order.
  ({SessionHistory history, List<EngineState> snapshots}) run({
    required int seconds,
    void Function(Engine e, Micros t)? each,
  }) {
    final e = Engine(
      selfCapabilities: const DeviceCapabilities(platform: 'android'),
      config: const EngineConfig(),
    );
    final h = SessionHistory();
    final snapshots = <EngineState>[];

    e.handle(const UserActionEvent(0, action: UserAction.sessionStart));
    for (var i = 0; i <= seconds * 10; i++) {
      final t = i * (kMicrosPerSecond ~/ 10);
      e.handle(ImuEvent(t, accel: const Vec3(0, 0, 9.81), gyro: Vec3.zero));
      each?.call(e, t);
      final snapshot = e.snapshot();
      snapshots.add(snapshot);
      h.add(snapshot);
    }
    return (history: h, snapshots: snapshots);
  }

  test('records nothing before a session has started', () {
    final h = SessionHistory();
    expect(h.isEmpty, isTrue);
    expect(h.now, 0);
  });

  test('follows the engine clock, not a wall clock', () {
    // What makes a replayed recording draw the same picture it drew live.
    final s = run(seconds: 30);
    expect(s.history.now, closeTo(30, 0.2));
  });

  test('holds a bounded amount of a long session', () {
    // The debug screens sample at sensor rates over sessions that run for
    // hours; an unbounded list here is a memory leak with a UI attached.
    final s = run(seconds: 400);
    expect(s.history.sigma.length, lessThanOrEqualTo(900));
    expect(s.history.tiers.spans.length, lessThanOrEqualTo(400));
    expect(s.history.events.length, lessThanOrEqualTo(500));
  });

  test('the tier lane records the transition, not every sample', () {
    final s = run(seconds: 60);
    final spans = s.history.tiers.spans;
    expect(spans, isNotEmpty);
    // Consecutive spans must differ, or the lane is a list of samples wearing a
    // span's clothes and the timeline is unusable.
    for (var i = 1; i < spans.length; i++) {
      expect(spans[i].value, isNot(spans[i - 1].value));
    }
    // Every span but the last is closed; the last is the current state.
    for (var i = 0; i < spans.length - 1; i++) {
      expect(spans[i].endT, isNotNull);
    }
    expect(spans.last.endT, isNull);
  });

  test('a correction that was applied lands as an event', () {
    final s = run(
      seconds: 30,
      each: (e, t) {
        if (t == 5 * kMicrosPerSecond) {
          e.handle(UserActionEvent(t, action: UserAction.rendezvous));
        }
      },
    );
    expect(
      s.history.events.map((e) => e.label),
      contains('rendezvous'),
      reason: 'a correction that leaves no mark cannot be told apart from the '
          'filter converging on its own',
    );
  });

  test('a correction the engine refused leaves no mark', () {
    // Alignment needs an established heading; with the phone flat and still
    // there is none, and the engine drops the request. The timeline has to show
    // that nothing happened, because a marker here would send someone hunting
    // for why a correction that was never applied did not help.
    final s = run(
      seconds: 30,
      each: (e, t) {
        if (t == 5 * kMicrosPerSecond) {
          e.handle(UserActionEvent(t, action: UserAction.align));
        }
      },
    );
    expect(s.history.events.map((e) => e.label), isNot(contains('align')));
  });

  /// The walk-together window was the only span this recorded, and it has been
  /// removed. Kept as a test that the actions still *decode* — they survive so
  /// logs made before the removal open — while producing nothing.
  test('a walk-together action from an old log is decoded and ignored', () {
    final s = run(
      seconds: 40,
      each: (e, t) {
        if (t == 5 * kMicrosPerSecond) {
          e.handle(UserActionEvent(t, action: UserAction.walkTogetherStart));
        }
        if (t == 20 * kMicrosPerSecond) {
          e.handle(UserActionEvent(t, action: UserAction.walkTogetherEnd));
        }
      },
    );
    expect(s.history.events.where((e) => e.isSpan), isEmpty);
  });

  test('clearing leaves it indistinguishable from a fresh one', () {
    // A second recording drawn on top of the first one's tail is worse than no
    // chart, because it looks like a discontinuity in one run.
    final s = run(seconds: 30);
    s.history.clear();
    expect(s.history.isEmpty, isTrue);
    expect(s.history.now, 0);
    expect(s.history.sigma.isEmpty, isTrue);
    expect(s.history.tiers.spans, isEmpty);
    expect(s.history.events, isEmpty);
  });

  test('a snapshot from the past is dropped rather than drawn backwards', () {
    // Spans with negative durations draw as bands running backwards, which is
    // both unreadable and a lie about what happened.
    final s = run(seconds: 20);
    final before = s.history.now;
    s.history.add(s.snapshots[10]);
    expect(s.history.now, before);
  });
}
