package com.arnav.offline_location

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Runtime permissions, driven from Dart so onboarding can explain each one
 * before the system prompt appears.
 *
 * ## Why "have we asked before" is stored
 *
 * Android cannot distinguish *never asked* from *permanently denied* by
 * inspection. `shouldShowRequestPermissionRationale` returns false in both
 * cases, and the difference matters entirely: one wants a button that prompts,
 * the other wants a button that opens Settings, and offering the first when the
 * truth is the second gives the user a button that does nothing at all. The
 * only way to tell them apart is to remember having asked, which is what
 * [asked] is for.
 */
class PermissionsHandler(private val activity: Activity) :
    ActivityCompat.OnRequestPermissionsResultCallback {

    companion object {
        const val METHOD_CHANNEL = "offline_location/permissions"

        /** Request code for the batch this handler asks for. */
        const val REQUEST_CODE = 1002

        private const val PREFS = "offline_location.permissions"
        private const val ASKED_KEY = "asked"
    }

    private val prefs =
        activity.getSharedPreferences(PREFS, android.content.Context.MODE_PRIVATE)

    /** The in-flight request, if the user is currently looking at a prompt. */
    private var pending: MethodChannel.Result? = null

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(status())
            "request" -> request(result)
            "openSettings" -> {
                openSettings()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun status(): Map<String, String> = mapOf(
        "location" to stateOf(listOf(Manifest.permission.ACCESS_FINE_LOCATION)),
        "bluetooth" to stateOf(bluetoothPermissions()),
        "notifications" to stateOf(notificationPermissions()),
    )

    /**
     * A runtime permission only from API 33. Below that the empty list reports
     * as granted, which is correct: the notification shows without asking.
     *
     * Denying it does **not** stop the foreground service — Android runs the
     * service and hides its notification — so nothing here gates a session. It
     * is asked because a background service with no visible indicator is exactly
     * what a user should be suspicious of.
     */
    private fun notificationPermissions(): List<String> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            listOf(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            emptyList()
        }

    /**
     * The three Bluetooth permissions became runtime permissions in API 31. On
     * 30 and below they are install-time, so there is nothing to ask for and the
     * empty list reports as granted.
     */
    private fun bluetoothPermissions(): List<String> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            listOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
        } else {
            emptyList()
        }

    /**
     * Collapses a group of permissions to one state. Reported as granted only
     * when every member is: a link with scan but not connect is as broken as one
     * with neither, and reporting it as partially granted would only invite the
     * UI to draw a distinction that has no behaviour behind it.
     */
    private fun stateOf(permissions: List<String>): String {
        val missing = permissions.filter {
            ContextCompat.checkSelfPermission(activity, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) return "granted"
        if (!prefs.getBoolean(ASKED_KEY, false)) return "undetermined"
        // Asked before and still missing. If the system would still show a
        // rationale, another prompt is possible; if not, the user has checked
        // "don't ask again" and only Settings will move it.
        val promptable = missing.any {
            ActivityCompat.shouldShowRequestPermissionRationale(activity, it)
        }
        return if (promptable) "denied" else "blocked"
    }

    /**
     * Fires the same prompt with no Dart side waiting on the answer.
     *
     * For debug builds, where the developer screen is reachable without walking
     * through onboarding. Goes through here rather than calling
     * `ActivityCompat` directly so that the "we have asked" flag is set — a
     * launch-time request that skipped it would leave a permanently denied
     * permission reading as never asked.
     */
    fun requestAtLaunch() {
        val missing = missingPermissions()
        if (missing.isEmpty()) return
        prefs.edit().putBoolean(ASKED_KEY, true).apply()
        ActivityCompat.requestPermissions(activity, missing.toTypedArray(), REQUEST_CODE)
    }

    private fun missingPermissions(): List<String> {
        val wanted = listOf(
            // Fine, not coarse. Coarse resolves to a few hundred metres, an
            // order of magnitude coarser than the errors being measured, so it
            // would be a truth track with less resolution than the thing it is
            // scoring.
            Manifest.permission.ACCESS_FINE_LOCATION,
        ) + bluetoothPermissions() + notificationPermissions()
        return wanted.filter {
            ContextCompat.checkSelfPermission(activity, it) != PackageManager.PERMISSION_GRANTED
        }
    }

    private fun request(result: MethodChannel.Result) {
        // A second request while one is in flight would strand the first
        // result and crash the channel on reply. The Dart side disables its
        // button, but a rebuild or a double tap must not be able to break this.
        if (pending != null) {
            result.success(status())
            return
        }

        val wanted = listOf(Manifest.permission.ACCESS_FINE_LOCATION) +
                bluetoothPermissions() + notificationPermissions()
        val missing = wanted.filter {
            ContextCompat.checkSelfPermission(activity, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            result.success(status())
            return
        }

        // Recorded before the prompt, not after. If the process is killed while
        // the dialog is up — which the OS is entitled to do — the flag has to
        // survive, or a permanently denied permission reads as never asked on
        // the next launch and offers a button that cannot work.
        prefs.edit().putBoolean(ASKED_KEY, true).apply()

        pending = result
        ActivityCompat.requestPermissions(activity, missing.toTypedArray(), REQUEST_CODE)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (requestCode != REQUEST_CODE) return
        val result = pending ?: return
        pending = null
        // The grant array is ignored in favour of re-reading the live state:
        // an empty array means the request was cancelled, and re-reading covers
        // that case with no extra branch.
        result.success(status())
    }

    private fun openSettings() {
        activity.startActivity(
            Intent(
                Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                Uri.fromParts("package", activity.packageName, null),
            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        )
    }
}
