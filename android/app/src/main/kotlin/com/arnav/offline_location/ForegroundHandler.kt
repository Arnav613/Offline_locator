package com.arnav.offline_location

import android.app.ForegroundServiceStartNotAllowedException
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

private const val TAG = "ForegroundHandler"

/**
 * Dart's control over [PositioningService].
 *
 * Driven from `LiveSession` rather than from the activity lifecycle, because the
 * thing that needs to survive is a *session*, not a screen. The app being in the
 * foreground with no session running should hold no wake lock at all.
 */
class ForegroundHandler(context: Context) {

    companion object {
        const val METHOD_CHANNEL = PositioningService.METHOD_CHANNEL
    }

    private val appContext = context.applicationContext

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> result.success(
                start(
                    text = call.argument<String>("text") ?: "Tracking",
                    location = call.argument<Boolean>("location") ?: false,
                )
            )

            "update" -> {
                // Only meaningful while running; starting the service from an
                // update would resurrect a session the Dart side has ended.
                if (PositioningService.isRunning) {
                    start(
                        text = call.argument<String>("text") ?: "Tracking",
                        location = call.argument<Boolean>("location") ?: false,
                    )
                }
                result.success(null)
            }

            "stop" -> {
                appContext.stopService(Intent(appContext, PositioningService::class.java))
                result.success(null)
            }

            "isRunning" -> result.success(PositioningService.isRunning)

            else -> result.notImplemented()
        }
    }

    /**
     * Returns whether the service actually came up.
     *
     * False is not fatal and the caller treats it as such: a session without the
     * service records perfectly well, it just does not survive the screen going
     * off. Reported rather than thrown so the UI can say so plainly instead of
     * the user discovering it from an empty log the next morning.
     */
    private fun start(text: String, location: Boolean): Boolean {
        val intent = Intent(appContext, PositioningService::class.java)
            .putExtra(PositioningService.EXTRA_TEXT, text)
            .putExtra(PositioningService.EXTRA_LOCATION, location)

        return try {
            ContextCompat.startForegroundService(appContext, intent)
            true
        } catch (e: Exception) {
            // API 31+ forbids starting a foreground service from the background,
            // which is reachable here: the user backgrounds the app during the
            // second or two between `LiveSession.start` opening the recording and
            // this call. Caught by supertype because the specific exception class
            // does not exist below API 31.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                e is ForegroundServiceStartNotAllowedException
            ) {
                Log.w(TAG, "Foreground service refused: app was already in the background")
            } else {
                Log.e(TAG, "Foreground service failed to start: ${e.message}")
            }
            false
        }
    }
}
