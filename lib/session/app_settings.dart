import 'dart:convert';
import 'dart:io';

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

  /// Whether onboarding has already been shown once on this install.
  ///
  /// Not a preference — a fact about the install, kept here because this file
  /// is the only thing that outlives every pairing. It used to be inferred:
  /// "no friends paired" stood in for "never been here", which is wrong for
  /// anyone who removes their last friend and is then made to sit through the
  /// introduction again. Onboarding is shown when this is false, and never
  /// after.
  final bool onboarded;

  const AppSettings({
    this.userName = '',
    this.useImperial = false,
    this.haptics = true,
    this.showDiagnostics = true,
    this.onboarded = false,
  });

  AppSettings copyWith({
    String? userName,
    bool? useImperial,
    bool? haptics,
    bool? showDiagnostics,
    bool? onboarded,
  }) =>
      AppSettings(
        userName: userName ?? this.userName,
        useImperial: useImperial ?? this.useImperial,
        haptics: haptics ?? this.haptics,
        showDiagnostics: showDiagnostics ?? this.showDiagnostics,
        onboarded: onboarded ?? this.onboarded,
      );

  Map<String, dynamic> toJson() => {
        // v3 dropped `themeMode`. A v2 file still carries one; it is simply not
        // read back, which is the whole migration — the app has one theme now,
        // so there is no preference left to honour or to reset.
        //
        // v4 dropped `useSatellites` the same way, and added `onboarded`.
        'v': 4,
        'userName': userName,
        'useImperial': useImperial,
        'haptics': haptics,
        'showDiagnostics': showDiagnostics,
        'onboarded': onboarded,
      };

  /// Every field falls back to its default rather than throwing.
  ///
  /// A settings file is not worth failing a launch over. The worst outcome of a
  /// bad read here is that the user re-picks a preference; the worst outcome of
  /// being strict is an app that will not start.
  static AppSettings fromJson(Map<String, dynamic> j) {
    return AppSettings(
      // A v1 file predates this field entirely and reads back as unnamed, which
      // is the same state a new install starts in — so the migration is nothing
      // more than the default, and there is no version branch to get wrong.
      userName: (j['userName'] as String? ?? '').trim(),
      useImperial: j['useImperial'] as bool? ?? false,
      haptics: j['haptics'] as bool? ?? true,
      showDiagnostics: j['showDiagnostics'] as bool? ?? true,
      // A file written before v4 has no flag, and its owner has certainly been
      // through onboarding — they have a settings file. Defaulting an existing
      // install to `true` is what stops the upgrade replaying the intro; a
      // fresh install has no file at all and gets `false` from the constructor.
      onboarded: j['onboarded'] as bool? ?? j.isNotEmpty,
    );
  }
}

/// Where the settings live between launches.
///
/// Built the same way as [PeerStore], and for the same reason: one file, no
/// plugin, no key-value store to add to the dependency list. The two are
/// separate files rather than one because they have unrelated lifetimes — a
/// pairing is destroyed the moment someone removes that friend, and taking the
/// user's preferences with it would be a bug.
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
