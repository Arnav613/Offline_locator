import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'player.dart';
import 'recorder.dart';

/// Buffered file-backed [LogSink].
///
/// Kept apart from the rest of `lib/core/replay` so the core stays free of
/// `dart:io` and remains testable purely in memory.
///
/// Writes are buffered and flushed in blocks: at 100 Hz an unbuffered write per
/// sample would put the file system in the sampling hot path, which shows up as
/// jitter in exactly the timestamps the estimator depends on.
class FileLogSink implements LogSink {
  final File file;
  final int flushEveryLines;

  IOSink? _sink;
  final StringBuffer _buffer = StringBuffer();
  int _buffered = 0;

  FileLogSink(this.file, {this.flushEveryLines = 200});

  /// Opens [path], creating parent directories as needed.
  static Future<FileLogSink> open(String path, {int flushEveryLines = 200}) async {
    final f = File(path);
    await f.parent.create(recursive: true);
    final sink = FileLogSink(f, flushEveryLines: flushEveryLines);
    sink._sink = f.openWrite(mode: FileMode.write, encoding: utf8);
    return sink;
  }

  @override
  void writeLine(String line) {
    _buffer.writeln(line);
    _buffered++;
    if (_buffered >= flushEveryLines) _drain();
  }

  void _drain() {
    if (_buffered == 0) return;
    _sink?.write(_buffer.toString());
    _buffer.clear();
    _buffered = 0;
  }

  @override
  Future<void> close() async {
    _drain();
    await _sink?.flush();
    await _sink?.close();
    _sink = null;
  }
}

/// Reads and parses a log file.
Future<ParsedLog> readLogFile(String path) async {
  final file = File(path);
  if (!await file.exists()) {
    throw FileSystemException('Log file not found', path);
  }
  final lines = await file.readAsLines(encoding: utf8);
  return LogPlayer.parse(lines);
}

/// Streams a large log without holding the whole file in memory.
///
/// A six-hour capture at 100 Hz runs to a few hundred megabytes, which is fine
/// on disk but not worth materialising as a list of strings.
Stream<String> streamLogLines(String path) =>
    File(path).openRead().transform(utf8.decoder).transform(const LineSplitter());
