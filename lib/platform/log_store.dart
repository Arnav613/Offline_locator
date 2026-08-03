import 'dart:io';

import 'package:flutter/services.dart';

/// Where recordings live on the device.
///
/// The directory comes from native rather than from `path_provider` for one
/// practical reason: on Android it resolves to the app's external files
/// directory, which `adb pull` can read without root and without the app being
/// involved. Getting a `.olog` off the phone and onto the laptop is the step
/// between walking a loop and knowing the number, and it should not need a
/// share sheet at 3am.
///
/// On iOS it is the Documents directory, exposed to Finder and the Files app by
/// `UIFileSharingEnabled` in `Info.plist`.
class LogStore {
  static const MethodChannel _channel = MethodChannel(channelName);

  static const String channelName = 'offline_location/storage';

  const LogStore();

  /// Absolute path of the directory recordings are written to.
  static Future<String> directory() async {
    final dir = await _channel.invokeMethod<String>('logDirectory');
    if (dir == null) {
      throw PlatformException(
        code: 'no-log-directory',
        message: 'Platform returned no log directory',
      );
    }
    return dir;
  }

  /// App-private directory, for the paired session and nothing else.
  ///
  /// Everything that makes [directory] good — `adb pull` reaches it without
  /// root on Android, Finder reaches it on iOS — makes it the wrong place for a
  /// session key. This one is internal storage on Android and Application
  /// Support on iOS: readable by this app and, short of a rooted device or a
  /// full backup, nothing else.
  ///
  /// Storage hygiene, not encryption. Do not describe it as more than that.
  static Future<String> secureDirectory() async {
    final dir = await _channel.invokeMethod<String>('secureDirectory');
    if (dir == null) {
      throw PlatformException(
        code: 'no-secure-directory',
        message: 'Platform returned no private directory',
      );
    }
    return dir;
  }

  /// Recordings on disk, newest first.
  static Future<List<File>> list() async {
    final dir = Directory(await directory());
    if (!await dir.exists()) return const [];
    final logs = await dir
        .list()
        .where((e) => e is File && e.path.endsWith(logExtension))
        .cast<File>()
        .toList();
    logs.sort((a, b) => b.path.compareTo(a.path));
    return logs;
  }

  static const String logExtension = '.olog';

  /// Builds a path for a new recording.
  ///
  /// The wall clock appears here and only here. A filename needs to be findable
  /// by a human the morning after; the events inside carry sensor-clock
  /// timestamps and never touch this.
  static Future<String> newSessionPath({
    required DateTime startedAt,
    String label = '',
  }) async {
    final dir = await directory();
    return '$dir${Platform.pathSeparator}${sessionFileName(startedAt: startedAt, label: label)}';
  }

  static String sessionFileName({required DateTime startedAt, String label = ''}) {
    final t = startedAt.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    final stamp = '${t.year}-${two(t.month)}-${two(t.day)}'
        '_${two(t.hour)}${two(t.minute)}${two(t.second)}';
    final slug = _slug(label);
    return slug.isEmpty ? '$stamp$logExtension' : '${stamp}_$slug$logExtension';
  }

  static String _slug(String label) {
    final cleaned = label
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    return cleaned.length <= 40 ? cleaned : cleaned.substring(0, 40);
  }
}
