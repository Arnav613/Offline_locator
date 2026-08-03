import '../events.dart';
import '../types.dart';
import 'log_format.dart';

/// Where a recording goes. Abstracted so `lib/core` stays free of `dart:io` and
/// can be exercised entirely in memory from tests.
abstract class LogSink {
  void writeLine(String line);
  Future<void> close();
}

/// Collects a recording in memory. Used by tests and by the synthetic log
/// generator; also handy on device for short captures before flushing to disk.
class MemoryLogSink implements LogSink {
  final List<String> lines = [];

  @override
  void writeLine(String line) => lines.add(line);

  @override
  Future<void> close() async {}

  String get contents => lines.join('\n');
}

/// Writes a session to a log that [LogPlayer] can feed back through the identical
/// engine.
///
/// Recording is intentionally cheap and always-on-capable: the value of the whole
/// replay approach depends on real sessions actually getting captured, and a
/// recorder that only runs when you remember to enable it captures nothing on the
/// night the bug happens.
class LogRecorder {
  final LogSink sink;
  bool _headerWritten = false;
  int _eventCount = 0;
  Micros? _firstEventTime;
  Micros? _lastEventTime;

  LogRecorder(this.sink);

  int get eventCount => _eventCount;

  /// Duration covered by the recording so far.
  Duration get span => (_firstEventTime == null || _lastEventTime == null)
      ? Duration.zero
      : Duration(microseconds: _lastEventTime! - _firstEventTime!);

  void writeHeader(LogHeader header) {
    if (_headerWritten) {
      throw StateError('Log header already written');
    }
    sink.writeLine(encodeLine(header.toJson()));
    _headerWritten = true;
  }

  void record(Event event) {
    _requireHeader();
    sink.writeLine(encodeLine(event.toJson()));
    _eventCount++;
    _firstEventTime ??= event.t;
    _lastEventTime = event.t;
  }

  void recordAll(Iterable<Event> events) {
    for (final e in events) {
      record(e);
    }
  }

  /// Drops a ground-truth marker. The engine never sees these, so they cannot
  /// contaminate the estimate they are used to score.
  void annotate(LogAnnotation annotation) {
    _requireHeader();
    sink.writeLine(encodeLine(annotation.toJson()));
  }

  Future<void> close() => sink.close();

  void _requireHeader() {
    if (!_headerWritten) {
      throw StateError('Write the log header before recording events');
    }
  }
}
