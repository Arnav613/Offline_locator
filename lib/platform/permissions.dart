import 'package:flutter/services.dart';

/// Whether a runtime permission has been granted, and if not, whether asking
/// again would do anything.
enum PermissionState {
  /// Never asked. A request will show the system prompt.
  undetermined,

  granted,

  /// Refused, but a further prompt is still possible.
  denied,

  /// Refused in a way the OS will not prompt for again — "don't ask again" on
  /// Android, any denial on iOS. The only route left is the Settings app, and
  /// the UI has to say so rather than showing a button that silently does
  /// nothing.
  blocked,

  /// The device does not have the hardware, so the question does not arise.
  unavailable,

  /// The platform did not answer. Treated as "carry on and find out" rather
  /// than as a refusal — see [Permissions.status].
  unknown;

  bool get isGranted => this == PermissionState.granted;

  /// Whether showing the system prompt could still change this.
  bool get isRequestable =>
      this == PermissionState.undetermined || this == PermissionState.denied;
}

/// The permissions this app cannot work without, and their current state.
class PermissionStatus {
  /// Fine location. Needed for two unrelated reasons — the satellite fallback
  /// and the offline truth track, and on Android 11 and below, BLE scanning at
  /// all.
  final PermissionState location;

  /// Scan, advertise and connect. A single state rather than three, because
  /// they are requested together and any one of them missing breaks the link
  /// identically.
  final PermissionState bluetooth;

  /// Android 13+ notification permission, for the foreground service's
  /// persistent notification.
  ///
  /// **Deliberately not part of [ready].** Denying it does not stop the service
  /// or the wake lock — Android hides the notification and runs the service
  /// anyway — so treating it as blocking would refuse to start a session that
  /// would have worked perfectly. It is asked for because a background service
  /// with no visible indicator is a thing users are right to distrust, not
  /// because anything depends on it.
  final PermissionState notifications;

  const PermissionStatus({
    this.location = PermissionState.unknown,
    this.bluetooth = PermissionState.unknown,
    this.notifications = PermissionState.unknown,
  });

  /// Everything needed to run a session is in hand.
  ///
  /// [PermissionState.unknown] counts as ready on purpose: a platform that
  /// failed to answer must not lock the user out of an app that might work
  /// perfectly well. The failure mode of guessing wrong here is a screen the
  /// user cannot get past, which is worse than a link that does not come up and
  /// says so.
  bool get ready =>
      !_blocking(location) && !_blocking(bluetooth);

  static bool _blocking(PermissionState s) =>
      s == PermissionState.undetermined ||
      s == PermissionState.denied ||
      s == PermissionState.blocked;

  /// Whether any outstanding permission can still be asked for in-app.
  ///
  /// [notifications] is excluded on purpose, and it is a sharper trap than it
  /// looks: `needsSettings` is `!ready && !canRequest`, so counting a requestable
  /// notification permission here would hide the "open Settings" route at
  /// exactly the moment location is blocked and Settings is the only thing that
  /// can fix it — leaving a button that prompts for a notification and then
  /// reports the same failure. This is the set that gates a session, and
  /// notifications do not.
  bool get canRequest => location.isRequestable || bluetooth.isRequestable;

  /// Whether the only way forward is the Settings app.
  bool get needsSettings =>
      !ready && !canRequest;

  @override
  String toString() => 'PermissionStatus(location: ${location.name}, '
      'bluetooth: ${bluetooth.name}, notifications: ${notifications.name})';
}

/// Runtime permissions, asked for from Dart so onboarding can explain each one
/// before the system prompt appears.
///
/// Android also requests these at launch from `MainActivity`, and that stays:
/// the debug screen is reachable without walking through onboarding, and every
/// one of these permissions fails *silently* when missing — BLE reports
/// `permissionDenied` forever, which looks exactly like the peer not being
/// there, and GNSS simply delivers no fixes, which looks exactly like being
/// indoors. Two requests are harmless; the OS shows a prompt only for what is
/// actually outstanding.
///
/// Camera is deliberately absent. It is needed for one screen, for a few
/// seconds, and `mobile_scanner` prompts for it itself — asking during
/// onboarding would mean explaining a camera to someone who has not yet been
/// told there is a QR code.
class Permissions {
  static const MethodChannel _channel = MethodChannel(channelName);

  static const String channelName = 'offline_location/permissions';

  const Permissions();

  /// Current state, without prompting.
  ///
  /// Never throws. A missing channel — the laptop, a widget test — reports
  /// [PermissionState.unknown] rather than an error, so the UI degrades to "we
  /// could not check" instead of an exception on a screen whose whole job is to
  /// be the first thing a new user sees.
  static Future<PermissionStatus> status() => _invoke('status');

  /// Shows the system prompts for anything outstanding, then reports the
  /// resulting state.
  ///
  /// Completes only once the user has answered. Permissions already granted, or
  /// already [PermissionState.blocked], are skipped rather than re-requested.
  static Future<PermissionStatus> request() => _invoke('request');

  /// Opens the OS settings page for this app, for when the answer was
  /// [PermissionState.blocked] and there is nothing left to prompt for.
  static Future<void> openSettings() async {
    try {
      await _channel.invokeMethod<void>('openSettings');
    } on PlatformException {
      // Nothing sensible to do: the user is already looking at a screen telling
      // them to open Settings by hand.
    } on MissingPluginException {
      // Not a phone.
    }
  }

  static Future<PermissionStatus> _invoke(String method) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(method);
      if (result == null) return const PermissionStatus();
      return PermissionStatus(
        location: _parse(result['location']),
        bluetooth: _parse(result['bluetooth']),
        notifications: _parse(result['notifications']),
      );
    } on PlatformException {
      return const PermissionStatus();
    } on MissingPluginException {
      return const PermissionStatus();
    }
  }

  static PermissionState _parse(Object? v) {
    return switch (v) {
      'granted' => PermissionState.granted,
      'denied' => PermissionState.denied,
      'blocked' => PermissionState.blocked,
      'undetermined' => PermissionState.undetermined,
      'unavailable' => PermissionState.unavailable,
      _ => PermissionState.unknown,
    };
  }
}
