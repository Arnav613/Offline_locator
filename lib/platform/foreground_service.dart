import 'package:flutter/services.dart';

/// Dart's control over the Android foreground service.
///
/// The service holds a `PARTIAL_WAKE_LOCK` and a persistent notification for the
/// length of a session. Without it the accelerometer — a non-wake-up sensor —
/// stops delivering a few seconds after the screen times out, and the recording
/// ends silently mid-walk.
///
/// **Android only.** iOS has no equivalent and needs none for the sensors:
/// `CMMotionManager` keeps delivering to a backgrounded app that holds a
/// background mode, and the `bluetooth-central` / `bluetooth-peripheral` modes in
/// `Info.plist` cover the radio. Every call here is a no-op there rather than an
/// error, so callers do not have to ask which platform they are on.
class ForegroundService {
  static const MethodChannel _channel = MethodChannel(channelName);

  static const String channelName = 'offline_location/foreground';

  const ForegroundService();

  /// Brings the service up. Returns whether it actually started.
  ///
  /// False is not fatal and callers must not treat it as such: a session without
  /// the service records perfectly well, it simply will not survive the screen
  /// going off. The realistic causes are a denied notification permission and the
  /// API 31+ rule against starting a foreground service from the background,
  /// which is reachable if the user backgrounds the app during the moment
  /// between opening the recording and this call.
  ///
  /// [location] must be true only when GNSS is actually running: from API 34 the
  /// declared service type is checked against the permissions held, and claiming
  /// location without it throws on the native side.
  static Future<bool> start({
    String text = 'Tracking',
    bool location = false,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('start', {
        'text': text,
        'location': location,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false; // iOS
    } on PlatformException {
      return false;
    }
  }

  /// Changes the notification text. A no-op when the service is not running, so
  /// it can never resurrect a session that has ended.
  static Future<void> update({
    String text = 'Tracking',
    bool location = false,
  }) async {
    try {
      await _channel.invokeMethod<void>('update', {
        'text': text,
        'location': location,
      });
    } on MissingPluginException {
      // iOS
    } on PlatformException {
      // Nothing to update.
    }
  }

  static Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // iOS
    } on PlatformException {
      // Already gone.
    }
  }

  static Future<bool> isRunning() async {
    try {
      return await _channel.invokeMethod<bool>('isRunning') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
