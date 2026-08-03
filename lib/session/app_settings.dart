import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show ThemeMode;

import '../platform/log_store.dart';

/// The handful of choices the user gets to make about the app itself.
///
/// Deliberately small. Every setting is a branch that has to keep working, and
/// an app whose job is to point at a person does not get better by acquiring
/// preferences — these four exist because each one is a thing the app was
/// previously deciding on the user's behalf and getting wrong for somebody.
class AppSettings {
  /// Light, dark, or whatever the phone is doing.
  ///
  /// Defaults to dark rather than to system, and the reasoning is the same one
  /// that used to justify having no light theme at all: the app is used at
  /// night, in a dark room, and a phone left in light mode would otherwise
  /// produce a full-brightness white screen at exactly the wrong moment. The
  /// difference is that this is now recoverable by anyone who wants daylight.
  final ThemeMode themeMode;

  /// Metres or feet.
  ///
  /// Only affects presentation. Everything in the engine is SI and stays that
  /// way; converting anywhere but at the point of display is how unit bugs get
  /// into estimators.
  final bool useImperial;

  /// Vibration on arrival, on tier changes, and on confirmed corrections.
  ///
  /// Worth a setting because the primary use case is a loud dark room where
  /// haptics are the only channel that works, and the secondary use case is a
  /// quiet room where they are obnoxious.
  final bool haptics;

  /// Whether the developer surface is reachable from Settings.
  ///
  /// It used to be compiled out of release builds entirely. It is on by default
  /// now: the app is at the stage where the interesting bugs happen on real
  /// nights out on release builds, and a diagnostic you cannot reach during the
  /// failure is a diagnostic that does not exist.
  final bool showDiagnostics;

  const AppSettings({
    this.themeMode = ThemeMode.dark,
    this.useImperial = false,
    this.haptics = true,
    this.showDiagnostics = true,
  });

  AppSettings copyWith({
    ThemeMode? themeMode,
    bool? useImperial,
    bool? haptics,
    bool? showDiagnostics,
  }) =>
      AppSettings(
        themeMode: themeMode ?? this.themeMode,
        useImperial: useImperial ?? this.useImperial,
        haptics: haptics ?? this.haptics,
        showDiagnostics: showDiagnostics ?? this.showDiagnostics,
      );

  Map<String, dynamic> toJson() => {
        'v': 1,
        'themeMode': themeMode.name,
        'useImperial': useImperial,
        'haptics': haptics,
        'showDiagnostics': showDiagnostics,
      };

  /// Every field falls back to its default rather than throwing.
  ///
  /// A settings file is not worth failing a launch over. The worst outcome of a
  /// bad read here is that the user re-picks a preference; the worst outcome of
  /// being strict is an app that will not start.
  static AppSettings fromJson(Map<String, dynamic> j) {
    final mode = ThemeMode.values.where((m) => m.name == j['themeMode']);
    return AppSettings(
      themeMode: mode.isEmpty ? ThemeMode.dark : mode.first,
      useImperial: j['useImperial'] as bool? ?? false,
      haptics: j['haptics'] as bool? ?? true,
      showDiagnostics: j['showDiagnostics'] as bool? ?? true,
    );
  }
}

/// Where the settings live between launches.
///
/// Built the same way as [SessionStore], and for the same reason: one file, no
/// plugin, no key-value store to add to the dependency list. The two are
/// separate files rather than one because they have unrelated lifetimes — a
/// pairing is destroyed when the session ends, and losing the user's theme
/// choice along with it would be a bug.
class SettingsStore {
  final Future<String> Function() directory;

  SettingsStore({Future<String> Function()? directory})
      : directory = directory ?? LogStore.secureDirectory;

  static const String fileName = 'settings.json';

  Future<File> _file() async =>
      File('${await directory()}${Platform.pathSeparator}$fileName');

  /// The stored settings, or the defaults.
  Future<AppSettings> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return const AppSettings();
      final json = jsonDecode(await file.readAsString());
      return AppSettings.fromJson((json as Map).cast<String, dynamic>());
    } catch (_) {
      // Unreadable or malformed. Defaults are a perfectly good answer here.
      return const AppSettings();
    }
  }

  Future<void> save(AppSettings settings) async {
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(settings.toJson()), flush: true);
    } catch (_) {
      // Failing to persist a preference must never take the app down with it.
      // The choice stays applied for this launch either way.
    }
  }
}

/// Formats a distance for display, honouring [AppSettings.useImperial].
///
/// One function so that "how do we write a distance" is answered identically on
/// the radar, the hub and the detail sheet. The rounding rule is inherited from
/// the radar and is the important part: no decimals, because the honest
/// resolution is metres at best, and a tenth of a metre on a number carrying
/// ten metres of uncertainty is the app inviting trust it has not earned.
String formatDistance(double metres, {required bool imperial}) {
  if (!imperial) return '${metres.round()} m';
  final feet = metres * 3.28084;
  if (feet < 1000) return '${feet.round()} ft';
  return '${(feet / 5280).toStringAsFixed(1)} mi';
}

/// Just the number, for places that draw the unit separately at another size —
/// the radar's hero readout does exactly that.
({String value, String unit}) splitDistance(
  double metres, {
  required bool imperial,
}) {
  if (!imperial) return (value: '${metres.round()}', unit: 'm');
  final feet = metres * 3.28084;
  if (feet < 1000) return (value: '${feet.round()}', unit: 'ft');
  return (value: (feet / 5280).toStringAsFixed(1), unit: 'mi');
}
