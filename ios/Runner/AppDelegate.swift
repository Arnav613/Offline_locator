import Flutter
import UIKit

/// Native adapters are wired up here rather than packaged as Flutter plugins.
///
/// A deliberate deviation from the plan: plugin packages need CocoaPods
/// podspecs, and this project is split across a Windows machine for Android and
/// a Mac for iOS. One fewer build system to keep in sync is worth more right now
/// than the modularity. Extract them if the BLE layer grows.
@main
@objc class AppDelegate: FlutterAppDelegate {

  private let sensorStream = SensorStreamHandler()
  private let storage = StorageHandler()
  private let ble = BleHandler()
  private let permissions = PermissionsHandler()

  /// Only instantiable on iOS 14+, which is where NearbyInteraction lands. The
  /// deployment target is lower, so this stays optional rather than forcing the
  /// whole app up a version for a feature most devices in the pair will not use.
  private let uwb: AnyObject? = {
    if #available(iOS 14.0, *) { return UwbHandler() }
    return nil
  }()

  /// Note this also runs when iOS relaunches the app **into the background** to
  /// hand back a restored Bluetooth session — `launchOptions` then carries
  /// `.bluetoothCentrals` or `.bluetoothPeripherals`. There is deliberately no
  /// branch on that: the channels have to be wired identically either way, and
  /// `BleHandler.willRestoreState` fires before `centralManagerDidUpdateState`,
  /// so the session is back in hand before Dart asks anything about it.
  ///
  /// The one thing this does *not* survive is the user force-quitting from the
  /// app switcher. iOS treats that as an instruction not to relaunch, and no
  /// background mode or restoration identifier overrides it.
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    if let controller = window?.rootViewController as? FlutterViewController {
      let messenger = controller.binaryMessenger

      FlutterMethodChannel(
        name: SensorStreamHandler.methodChannelName,
        binaryMessenger: messenger
      ).setMethodCallHandler { [weak sensorStream] call, result in
        sensorStream?.handle(call, result: result)
      }

      FlutterEventChannel(
        name: SensorStreamHandler.eventChannelName,
        binaryMessenger: messenger
      ).setStreamHandler(sensorStream)

      FlutterMethodChannel(
        name: StorageHandler.methodChannelName,
        binaryMessenger: messenger
      ).setMethodCallHandler { [weak storage] call, result in
        storage?.handle(call, result: result)
      }

      FlutterMethodChannel(
        name: BleHandler.methodChannelName,
        binaryMessenger: messenger
      ).setMethodCallHandler { [weak ble] call, result in
        ble?.handle(call, result: result)
      }

      FlutterEventChannel(
        name: BleHandler.eventChannelName,
        binaryMessenger: messenger
      ).setStreamHandler(ble)

      FlutterMethodChannel(
        name: PermissionsHandler.methodChannelName,
        binaryMessenger: messenger
      ).setMethodCallHandler { [weak permissions] call, result in
        permissions?.handle(call, result: result)
      }

      // Registered only where NearbyInteraction exists. Below iOS 14 the
      // channel is absent and `ChannelUwbTransport.availability` maps the
      // resulting MissingPluginException to "no hardware" — which is the honest
      // answer for a device that cannot range either way.
      if #available(iOS 14.0, *), let uwb = uwb as? UwbHandler {
        FlutterMethodChannel(
          name: UwbHandler.methodChannelName,
          binaryMessenger: messenger
        ).setMethodCallHandler { [weak uwb] call, result in
          uwb?.handle(call, result: result)
        }

        FlutterEventChannel(
          name: UwbHandler.eventChannelName,
          binaryMessenger: messenger
        ).setStreamHandler(uwb)
      }
    }

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    // CoreMotion updates outlive the Dart side otherwise, and keep waking the
    // motion coprocessor after the app is gone.
    sensorStream.stop()
    // Same for the radio: an advertiser or scanner left running keeps draining
    // the battery after the app is gone.
    ble.stop()
    super.applicationWillTerminate(application)
  }
}
