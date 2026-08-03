import '../engine.dart';
import '../engine_state.dart';
import '../events.dart';
import 'log_format.dart';

/// A parsed log, ready to replay.
class ParsedLog {
  final LogHeader header;
  final List<Event> events;
  final List<LogAnnotation> annotations;

  /// Lines that failed to parse, as `(lineNumber, error)`. A log truncated by a
  /// crash or a flat battery is still worth replaying up to the break, so a bad
  /// tail is reported rather than thrown.
  final List<(int, String)> errors;

  const ParsedLog({
    required this.header,
    required this.events,
    required this.annotations,
    this.errors = const [],
  });

  Duration get span => events.isEmpty
      ? Duration.zero
      : Duration(microseconds: events.last.t - events.first.t);

  /// Annotations sharing a label, in time order. The closed-loop drift test reads
  /// the first and last entry of a label to get start and return positions.
  List<LogAnnotation> annotationsLabelled(String label) =>
      annotations.where((a) => a.label == label).toList();
}

/// Reads recorded sessions back into the engine.
class LogPlayer {
  /// Parses JSON Lines into a [ParsedLog].
  ///
  /// Events are sorted by timestamp. Native sensor batches interleave slightly
  /// across sensor types, and the engine tolerates that, but replay determinism
  /// is easier to reason about from a single ordering. The sort is stable, so
  /// events sharing a timestamp keep their recorded order.
  static ParsedLog parse(Iterable<String> lines) {
    LogHeader? header;
    final events = <Event>[];
    final annotations = <LogAnnotation>[];
    final errors = <(int, String)>[];

    var lineNumber = 0;
    for (final raw in lines) {
      lineNumber++;
      final line = raw.trim();
      if (line.isEmpty) continue;

      try {
        final parsed = LogLine.parse(line);
        if (parsed.header != null) {
          header = parsed.header;
        } else if (parsed.event != null) {
          events.add(parsed.event!);
        } else if (parsed.annotation != null) {
          annotations.add(parsed.annotation!);
        }
      } catch (e) {
        errors.add((lineNumber, e.toString()));
      }
    }

    if (header == null) {
      throw const FormatException('Log has no header line');
    }
    if (header.version > kLogVersion) {
      throw FormatException(
          'Log version ${header.version} is newer than supported $kLogVersion');
    }

    mergeSortByTimestamp(events);
    annotations.sort((a, b) => a.t.compareTo(b.t));

    return ParsedLog(
      header: header,
      events: events,
      annotations: annotations,
      errors: errors,
    );
  }

  /// Replays a whole log through [engine], returning snapshots.
  ///
  /// [sampleEvery] thins the output: at 100 Hz a full session yields far more
  /// snapshots than any plot needs. It affects only what is returned, never what
  /// the engine sees — every event is always processed.
  static List<EngineSnapshot> replay(
    Engine engine,
    ParsedLog log, {
    int sampleEvery = 10,
  }) =>
      replayAnnotated(engine, log, sampleEvery: sampleEvery).snapshots;

  /// Replays a log and additionally captures the engine state at the exact
  /// moment of every annotation.
  ///
  /// This is what the closed-loop measurement has to be read from. The marks are
  /// dropped while standing on a known spot, and the drift is the displacement
  /// *between those two moments* — reading the estimator's final position
  /// instead would count the walk back to the coat check, and the minutes spent
  /// queuing at the cloakroom, as accumulated error.
  static ReplayResult replayAnnotated(
    Engine engine,
    ParsedLog log, {
    int sampleEvery = 10,
  }) {
    final snapshots = <EngineSnapshot>[];
    final marks = <AnnotatedState>[];

    var nextMark = 0;
    var i = 0;
    for (final event in log.events) {
      // An annotation is scored against everything that happened up to its
      // timestamp and nothing after it, so it is captured before the first event
      // that overtakes it.
      while (nextMark < log.annotations.length &&
          log.annotations[nextMark].t < event.t) {
        marks.add(AnnotatedState(
          annotation: log.annotations[nextMark],
          state: engine.snapshot(),
        ));
        nextMark++;
      }

      engine.handle(event);
      if (i % sampleEvery == 0) {
        snapshots.add(EngineSnapshot(index: i, state: engine.snapshot()));
      }
      i++;
    }

    if (log.events.isNotEmpty) {
      snapshots.add(EngineSnapshot(index: i - 1, state: engine.snapshot()));
    }
    // Marks past the last event — the tester tapping "mark" and then stopping
    // the recording, which is exactly what the closing mark of a loop is.
    for (; nextMark < log.annotations.length; nextMark++) {
      marks.add(AnnotatedState(
        annotation: log.annotations[nextMark],
        state: engine.snapshot(),
      ));
    }

    return ReplayResult(snapshots: snapshots, marks: marks);
  }
}

/// A replay's output: the thinned trace, plus the state at each ground-truth
/// marker.
class ReplayResult {
  final List<EngineSnapshot> snapshots;
  final List<AnnotatedState> marks;

  const ReplayResult({required this.snapshots, required this.marks});

  /// States at the markers carrying [label], in time order.
  List<AnnotatedState> labelled(String label) =>
      marks.where((m) => m.annotation.label == label).toList();
}

/// What the estimator believed at the moment a ground-truth marker was dropped.
class AnnotatedState {
  final LogAnnotation annotation;
  final EngineState state;

  const AnnotatedState({required this.annotation, required this.state});

  /// How far the estimate sits from the marker's known true position, metres.
  /// Null when the marker records no known position.
  double? get errorM {
    final known = annotation.knownPosition;
    return known == null ? null : (state.selfPosition - known).norm;
  }
}

/// A snapshot taken partway through a replay.
class EngineSnapshot {
  /// Index into the log's event list, so a snapshot can be traced back to the
  /// exact event that produced it.
  final int index;
  final EngineState state;

  const EngineSnapshot({required this.index, required this.state});
}

/// Stable sort by timestamp. Dart's [List.sort] is not guaranteed stable, and
/// unstable ordering of same-timestamp events would make replays non-reproducible
/// — which is the one property this whole layer exists to provide.
void mergeSortByTimestamp(List<Event> events) {
  if (events.length < 2) return;
  final indexed = List<(int, Event)>.generate(
      events.length, (i) => (i, events[i]),
      growable: false);
  indexed.sort((a, b) {
    final c = a.$2.t.compareTo(b.$2.t);
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  for (var i = 0; i < events.length; i++) {
    events[i] = indexed[i].$2;
  }
}
