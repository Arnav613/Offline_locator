package com.arnav.offline_location

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Native adapters are wired up here rather than packaged as Flutter plugins.
 *
 * A deliberate deviation from the plan: plugin packages need CocoaPods podspecs,
 * and this project is split across a Windows machine for Android and a Mac for
 * iOS. One fewer build system to keep in sync is worth more right now than the
 * modularity. Extract them if the BLE layer grows.
 */
class MainActivity : FlutterActivity() {

    private var sensorStream: SensorStreamHandler? = null
    private var ble: BleHandler? = null
    private var uwb: UwbHandler? = null
    private var permissions: PermissionsHandler? = null

    /**
     * Debug builds ask at launch; release builds ask from onboarding.
     *
     * Bluetooth is a *runtime* permission from API 31, and BLE scanning was
     * gated behind location before that. Location is needed on its own account
     * too, for the GNSS truth track the dead-reckoning error is measured
     * against. Every one of these fails silently and identically when denied:
     * `BleHandler.availability()` reports `permissionDenied` forever and the
     * link never comes up — which looks exactly like the peer not being there —
     * and GNSS simply delivers no fixes, which looks exactly like being indoors.
     *
     * So a debug build asks immediately, because the debug screen is reachable
     * without walking through onboarding and a silent failure there costs a
     * whole recording. A release build must not: a permission prompt fired
     * before the app has said what it is for is the one most likely to be
     * refused, and once refused on iOS it can never be asked again.
     */
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (BuildConfig.DEBUG) {
            permissions?.requestAtLaunch()
        }
    }

    /**
     * Forwarded to the handler so a Dart-side `request()` can complete.
     *
     * `super` first: the Flutter embedding routes results to registered plugins
     * here, and `mobile_scanner`'s camera permission arrives through the same
     * callback.
     */
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        this.permissions?.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        val messenger = flutterEngine.dartExecutor.binaryMessenger

        val sensors = SensorStreamHandler(applicationContext)
        sensorStream = sensors
        MethodChannel(messenger, SensorStreamHandler.METHOD_CHANNEL)
            .setMethodCallHandler(sensors::onMethodCall)
        EventChannel(messenger, SensorStreamHandler.EVENT_CHANNEL)
            .setStreamHandler(sensors)

        val storage = StorageHandler(applicationContext)
        MethodChannel(messenger, StorageHandler.METHOD_CHANNEL)
            .setMethodCallHandler(storage::onMethodCall)

        val bleHandler = BleHandler(applicationContext)
        ble = bleHandler
        MethodChannel(messenger, BleHandler.METHOD_CHANNEL)
            .setMethodCallHandler(bleHandler::onMethodCall)
        EventChannel(messenger, BleHandler.EVENT_CHANNEL)
            .setStreamHandler(bleHandler)

        // Registered unconditionally even though almost no device can use it.
        // The Dart side asks `availability()` and is told "noHardware", which is
        // a clear answer; leaving the channel unregistered instead surfaces as a
        // MissingPluginException that has to be special-cased at every call.
        val uwbHandler = UwbHandler(applicationContext)
        uwb = uwbHandler
        MethodChannel(messenger, UwbHandler.METHOD_CHANNEL)
            .setMethodCallHandler(uwbHandler::onMethodCall)
        EventChannel(messenger, UwbHandler.EVENT_CHANNEL)
            .setStreamHandler(uwbHandler)

        val foreground = ForegroundHandler(applicationContext)
        MethodChannel(messenger, ForegroundHandler.METHOD_CHANNEL)
            .setMethodCallHandler(foreground::onMethodCall)

        // The activity, not the application context: requesting a permission
        // needs something that can show a dialog.
        val permissionsHandler = PermissionsHandler(this)
        permissions = permissionsHandler
        MethodChannel(messenger, PermissionsHandler.METHOD_CHANNEL)
            .setMethodCallHandler(permissionsHandler::onMethodCall)
    }

    override fun onDestroy() {
        // Sensor listeners outlive the Dart side otherwise, and keep the sensor
        // thread — and the wake-ups it causes — running after the app is gone.
        sensorStream?.stop()
        sensorStream = null
        // Same for the radio: an advertiser or scanner left running drains the
        // battery long after the app has closed.
        ble?.stop()
        ble = null
        // A ranging session left open holds the UWB radio, which is a heavier
        // drain than either of the above.
        uwb?.stop()
        uwb = null
        // And the service, which is the worst of the lot: the Dart isolate dies
        // with this activity, so a service surviving it holds a PARTIAL_WAKE_LOCK
        // all night on behalf of a session that no longer exists and is recording
        // nothing. Stopping it here is also what makes swiping the app away a
        // clean end rather than a silent battery leak — see PositioningService,
        // "What it does not fix".
        stopService(Intent(this, PositioningService::class.java))
        super.onDestroy()
    }
}
