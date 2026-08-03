import 'dart:convert';

import '../events.dart';
import '../model.dart';
import '../types.dart';

/// On-disk format for a recorded session.
///
/// JSON Lines: one header line, then one line per event, in timestamp order.
/// Deliberately text rather than a packed binary format — a 20-minute session at
/// 100 Hz is roughly 12 MB, which is nothing for a test fixture, and being able
/// to grep a log or open it in Python without a decoder has repeatedly been worth
/// more than the disk space.
///
/// The tags below are a wire format. Changing one invalidates every committed
/// fixture, so bump [kLogVersion] if you must.
const int kLogVersion = 1;

const String kHeaderTag = '_hdr';
const String kAnnotationTag = '_ann';

/// First line of every log.
class LogHeader {
  final int version;
  final String sessionId;

  /// Wall-clock time the recording started, purely so a log can be related back
  /// to a real night. Never used in estimation — the engine reads only the
  /// monotonic sensor clock.
  final int startedAtUnixMs;

  /// Free-text label, e.g. "A55 pocket, Bar Kolibri, closed loop".
  final String label;

  final DeviceCapabilities capabilities;

  /// Device model string, for correlating sensor quirks across hardware.
  final String device;

  const LogHeader({
    required this.sessionId,
    required this.startedAtUnixMs,
    required this.capabilities,
    this.version = kLogVersion,
    this.label = '',
    this.device = 'unknown',
  });

  Map<String, dynamic> toJson() => {
        'e': kHeaderTag,
        'v': version,
        'sid': sessionId,
        'started': startedAtUnixMs,
        'label': label,
        'device': device,
        'caps': capabilities.toJson(),
      };

  static LogHeader fromJson(Map<String, dynamic> j) => LogHeader(
        version: j['v'] as int? ?? kLogVersion,
        sessionId: j['sid'] as String? ?? '',
        startedAtUnixMs: j['started'] as int? ?? 0,
        label: j['label'] as String? ?? '',
        device: j['device'] as String? ?? 'unknown',
        capabilities: DeviceCapabilities.fromJson(
            (j['caps'] as Map?)?.cast<String, dynamic>() ?? const {}),
      );
}

/// A ground-truth marker dropped into the log by the tester.
///
/// This is what turns a recorded walk into a measurable experiment. Standing on
/// a known spot and tapping "mark" records where the estimator *should* say you
/// are; the closed-loop test is two annotations with the same [knownPosition].
///
/// Annotations are not [Event]s — the engine never sees them, so their presence
/// cannot influence the estimate they are used to score.
class LogAnnotation {
  final Micros t;
  final String label;

  /// True position in the session frame, metres, where known.
  final Vec2? knownPosition;

  const LogAnnotation({required this.t, required this.label, this.knownPosition});

  Map<String, dynamic> toJson() => {
        'e': kAnnotationTag,
        't': t,
        'label': label,
        if (knownPosition != null) 'pos': knownPosition!.toList(),
      };

  static LogAnnotation fromJson(Map<String, dynamic> j) => LogAnnotation(
        t: j['t'] as Micros,
        label: j['label'] as String? ?? '',
        knownPosition:
            j['pos'] == null ? null : Vec2.fromList(j['pos'] as List<dynamic>),
      );
}

/// One parsed log line: exactly one of these is non-null.
class LogLine {
  final LogHeader? header;
  final Event? event;
  final LogAnnotation? annotation;

  const LogLine._({this.header, this.event, this.annotation});

  factory LogLine.parse(String line) {
    final j = jsonDecode(line) as Map<String, dynamic>;
    return switch (j['e'] as String?) {
      kHeaderTag => LogLine._(header: LogHeader.fromJson(j)),
      kAnnotationTag => LogLine._(annotation: LogAnnotation.fromJson(j)),
      null => throw const FormatException('Log line has no "e" discriminator'),
      _ => LogLine._(event: Event.fromJson(j)),
    };
  }
}

String encodeLine(Map<String, dynamic> json) => jsonEncode(json);
