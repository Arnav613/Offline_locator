package com.arnav.offline_location

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

private const val TAG = "PositioningService"

/**
 * Keeps the process alive and the CPU awake for the length of a session.
 *
 * ## What this fixes, precisely
 *
 * Neither of the two things it might look like. It does not own the sensors —
 * those stay registered from the Flutter engine's process, where they always
 * were — and it does not do any positioning despite the name.
 *
 * It does exactly two things, and the first is the important one:
 *
 * 1. **Holds a `PARTIAL_WAKE_LOCK`.** When the screen goes off, Android suspends
 *    the application processor, and non-wake-up sensors simply stop delivering
 *    to a suspended AP. `TYPE_ACCELEROMETER` is a non-wake-up sensor. So without
 *    this, the recording dies silently a few seconds after the display times out
 *    — which is the whole of the "screen-off kills the recording" problem, and
 *    why every log taken so far needed the display timeout set to 30 minutes.
 *
 * 2. **Raises the process out of the cached bucket**, so a backgrounded session
 *    is not the first thing killed under memory pressure. Less critical than the
 *    wake lock — losing the process is recoverable, since an unanchored filter
 *    refuses to report rather than reporting wrongly — but a session that
 *    survives is worth more than one that fails safe.
 *
 * ## What it does not fix
 *
 * **Swiping the app out of the recents list still ends the session.** The Flutter
 * engine is owned by `MainActivity`, so destroying the activity tears down the
 * Dart isolate and with it the engine, the recorder and every subscription — the
 * service outliving them keeps an empty process alive and nothing more. Fixing it
 * means caching the `FlutterEngine` on the `Application` and letting the service
 * host it, which is a larger change than this phase needs: the case Phase 6 has
 * to survive is a phone in a pocket with the screen off, and that is an activity
 * in `onStop`, not `onDestroy`.
 */
class PositioningService : Service() {

    companion object {
        const val METHOD_CHANNEL = "offline_location/foreground"

        private const val CHANNEL_ID = "offline_location.session"
        private const val NOTIFICATION_ID = 0xF1

        const val EXTRA_TEXT = "text"

        /** Set when the session asked for GNSS *and* holds the permission for it. */
        const val EXTRA_LOCATION = "location"

        @Volatile
        var isRunning: Boolean = false
            private set
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: "Tracking"
        val withLocation = intent?.getBooleanExtra(EXTRA_LOCATION, false) ?: false

        createChannel()

        try {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                buildNotification(text),
                foregroundTypes(withLocation),
            )
        } catch (e: Exception) {
            // On API 34+ an unsatisfied type requirement throws rather than
            // degrading, and taking the whole session down with it would be the
            // wrong trade: PDR without a foreground service still records, it
            // just does not survive the screen going off.
            Log.e(TAG, "startForeground refused: ${e.message}")
            stopSelf()
            return START_NOT_STICKY
        }

        acquireWakeLock()
        isRunning = true

        // Deliberately not START_STICKY. A restarted service with a null intent
        // would hold a wake lock for a session whose Dart side died with the
        // process — draining the battery all night to record nothing at all.
        return START_NOT_STICKY
    }

    /**
     * `location` is included only when GNSS is actually running and permitted.
     *
     * From API 34 the declared types are checked at `startForeground` time
     * against the permissions actually held, and an unsatisfied one throws
     * `SecurityException`. Declaring `location` unconditionally would therefore
     * crash every session on a device that denied the location prompt — which is
     * the normal configuration for a real night, since GNSS is only ever used for
     * the calibration walk.
     */
    private fun foregroundTypes(withLocation: Boolean): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return 0

        var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        if (withLocation && hasLocationPermission()) {
            types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION
        }
        return types
    }

    private fun hasLocationPermission(): Boolean =
        ContextCompat.checkSelfPermission(this, Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED

    /**
     * The wake lock, which is the entire point of this class.
     *
     * No timeout. The usual advice is to bound every wake lock so a leak cannot
     * flatten the battery, and the usual advice is right for a lock held around
     * a unit of work. This one is held for exactly as long as a user-visible
     * foreground service with a persistent notification is running, and a timeout
     * would express itself as the recording dying partway through the night for
     * no reason the user could see — the precise failure this exists to remove.
     * [onDestroy] releases it, and the service cannot outlive its own process.
     */
    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = power.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "offline_location:session",
        ).apply {
            setReferenceCounted(false)
            acquire()
        }
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return

        // IMPORTANCE_LOW: no sound, no heads-up. The notification is a legal
        // requirement and a stop control, not something to interrupt an evening
        // with every time it updates.
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Session", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Shown while the app is tracking your position"
                setShowBadge(false)
            }
        )
    }

    private fun buildNotification(text: String): Notification {
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java)
                .setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE,
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("Finding your friend")
            .setContentText(text)
            .setSmallIcon(android.R.drawable.ic_menu_compass)
            .setContentIntent(open)
            .setOngoing(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            // The session is relative positioning between two people, which is
            // not something to display over a lock screen in a public place.
            .setVisibility(NotificationCompat.VISIBILITY_SECRET)
            .build()
    }

    override fun onDestroy() {
        isRunning = false
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }
}
