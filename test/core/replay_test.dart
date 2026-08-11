import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/core/engine.dart';
import 'package:offline_location/core/events.dart';
import 'package:offline_location/core/model.dart';
import 'package:offline_location/core/replay/log_format.dart';
import 'package:offline_location/core/replay/player.dart';
import 'package:offline_location/core/replay/recorder.dart';
import 'package:offline_location/core/replay/synthetic.dart';
import 'package:offline_location/core/types.dart';

const _a55 = DeviceCapabilities(platform: 'android');

LogRecorder _recorder(MemoryLogSink sink, {String label = 'test'}) {
  final r = LogRecorder(sink);
  r.writeHeader(LogHeader(
    sessionId: 'test-session',
    startedAtUnixMs: 1700000000000,
    label: label,
    device: 'test-device',
    capabilities: _a55,
  ));
  return r;
}

void main() {
  group('recorder', () {
    test('refuses to record before a header is written', () {
      final r = LogRecorder(MemoryLogSink());
      expect(
        () => r.record(const ImuEvent(0, accel: Vec3.zero, gyro: Vec3.zero)),
        throwsStateError,
      );
    });

    test('refuses a second header', () {
      final sink = MemoryLogSink();
      final r = _recorder(sink);
      expect(
        () => r.writeHeader(LogHeader(
          sessionId: 'x',
          startedAtUnixMs: 0,
          capabilities: _a55,
        )),
        throwsStateError,
      );
    });

    test('tracks event count and recorded span', () {
      final sink = MemoryLogSink();
      final r = _recorder(sink);
      r.record(const ImuEvent(0, accel: Vec3.zero, gyro: Vec3.zero));
      r.record(ImuEvent((30 * kMicrosPerSecond).round(),
          accel: Vec3.zero, gyro: Vec3.zero));

      expect(r.eventCount, 2);
      expect(r.span, const Duration(seconds: 30));
    });
  });

  group('round trip', () {
    test('header, events and annotations survive record then parse', () {
      final sink = MemoryLogSink();
      final r = _recorder(sink, label: 'closed loop, A55 in pocket');
      r.record(const ImuEvent(0, accel: Vec3(0, 9.8, 0), gyro: Vec3.zero));
      r.annotate(const LogAnnotation(
          t: 0, label: 'ground_truth', knownPosition: Vec2.zero));
      r.record(const MagEvent(1000, field: Vec3(0, 48, 0)));
      r.record(const UserActionEvent(2000, action: UserAction.rendezvous));
      r.annotate(const LogAnnotation(
          t: 3000, label: 'ground_truth', knownPosition: Vec2(1, 2)));

      final log = LogPlayer.parse(sink.lines);

      expect(log.header.label, 'closed loop, A55 in pocket');
      expect(log.header.device, 'test-device');
      expect(log.header.capabilities.platform, 'android');
      expect(log.events.length, 3);
      expect(log.annotations.length, 2);
      expect(log.errors, isEmpty);
      expect(log.annotationsLabelled('ground_truth').last.knownPosition,
          const Vec2(1, 2));
    });

    test('a log with no header is rejected', () {
      expect(() => LogPlayer.parse(['{"t":0,"e":"imu","a":[0,0,0],"g":[0,0,0]}']),
          throwsA(isA<FormatException>()));
    });

    test('a log from a newer format version is rejected rather than misread', () {
      final sink = MemoryLogSink();
      LogRecorder(sink).writeHeader(LogHeader(
        sessionId: 'future',
        startedAtUnixMs: 0,
        version: kLogVersion + 1,
        capabilities: _a55,
      ));
      expect(() => LogPlayer.parse(sink.lines), throwsA(isA<FormatException>()));
    });

    test('a truncated tail is reported, not thrown', () {
      // A capture cut short by a crash or a flat battery is still worth
      // replaying up to the break — that is often the log that matters most.
      final sink = MemoryLogSink();
      final r = _recorder(sink);
      r.record(const ImuEvent(0, accel: Vec3.zero, gyro: Vec3.zero));
      final lines = [...sink.lines, '{"t":1000,"e":"imu","a":[0,0'];

      final log = LogPlayer.parse(lines);
      expect(log.events.length, 1);
      expect(log.errors.length, 1);
      expect(log.errors.first.$1, 3, reason: 'line number of the bad tail');
    });

    test('blank lines are skipped', () {
      final sink = MemoryLogSink();
      _recorder(sink).record(const ImuEvent(0, accel: Vec3.zero, gyro: Vec3.zero));
      final log = LogPlayer.parse([...sink.lines, '', '   ']);
      expect(log.events.length, 1);
      expect(log.errors, isEmpty);
    });

    test('events are sorted by timestamp, ties keeping recorded order', () {
      final sink = MemoryLogSink();
      final r = _recorder(sink);
      r.record(const MagEvent(5000, field: Vec3(0, 48, 0)));
      r.record(const ImuEvent(1000, accel: Vec3.zero, gyro: Vec3.zero));
      r.record(const BaroEvent(1000, pressurePa: 101325));

      final log = LogPlayer.parse(sink.lines);
      expect(log.events.map((e) => e.t), [1000, 1000, 5000]);
      expect(log.events[0], isA<ImuEvent>(),
          reason: 'stable sort preserves recorded order within a timestamp');
      expect(log.events[1], isA<BaroEvent>());
    });
  });

  group('determinism', () {
    // The property the entire architecture rests on. If replaying a log can
    // produce a different answer than the live session did, then a bug seen on
    // a Friday night cannot be reproduced on Monday, and the replay harness is
    // worthless however fast it runs.
    test('replaying the same log twice yields identical state', () {
      final synthetic = SyntheticWalk.generate(SyntheticConfig.closedLoop());
      final log = LogPlayer.parse(synthetic.lines);

      final first = Engine(selfCapabilities: log.header.capabilities);
      final second = Engine(selfCapabilities: log.header.capabilities);
      first.handleAll(log.events);
      second.handleAll(log.events);

      final a = first.snapshot();
      final b = second.snapshot();

      expect(a.now, b.now);
      expect(a.stepCount, b.stepCount);
      expect(a.selfPosition, b.selfPosition);
      expect(a.tier, b.tier);
      expect(a.rangeSource, b.rangeSource);
      expect(a.bearingSource, b.bearingSource);
      expect(a.stats.toJson(), b.stats.toJson());
    });

    test('asking twice gives the same answer twice', () {
      // Snapshotting is a pure query and has to stay one. The live UI samples it
      // on a frame timer and the replay tool samples it once at the end, so
      // anything the selection remembered between calls — a latch, a smoothing
      // window, a "what did I choose last time" — would make two engines fed
      // byte-identical events disagree purely because one was asked more often.
      //
      // That failure would not show up in the comparison above, which snapshots
      // each engine exactly once. Hence this, which is the test that would
      // catch hysteresis being added to the core rather than to the UI.
      final log = LogPlayer.parse(SyntheticWalk.generate(
              SyntheticConfig.closedLoop(danceDuration: Duration.zero))
          .lines);
      final engine = Engine(selfCapabilities: log.header.capabilities);
      engine.handleAll(log.events);

      final once = engine.snapshot();
      final twice = engine.snapshot();
      final thrice = engine.snapshot();

      for (final s in [twice, thrice]) {
        expect(s.tier, once.tier);
        expect(s.rangeSource, once.rangeSource);
        expect(s.bearingSource, once.bearingSource);
        expect(s.relativeRangeM, once.relativeRangeM);
        expect(s.relativeBearingRad, once.relativeBearingRad);
        expect(s.relativeSigmaM, once.relativeSigmaM);
      }
    });

    test('a log serialised, parsed and re-serialised is byte-identical', () {
      final synthetic = SyntheticWalk.generate(
          SyntheticConfig.closedLoop(danceDuration: Duration.zero));
      final log = LogPlayer.parse(synthetic.lines);

      final sink = MemoryLogSink();
      final r = LogRecorder(sink)..writeHeader(log.header);
      r.recordAll(log.events);

      final reparsed = LogPlayer.parse(sink.lines);
      expect(reparsed.events.length, log.events.length);
      for (var i = 0; i < log.events.length; i++) {
        expect(reparsed.events[i].toJson(), log.events[i].toJson());
      }
    });

    test('annotations never reach the engine', () {
      // Ground truth must not be able to influence the estimate it is used to
      // score, so it is deliberately not part of the Event union.
      final synthetic = SyntheticWalk.generate(SyntheticConfig.closedLoop());
      final log = LogPlayer.parse(synthetic.lines);

      expect(log.annotations, isNotEmpty);
      expect(log.events.any((e) => e.kind == kAnnotationTag), isFalse);
      expect(log.events.any((e) => e.kind == kHeaderTag), isFalse);
    });
  });

  group('scoring against marks', () {
    /// A log whose only events are IMU samples, plus two marks partway through.
    ParsedLog markedLog() {
      final sink = MemoryLogSink();
      final r = _recorder(sink);
      for (var i = 0; i < 100; i++) {
        r.record(ImuEvent(i * 10000, accel: const Vec3(0, 0, 9.8), gyro: Vec3.zero));
      }
      r.annotate(const LogAnnotation(t: 250000, label: 'ground_truth', knownPosition: Vec2.zero));
      r.annotate(const LogAnnotation(t: 750000, label: 'ground_truth', knownPosition: Vec2.zero));
      return LogPlayer.parse(sink.lines);
    }

    test('captures engine state at each mark, not at the end of the log', () {
      // The whole point: the estimator's position at the closing mark is the
      // measurement. Its position at the end of the recording includes the walk
      // back to the coat check, which is not drift.
      final log = markedLog();
      final result = LogPlayer.replayAnnotated(
        Engine(selfCapabilities: _a55),
        log,
      );

      expect(result.marks, hasLength(2));
      expect(result.marks.first.state.now, lessThanOrEqualTo(250000));
      expect(result.marks.last.state.now, lessThanOrEqualTo(750000));
      expect(result.marks.last.state.now, greaterThan(result.marks.first.state.now));
      // The engine ran on past the closing mark.
      expect(result.snapshots.last.state.now, greaterThan(750000));
    });

    test('a mark after the last event still scores', () {
      // Tapping "mark" and then immediately stopping the recording is exactly
      // what the closing mark of a loop is, so it must not be dropped.
      final sink = MemoryLogSink();
      final r = _recorder(sink);
      r.record(const ImuEvent(0, accel: Vec3(0, 0, 9.8), gyro: Vec3.zero));
      r.annotate(const LogAnnotation(t: 5000000, label: 'ground_truth'));
      final log = LogPlayer.parse(sink.lines);

      final result = LogPlayer.replayAnnotated(Engine(selfCapabilities: _a55), log);
      expect(result.marks, hasLength(1));
    });

    test('labelled() selects one campaign of marks', () {
      final result = LogPlayer.replayAnnotated(
        Engine(selfCapabilities: _a55),
        markedLog(),
      );
      expect(result.labelled('ground_truth'), hasLength(2));
      expect(result.labelled('nothing-uses-this'), isEmpty);
    });

    test('error is measured against the marked true position', () {
      final result = LogPlayer.replayAnnotated(
        Engine(selfCapabilities: _a55),
        markedLog(),
      );
      // No steps in a log of pure gravity, so the estimate never leaves zero and
      // the error against a zero marker is zero.
      expect(result.marks.first.errorM, closeTo(0.0, 1e-9));
    });

    test('replay() still returns just the trace', () {
      final log = markedLog();
      final snapshots = LogPlayer.replay(Engine(selfCapabilities: _a55), log);
      expect(snapshots, isNotEmpty);
    });
  });

  group('synthetic walk', () {
    test('closed loop returns exactly to the origin', () {
      final r = SyntheticWalk.generate(SyntheticConfig.closedLoop());
      expect(r.trueEndPosition.norm, closeTo(0.0, 1e-9));
    });

    test('dance steps cover no ground', () {
      final withDance = SyntheticWalk.generate(SyntheticConfig.closedLoop(
        danceDuration: const Duration(minutes: 2),
      ));
      final withoutDance = SyntheticWalk.generate(SyntheticConfig.closedLoop(
        danceDuration: Duration.zero,
      ));

      // Same ground covered either way; the dance leg adds time and steps but
      // no displacement, which is precisely the trap for a naive step counter.
      expect(withDance.trueWalkingSteps, withoutDance.trueWalkingSteps);
      expect(withDance.duration, greaterThan(withoutDance.duration));
      expect(withDance.trueEndPosition.norm, closeTo(0.0, 1e-9));
    });

    test('produces sensors at the configured rates', () {
      final r = SyntheticWalk.generate(SyntheticConfig.closedLoop(
        danceDuration: Duration.zero,
      ));
      final log = LogPlayer.parse(r.lines);
      final seconds = log.span.inMicroseconds / kMicrosPerSecond;

      final imu = log.events.whereType<ImuEvent>().length;
      final att = log.events.whereType<AttitudeEvent>().length;
      final mag = log.events.whereType<MagEvent>().length;

      expect(imu / seconds, closeTo(100, 1));
      expect(att / seconds, closeTo(50, 1));
      expect(mag / seconds, closeTo(20, 1));
    });

    test('is reproducible from its seed, and varies between seeds', () {
      final a = SyntheticWalk.generate(SyntheticConfig.closedLoop(seed: 7));
      final b = SyntheticWalk.generate(SyntheticConfig.closedLoop(seed: 7));
      final c = SyntheticWalk.generate(SyntheticConfig.closedLoop(seed: 8));

      expect(a.lines, equals(b.lines));
      expect(a.lines, isNot(equals(c.lines)));
    });

    test('reports no barometer, matching the A55 and most mid-range Android', () {
      final log = LogPlayer.parse(
          SyntheticWalk.generate(SyntheticConfig.closedLoop()).lines);
      expect(log.header.capabilities.hasBarometer, isFalse);
      expect(log.events.whereType<BaroEvent>(), isEmpty);
    });

    test('the dance segment trips the magnetic gate', () {
      // The dance leg carries a 3x field anomaly. The gate should reject it
      // wholesale, which is the behaviour a real dancefloor demands.
      final log = LogPlayer.parse(SyntheticWalk.generate(
        SyntheticConfig.closedLoop(danceDuration: const Duration(minutes: 2)),
      ).lines);

      final engine = Engine(selfCapabilities: log.header.capabilities);
      engine.handleAll(log.events);

      final rate = engine.snapshot().stats.magAcceptRate!;
      expect(rate, greaterThan(0.1), reason: 'clean legs should pass');
      expect(rate, lessThan(0.6), reason: 'the anomalous dance leg should not');
    });
  });

  group('replay snapshots', () {
    test('sampleEvery thins output without skipping events', () {
      final synthetic = SyntheticWalk.generate(
          SyntheticConfig.closedLoop(danceDuration: Duration.zero));
      final log = LogPlayer.parse(synthetic.lines);

      final sparse = Engine(selfCapabilities: log.header.capabilities);
      final snaps = LogPlayer.replay(sparse, log, sampleEvery: 100);

      expect(snaps.length, lessThan(log.events.length ~/ 50));
      expect(sparse.snapshot().stats.totalEvents, log.events.length - _userEvents(log),
          reason: 'every event is still processed regardless of sampling');
      expect(snaps.last.state.now, log.events.last.t);
    });
  });
}

/// User actions are routed but not counted in [EngineStats.totalEvents].
int _userEvents(ParsedLog log) => log.events.whereType<UserActionEvent>().length;
