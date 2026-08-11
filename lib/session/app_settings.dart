import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show ThemeMode;

import '../platform/log_store.dart';

/// The handful of choices the user gets to make about the app itself.
///
/// Deliberately small. Every setting is a branch that has to keep working, and
/// an app whose job is to point at a person does not get better by acquiring
/// preferences — these exist because each one is a thing the app was previously
/// deciding on the user's behalf and getting wrong for somebody.
class AppSettings {
  /// What the user calls themselves, as their friend's phone will show it.
  ///
  /// Here rather than on the pairing, and that placement is the whole feature.
  /// A name used to be typed into the pairing screen every single time, which
  /// meant it was a property of *one pairing* and died with it — pair again
  /// tomorrow and you type it again. It is a property of the phone's owner, it
  /// changes about once, and this file outlives pairings by design (see the note
  /// on [SettingsStore]).
  ///
  /// Empty until asked for, which onboarding does once. Empty is a legitimate
  /// state rather than an error: someone who skips the field still gets a
  /// working app, and their friend sees the fallback name.
  final String userName;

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

  /// Whether the session runs GNSS alongside the sensors.
  ///
  /// This is the switch that decides whether the satellite fallback exists at
  /// all. With it off the sensor stream is built with `gpsInterval: zero`, so no
  /// fix is ever taken, none is broadcast to the peer, and `GlobalLocator`
  /// returns null forever — which means no satellite distance, no `global`
  /// tier, and an arrow that can only ever come from footsteps or UWB.
  ///
  /// On by default, because the fallback is the only part of this app whose
  /// error does not grow with the length of the night, and a feature nobody
  /// finds the setting for is a feature that does not exist. Worth turning off
  /// for a long night entirely indoors, where it costs battery for fixes that
  /// are wall reflections — which is exactly what the radar screen used to do
  /// unconditionally, back when GNSS was only there to measure the stride.
  ///
  /// Needs to be on at **both** ends to do anything. The vector is the
  /// difference between two fixes, so a phone whose peer is not broadcasting
  /// has nothing to subtract.
  final bool useSatellites;

  const AppSettings({
    this.userName = '',
    this.themeMode = ThemeMode.dark,
    this.useImperial = false,
    this.haptics = true,
    this.showDiagnostics = true,
    this.useSatellites = true,
  });

  AppSettings copyWith({
    String? userName,
    ThemeMode? themeMode,
    bool? useImperial,
    bool? haptics,
    bool? showDiagnostics,
    bool? useSatellites,
  }) =>
      AppSettings(
        userName: userName ?? this.userName,
        themeMode: themeMode ?? this.themeMode,
        useImperial: useImperial ?? this.useImperial,
        haptics: haptics ?? this.haptics,
        showDiagnostics: showDiagnostics ?? this.showDiagnostics,
        useSatellites: useSatellites ?? this.useSatellites,
      );

  Map<String, dynamic> toJson() => {
        'v': 2,
        'userName': userName,
        'themeMode': themeMode.name,
        'useImperial': useImperial,
        'haptics': haptics,
        'showDiagnostics': showDiagnostics,
        'useSatellites': useSatellites,
      };

  /// Every field falls back to its default rather than throwing.
  ///
  /// A settings file is not worth failing a launch over. The worst outcome of a
  /// bad read here is that the user re-picks a preference; the worst outcome of
  /// being strict is an app that will not start.
  static AppSettings fromJson(Map<String, dynamic> j) {
    final mode = ThemeMode.values.where((m) => m.name == j['themeMode']);
    return AppSettings(
      // A v1 file predates this field entirely and reads back as unnamed, which
      // is the same state a new install starts in — so the migration is nothing
      // more than the default, and there is no version branch to get wrong.
      userName: (j['userName'] as String? ?? '').trim(),
      themeMode: mode.isEmpty ? ThemeMode.dark : mode.first,
      useImperial: j['useImperial'] as bool? ?? false,
      haptics: j['haptics'] as bool? ?? true,
      showDiagnostics: j['showDiagnostics'] as bool? ?? true,
      useSatellites: j['useSatellites'] as bool? ?? true,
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
