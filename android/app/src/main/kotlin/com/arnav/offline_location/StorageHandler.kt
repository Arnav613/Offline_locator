package com.arnav.offline_location

import android.content.Context
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Tells Dart where to write recordings.
 *
 * Deliberately the app's *external* files directory rather than internal
 * storage: `adb pull` can read it without root, so a `.olog` recorded in a venue
 * gets onto the laptop in one command. That transfer sits directly between
 * walking a loop and knowing the drift number, and it should not depend on a
 * share sheet at 3am. It is still app-scoped and removed on uninstall.
 *
 * Falls back to internal storage on the rare device with no external volume
 * mounted, where the logs are still readable via `adb exec-out run-as`.
 */
class StorageHandler(context: Context) {

    companion object {
        const val METHOD_CHANNEL = "offline_location/storage"
        private const val LOGS_DIR = "logs"
    }

    private val appContext = context.applicationContext

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "logDirectory" -> result.success(logDirectory().absolutePath)
            "secureDirectory" -> result.success(secureDirectory().absolutePath)
            else -> result.notImplemented()
        }
    }

    private fun logDirectory(): File {
        val base = appContext.getExternalFilesDir(null) ?: appContext.filesDir
        return File(base, LOGS_DIR).also { it.mkdirs() }
    }

    /**
     * Internal storage, for the paired session and nothing else.
     *
     * Deliberately *not* [logDirectory]. Everything that makes the log
     * directory good — `adb pull` reaches it without root, and it survives as a
     * plain file a human can copy — makes it the wrong place for a session key.
     * This one is app-private, unreadable by other apps, and not reachable by
     * `adb pull` on a non-rooted device.
     *
     * That is storage hygiene, not encryption: a rooted phone or a full backup
     * still exposes it, and it should not be described as more than it is.
     */
    private fun secureDirectory(): File = appContext.filesDir.also { it.mkdirs() }
}
