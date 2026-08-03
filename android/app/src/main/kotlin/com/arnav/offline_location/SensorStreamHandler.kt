package com.arnav.offline_location

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

private const val TAG = "SensorStream"

/** Beyond this many buffered samples we drop rather than grow without bound. */
private const val MAX_BUFFERED_SAMPLES = 2000

private const val NANOS_PER_MICRO = 1_000L

private const val DEG_TO_RAD = Math.PI / 180.0

/**
 * Android side of the sensor contract.
 *
 * Streams batched IMU, magnetometer, attitude and (where present) pressure to
 * Dart. Every sample carries `SensorEvent.timestamp` — the hardware clock —
 * never the time the callback happened to run. Arrival time in a managed
 * runtime jitters by milliseconds, which is enough to corrupt step timing and
 * gyro integration, and it is invisible in the data afterwards.
 *
 * Batched at ~10 Hz rather than firing per sample: 100 Hz accelerometer plus
 * 100 Hz attitude plus 20 Hz magnetometer is ~220 platform channel messages a
 * second, all night, for no gain. Batching costs nothing because the timestamps
 * are already independent of delivery.
 */
class SensorStreamHandler(context: Context) :
    EventChannel.StreamHandler, SensorEventListener, LocationListener {

    companion object {
        const val METHOD_CHANNEL = "offline_location/sensors"
        const val EVENT_CHANNEL = "offline_location/sensors/samples"
    }

    private val appContext = context.applicationContext
    private val sensors = appContext.getSystemService(Context.SENSOR_SERVICE) as SensorManager
    private val locations =
        appContext.getSystemService(Context.LOCATION_SERVICE) as LocationManager?

    private val accelerometer: Sensor? = sensors.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    private val gyroscope: Sensor? = sensors.getDefaultSensor(Sensor.TYPE_GYROSCOPE)
    private val pressure: Sensor? = sensors.getDefaultSensor(Sensor.TYPE_PRESSURE)

    /**
     * Uncalibrated on purpose. The calibrated sensor hides the platform's
     * hard-iron estimate inside the reading; the uncalibrated one hands it over
     * separately, so a sudden re-estimate — which looks exactly like the venue
     * turning magnetically hostile — is visible in the log rather than silently
     * folded into the field.
     */
    private val magnetometer: Sensor? =
        sensors.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD_UNCALIBRATED)
            ?: sensors.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD)

    private val magnetometerIsUncalibrated: Boolean =
        magnetometer?.type == Sensor.TYPE_MAGNETIC_FIELD_UNCALIBRATED

    /**
     * The *non-magnetic* fused attitude. There is deliberately no fallback to
     * TYPE_ROTATION_VECTOR: that one folds the magnetometer in, and a club's
     * speaker magnets make it confidently wrong in a way our own gate would
     * never get the chance to reject. Better to have no attitude than a
     * poisoned one.
     */
    private val rotationVector: Sensor? =
        sensors.getDefaultSensor(Sensor.TYPE_GAME_ROTATION_VECTOR)

    private val mainHandler = Handler(Looper.getMainLooper())
    private var sensorThread: HandlerThread? = null
    private var sensorHandler: Handler? = null
    private var sink: EventChannel.EventSink? = null
    private var running = false

    // Buffers. Touched only on the sensor thread.
    private val imu = SampleBuffer(6)
    private val mag = SampleBuffer(if (magnetometerIsUncalibrated) 6 else 3)
    private val attitude = SampleBuffer(4)
    private val baro = SampleBuffer(1)

    /** lat, lon, accuracy, course, speed. See `SensorBatchKeys.gpsV`. */
    private val gps = SampleBuffer(5)
    private var dropped = 0

    /**
     * Latest gyro reading, held so it can be paired with the accelerometer.
     *
     * Android delivers accel and gyro as separate events a few milliseconds
     * apart, but [ImuEvent] carries both at one timestamp. The accelerometer
     * drives the rate and the most recent gyro sample rides along (zero-order
     * hold, at most one sample period stale). The PDR chain reads gyro only for
     * diagnostics today — heading comes from the fused attitude — so the
     * staleness costs nothing; if a future stage integrates it directly,
     * interpolate to the accelerometer timestamp here.
     */
    private val lastGyro = FloatArray(3)

    private val quaternion = FloatArray(4)

    private var batchIntervalMs = 100L
    private var gpsIntervalMs = 0L
    private var gpsRunning = false

    /**
     * Hardware FIFO latency. Zero until the duty cycle asks for more.
     *
     * Worth being clear about how much this saves, because it is less than it
     * looks while [PositioningService] holds a `PARTIAL_WAKE_LOCK`: the lock
     * prevents *suspend*, so the FIFO no longer buys the difference between a
     * sleeping and a running AP. What remains is the difference between waking
     * the CPU out of an idle C-state ten times a second and doing it once every
     * five — real, but a fraction of the whole. Dropping the wake lock entirely
     * in favour of wake-up sensor variants (`getDefaultSensor(type, true)`) is
     * the version that would actually let the AP suspend, and it is the next
     * thing to try if the six-hour battery figure comes back bad. **That figure
     * has never been measured.**
     */
    private var maxReportLatencyUs = 0

    // Held so a mid-session latency change can re-register at the same rates.
    private var imuRateHz = 100
    private var magRateHz = 20
    private var baroRateHz = 5

    // --- Method channel -------------------------------------------------------

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "capabilities" -> result.success(capabilities())

            "setLatency" -> {
                setLatency(
                    latencyUs = (call.argument<Number>("latencyUs"))?.toInt() ?: 0,
                    imuHz = imuRateHz,
                    magHz = magRateHz,
                    baroHz = baroRateHz,
                )
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    private fun capabilities(): Map<String, Any> = mapOf(
        "platform" to "android",
        // UWB by feature flag rather than by model. Absent on the A55 and on
        // most mid-range Android, which is the case the product has to work in.
        "uwb" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                appContext.packageManager.hasSystemFeature("android.hardware.uwb")),
        "baro" to (pressure != null),
        "mag" to (magnetometer != null),
        "gyro" to (gyroscope != null && rotationVector != null),
        // Reported as usable only when the permission is actually granted, not
        // merely when the hardware exists. A denied prompt leaves the provider
        // present and every update silently absent, which on the readout is
        // indistinguishable from standing under a roof.
        "gps" to (hasLocationPermission() &&
                locations?.isProviderEnabled(LocationManager.GPS_PROVIDER) == true),
        "device" to "${Build.MANUFACTURER} ${Build.MODEL}",
        "os" to "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})"
    )

    private fun hasLocationPermission(): Boolean =
        ContextCompat.checkSelfPermission(appContext, Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED

    // --- Event channel --------------------------------------------------------

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        if (events == null) return
        sink = events

        @Suppress("UNCHECKED_CAST")
        val args = arguments as? Map<String, Any?> ?: emptyMap()
        val imuHz = (args["imuHz"] as? Number)?.toInt() ?: 100
        val magHz = (args["magHz"] as? Number)?.toInt() ?: 20
        val baroHz = (args["baroHz"] as? Number)?.toInt() ?: 5
        batchIntervalMs = ((args["batchMs"] as? Number)?.toLong() ?: 100L).coerceAtLeast(10L)
        gpsIntervalMs = (args["gpsMs"] as? Number)?.toLong() ?: 0L

        start(imuHz, magHz, baroHz)
    }

    override fun onCancel(arguments: Any?) {
        stop()
        sink = null
    }

    private fun start(imuHz: Int, magHz: Int, baroHz: Int) {
        if (running) return
        running = true

        imuRateHz = imuHz
        magRateHz = magHz
        baroRateHz = baroHz
        // Every session starts interactive: `start` is reached from a screen the
        // user is looking at. The duty cycle raises it when the app backgrounds.
        maxReportLatencyUs = 0

        val thread = HandlerThread("offline-location-sensors").also { it.start() }
        val handler = Handler(thread.looper)
        sensorThread = thread
        sensorHandler = handler

        imu.reset()
        mag.reset()
        attitude.reset()
        baro.reset()
        gps.reset()
        dropped = 0

        registerSensors(imuHz, magHz, baroHz, handler)

        if (rotationVector == null) {
            Log.w(TAG, "No TYPE_GAME_ROTATION_VECTOR: heading will have no attitude source")
        }

        startGps(handler)

        handler.postDelayed(flushRunnable, batchIntervalMs)
    }

    /**
     * Registers every sensor at the current rates and FIFO latency.
     *
     * ## On maxReportLatencyUs
     *
     * Zero means "deliver as sampled", and it is what Phases 1 through 5 ran
     * with, because the sensor hub drains each sensor's FIFO on its own schedule:
     * one delivery can carry accelerometer samples from the last five seconds
     * alongside magnetometer samples from the five seconds before that. The
     * engine survives that — it processes a late event without rewinding its
     * clock — but it *counts* it, and that counter is the only tripwire for an
     * adapter that has started stamping samples with arrival time instead of the
     * hardware clock. Leaving it permanently tripped is the same as not having
     * it.
     *
     * Non-zero is now allowed because `SensorReorderBuffer` on the Dart side
     * restores global order behind a watermark, so the counter goes back to
     * meaning what it always meant. The gain is the reason Phase 6 exists: with a
     * FIFO the application processor stays suspended between drains instead of
     * waking ten times a second for six hours.
     *
     * The value is a *request*, exactly like the rates above it — a sensor with
     * no hardware FIFO ignores it and delivers continuously, which is correct
     * behaviour and needs no special case here.
     */
    private fun registerSensors(imuHz: Int, magHz: Int, baroHz: Int, handler: Handler) {
        val latencyUs = maxReportLatencyUs
        accelerometer?.let { sensors.registerListener(this, it, periodUs(imuHz), latencyUs, handler) }
        gyroscope?.let { sensors.registerListener(this, it, periodUs(imuHz), latencyUs, handler) }
        magnetometer?.let { sensors.registerListener(this, it, periodUs(magHz), latencyUs, handler) }
        rotationVector?.let { sensors.registerListener(this, it, periodUs(imuHz), latencyUs, handler) }
        pressure?.let { sensors.registerListener(this, it, periodUs(baroHz), latencyUs, handler) }
    }

    /**
     * Switches FIFO latency mid-session, for the duty cycle.
     *
     * Re-registration is the only way to change `maxReportLatencyUs`, and
     * `unregisterListener` **flushes** whatever the hub is holding rather than
     * discarding it — so the samples buffered under the old latency arrive before
     * the first sample under the new one, and no data is lost across the switch.
     * The rates are deliberately re-applied unchanged: duty cycling alters when
     * samples are delivered, never what is sampled. See `DutyCyclePolicy`.
     */
    fun setLatency(latencyUs: Int, imuHz: Int, magHz: Int, baroHz: Int) {
        if (!running) return
        if (latencyUs == maxReportLatencyUs) return
        val handler = sensorHandler ?: return
        maxReportLatencyUs = latencyUs
        sensors.unregisterListener(this)
        registerSensors(imuHz, magHz, baroHz, handler)
    }

    /**
     * Starts GNSS, when one was asked for and allowed.
     *
     * `GPS_PROVIDER` specifically, not the fused provider: the point of this
     * stream is a truth track to score dead reckoning against, and the fused
     * provider will happily hand back a wifi- or cell-derived position — or, on
     * a stationary phone, a *previous* GNSS fix replayed — with no way to tell
     * from the [Location] which it was. Scoring an estimator against a guess
     * dressed as a measurement is worse than not scoring it.
     *
     * Failure is never fatal to the recording. A walk with the IMU and no GPS is
     * still the whole Phase 1 measurement; losing the night's data because a
     * permission was denied would be the expensive outcome.
     */
    private fun startGps(handler: Handler) {
        if (gpsIntervalMs <= 0L) return
        val manager = locations ?: return
        if (!hasLocationPermission()) {
            Log.w(TAG, "GPS requested but ACCESS_FINE_LOCATION is not granted")
            return
        }
        try {
            manager.requestLocationUpdates(
                LocationManager.GPS_PROVIDER,
                gpsIntervalMs,
                0f, // no minimum distance: a stationary stretch is data too
                this,
                handler.looper,
            )
            gpsRunning = true
        } catch (e: SecurityException) {
            Log.w(TAG, "GPS updates refused: ${e.message}")
        } catch (e: IllegalArgumentException) {
            // No GPS provider on this device at all.
            Log.w(TAG, "No GPS provider: ${e.message}")
        }
    }

    fun stop() {
        if (!running) return
        running = false
        sensors.unregisterListener(this)
        if (gpsRunning) {
            try {
                locations?.removeUpdates(this)
            } catch (e: SecurityException) {
                Log.w(TAG, "Could not stop GPS: ${e.message}")
            }
            gpsRunning = false
        }
        sensorHandler?.removeCallbacks(flushRunnable)
        sensorHandler = null
        sensorThread?.quitSafely()
        sensorThread = null
    }

    private fun periodUs(hz: Int): Int = (1_000_000.0 / hz.coerceAtLeast(1)).toInt()

    // --- Sensor callbacks (sensor thread) -------------------------------------

    override fun onSensorChanged(event: SensorEvent) {
        // Nanoseconds on the monotonic hardware clock, straight through. The one
        // rule the whole replay design rests on.
        val t = event.timestamp / NANOS_PER_MICRO

        when (event.sensor.type) {
            Sensor.TYPE_ACCELEROMETER -> {
                val base = imu.begin(t) ?: run { dropped++; return }
                imu.values[base] = event.values[0].toDouble()
                imu.values[base + 1] = event.values[1].toDouble()
                imu.values[base + 2] = event.values[2].toDouble()
                imu.values[base + 3] = lastGyro[0].toDouble()
                imu.values[base + 4] = lastGyro[1].toDouble()
                imu.values[base + 5] = lastGyro[2].toDouble()
            }

            Sensor.TYPE_GYROSCOPE -> {
                lastGyro[0] = event.values[0]
                lastGyro[1] = event.values[1]
                lastGyro[2] = event.values[2]
            }

            Sensor.TYPE_MAGNETIC_FIELD_UNCALIBRATED, Sensor.TYPE_MAGNETIC_FIELD -> {
                val base = mag.begin(t) ?: run { dropped++; return }
                mag.values[base] = event.values[0].toDouble()
                mag.values[base + 1] = event.values[1].toDouble()
                mag.values[base + 2] = event.values[2].toDouble()
                if (magnetometerIsUncalibrated) {
                    // values[3..5] is the platform's hard-iron estimate; the
                    // field it belongs to is values[0..2] with it still in.
                    mag.values[base + 3] = event.values[3].toDouble()
                    mag.values[base + 4] = event.values[4].toDouble()
                    mag.values[base + 5] = event.values[5].toDouble()
                }
            }

            Sensor.TYPE_GAME_ROTATION_VECTOR -> {
                val base = attitude.begin(t) ?: run { dropped++; return }
                // Handles the older three-element form, where w has to be
                // reconstructed rather than read.
                SensorManager.getQuaternionFromVector(quaternion, event.values)
                attitude.values[base] = quaternion[0].toDouble() // w
                attitude.values[base + 1] = quaternion[1].toDouble()
                attitude.values[base + 2] = quaternion[2].toDouble()
                attitude.values[base + 3] = quaternion[3].toDouble()
            }

            Sensor.TYPE_PRESSURE -> {
                val base = baro.begin(t) ?: run { dropped++; return }
                // hPa from the sensor, pascals on the wire.
                baro.values[base] = event.values[0].toDouble() * 100.0
            }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit

    // --- Location callbacks (sensor thread) -----------------------------------

    /**
     * One GNSS fix, stamped on the sensor clock.
     *
     * `elapsedRealtimeNanos` is the field that matters, and it is not the
     * obvious one. `Location.getTime()` returns *wall-clock* milliseconds, which
     * is a different clock from `SensorEvent.timestamp` by roughly the time since
     * the phone last booted — days, typically. Nothing downstream would notice:
     * both are large positive numbers that increase, so a log stamped that way
     * parses, replays, and quietly reports a truth track that never overlaps the
     * walk it is supposed to be scoring. `elapsedRealtimeNanos` is nanoseconds
     * since boot on the same base the sensor hub uses, so the two streams line
     * up sample for sample.
     */
    override fun onLocationChanged(location: Location) {
        val t = if (location.elapsedRealtimeNanos > 0L) {
            location.elapsedRealtimeNanos / NANOS_PER_MICRO
        } else {
            // Should not happen on any supported API level. Falling back to
            // "now" makes the fix late by its own age rather than wrong by days.
            android.os.SystemClock.elapsedRealtimeNanos() / NANOS_PER_MICRO
        }

        val base = gps.begin(t) ?: run { dropped++; return }
        gps.values[base] = location.latitude
        gps.values[base + 1] = location.longitude
        // A fix with no stated accuracy cannot be filtered on quality, so it is
        // marked unusable rather than optimistically trusted.
        gps.values[base + 2] =
            if (location.hasAccuracy()) location.accuracy.toDouble() else Double.NaN
        // Degrees clockwise from true north on the wire from Android; radians
        // everywhere past this line, like every other angle in the pipeline.
        gps.values[base + 3] =
            if (location.hasBearing()) location.bearing.toDouble() * DEG_TO_RAD else Double.NaN
        gps.values[base + 4] =
            if (location.hasSpeed()) location.speed.toDouble() else Double.NaN
    }

    // Present for API levels below 30, where they are abstract on LocationListener
    // and omitting them crashes at registration rather than at compile time.
    override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) = Unit

    override fun onProviderEnabled(provider: String) = Unit

    override fun onProviderDisabled(provider: String) {
        Log.w(TAG, "GPS provider disabled mid-session — truth track stops here")
    }

    // --- Batching -------------------------------------------------------------

    private val flushRunnable = object : Runnable {
        override fun run() {
            if (!running) return
            flush()
            sensorHandler?.postDelayed(this, batchIntervalMs)
        }
    }

    private fun flush() {
        if (imu.count == 0 && mag.count == 0 && attitude.count == 0 &&
            baro.count == 0 && gps.count == 0
        ) {
            return
        }

        val payload = HashMap<String, Any>(12)
        if (imu.count > 0) {
            payload["imuT"] = imu.timesCopy()
            payload["imuV"] = imu.valuesCopy()
        }
        if (mag.count > 0) {
            val values = mag.valuesCopy()
            if (magnetometerIsUncalibrated) {
                // Split the interleaved field/bias stride into the two parallel
                // arrays the Dart side expects.
                val n = mag.count
                val field = DoubleArray(n * 3)
                val bias = DoubleArray(n * 3)
                for (i in 0 until n) {
                    field[i * 3] = values[i * 6]
                    field[i * 3 + 1] = values[i * 6 + 1]
                    field[i * 3 + 2] = values[i * 6 + 2]
                    bias[i * 3] = values[i * 6 + 3]
                    bias[i * 3 + 1] = values[i * 6 + 4]
                    bias[i * 3 + 2] = values[i * 6 + 5]
                }
                payload["magT"] = mag.timesCopy()
                payload["magV"] = field
                payload["magB"] = bias
            } else {
                payload["magT"] = mag.timesCopy()
                payload["magV"] = values
            }
        }
        if (attitude.count > 0) {
            payload["attT"] = attitude.timesCopy()
            payload["attV"] = attitude.valuesCopy()
        }
        if (baro.count > 0) {
            payload["baroT"] = baro.timesCopy()
            payload["baroV"] = baro.valuesCopy()
        }
        if (gps.count > 0) {
            payload["gpsT"] = gps.timesCopy()
            payload["gpsV"] = gps.valuesCopy()
        }
        if (dropped > 0) {
            payload["drop"] = dropped
            dropped = 0
        }

        imu.reset()
        mag.reset()
        attitude.reset()
        baro.reset()
        gps.reset()

        // EventSink is only safe to touch from the platform thread.
        mainHandler.post { sink?.success(payload) }
    }

    /**
     * Parallel timestamp and value arrays with no per-sample allocation.
     *
     * A batch holds ~10 samples, so the arrays reach their steady-state size in
     * the first second and never grow again.
     */
    private class SampleBuffer(private val stride: Int, capacity: Int = 128) {
        var times = LongArray(capacity)
        var values = DoubleArray(capacity * stride)
        var count = 0
            private set

        /** Reserves a slot and returns its base index, or null if the buffer is full. */
        fun begin(t: Long): Int? {
            if (count >= MAX_BUFFERED_SAMPLES) return null
            if (count == times.size) grow()
            times[count] = t
            val base = count * stride
            count++
            return base
        }

        private fun grow() {
            times = times.copyOf(times.size * 2)
            values = values.copyOf(values.size * 2)
        }

        fun timesCopy(): LongArray = times.copyOf(count)
        fun valuesCopy(): DoubleArray = values.copyOf(count * stride)

        fun reset() {
            count = 0
        }
    }
}
