package com.arnav.offline_location

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.core.uwb.RangingParameters
import androidx.core.uwb.RangingResult
import androidx.core.uwb.UwbAddress
import androidx.core.uwb.UwbClientSessionScope
import androidx.core.uwb.UwbComplexChannel
import androidx.core.uwb.UwbControleeSessionScope
import androidx.core.uwb.UwbControllerSessionScope
import androidx.core.uwb.UwbDevice
import androidx.core.uwb.UwbManager
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import kotlin.math.PI

/**
 * UWB ranging for the paired-phone link.
 *
 * ## Status: written, never run
 *
 * Stated up front because every other native file here documents measurements
 * and this one cannot. The A55 has no UWB radio, so none of the code below has
 * executed on hardware — not once. It is written from the `androidx.core.uwb`
 * API surface, and the first bring-up on two UWB devices should be treated as
 * the real review rather than as a regression check.
 *
 * ## Why the handshake is out of band
 *
 * UWB cannot bootstrap itself. Before any energy is radiated, the two devices
 * must already agree on a session id, a complex channel, a session key and each
 * other's short address — none of which is discoverable over the air. The pair
 * already share a BLE link, so that link carries the handshake as a control
 * frame; see `ControlFrameCodec` in Dart.
 *
 * ## Roles
 *
 * The **controller** picks every shared parameter and publishes them; the
 * **controlee** contributes only its own address. Which device takes which is
 * decided in Dart from the BLE role already elected, so the two radios cannot
 * disagree about who leads — a pair with two controllers would sit forever, each
 * waiting for the other.
 *
 * ## Timestamps
 *
 * Ranging reports are stamped from `RangingPosition.elapsedRealtimeNanos`, the
 * same clock base as `SensorEvent.timestamp` and every event `BleHandler`
 * emits. This matters more here than anywhere else: a ranging fix is fused
 * against a PDR position interpolated to the same instant, so stamping in Dart
 * would fold platform-channel latency straight into the geometry.
 */
class UwbHandler(private val context: Context) : EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL = "offline_location/uwb"
        const val EVENT_CHANNEL = "offline_location/uwb/events"

        private const val TAG = "UwbHandler"
        private const val NANOS_PER_MICRO = 1000L

        /** Handshake blob roles. Shared with [parseHandshake]. */
        private const val ROLE_CONTROLLER = 0
        private const val ROLE_CONTROLEE = 1

        /**
         * STS key length for the unicast config. Fixed by the spec at 8 bytes;
         * a different length is rejected by the platform rather than truncated.
         */
        private const val SESSION_KEY_BYTES = 8

        private const val DEG_TO_RAD = PI / 180.0
    }

    private val main = Handler(Looper.getMainLooper())
    private var events: EventChannel.EventSink? = null

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var rangingJob: Job? = null

    private val uwbManager: UwbManager? by lazy {
        if (!hasUwbFeature()) null else runCatching { UwbManager.createInstance(context) }.getOrNull()
    }

    /**
     * The session scope created by `prepareSession` and consumed by
     * `startRanging`.
     *
     * Held across the two calls because the local address the peer is given
     * belongs to *this* scope. Pairing a peer's handshake with a scope created
     * later hands the radio an address the peer never heard about.
     */
    private var sessionScope: UwbClientSessionScope? = null
    private var localRole: Int = ROLE_CONTROLLER

    /** Controller-chosen parameters, kept so `startRanging` can reuse them. */
    private var sessionId: Int = 0
    private var sessionKey: ByteArray = ByteArray(0)
    private var complexChannel: UwbComplexChannel? = null

    // --- Method channel -------------------------------------------------------

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "availability" -> result.success(availability())

            "prepareSession" -> {
                val role = if (call.argument<String>("role") == "controlee") {
                    ROLE_CONTROLEE
                } else {
                    ROLE_CONTROLLER
                }
                prepareSession(role, result)
            }

            "startRanging" -> {
                val peer = call.argument<ByteArray>("peer")
                if (peer == null) {
                    result.error("no-peer", "startRanging needs the peer handshake", null)
                } else {
                    startRanging(peer, result)
                }
            }

            "stopRanging" -> {
                stopRanging()
                result.success(null)
            }

            "dispose" -> {
                stop()
                result.success(null)
            }

            else -> result.notImplemented()
        }
    }

    /**
     * Whether ranging can run at all.
     *
     * Reported by feature flag and permission rather than by model, and the
     * distinction between the reasons matters to the user: "this phone has no
     * UWB radio" is permanent and worth saying once, whereas "the permission was
     * denied" is recoverable and worth a prompt.
     */
    private fun availability(): Map<String, Any?> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            return mapOf("ready" to false, "reason" to "unsupportedOs")
        }
        if (!hasUwbFeature()) {
            return mapOf("ready" to false, "reason" to "noHardware")
        }
        if (!hasRangingPermission()) {
            return mapOf("ready" to false, "reason" to "permissionDenied")
        }
        // The manager failing to instantiate on hardware that advertises the
        // feature means the UWB stack is present but not currently usable —
        // airplane mode, or the user disabling it in settings.
        if (uwbManager == null) {
            return mapOf("ready" to false, "reason" to "disabled")
        }
        return mapOf("ready" to true, "reason" to null)
    }

    private fun hasUwbFeature(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            context.packageManager.hasSystemFeature("android.hardware.uwb")

    private fun hasRangingPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            context.checkSelfPermission("android.permission.UWB_RANGING") ==
            PackageManager.PERMISSION_GRANTED

    // --- Session setup --------------------------------------------------------

    /**
     * Creates the native session scope and returns the handshake blob for the
     * peer.
     *
     * The controller generates the session id, key and complex channel here
     * rather than at `startRanging`, because they have to be *in* the blob the
     * controlee is about to receive.
     */
    private fun prepareSession(role: Int, result: MethodChannel.Result) {
        val manager = uwbManager
        if (manager == null) {
            result.error("unavailable", "UWB is not available on this device", null)
            return
        }

        // Any previous scope is abandoned rather than reused: a handshake is
        // built per BLE connection, and a scope surviving from the last one
        // carries an address the peer has already discarded.
        stopRanging()

        scope.launch {
            try {
                localRole = role
                val created: UwbClientSessionScope = if (role == ROLE_CONTROLLER) {
                    manager.controllerSessionScope()
                } else {
                    manager.controleeSessionScope()
                }
                sessionScope = created

                val blob = if (role == ROLE_CONTROLLER) {
                    val controller = created as UwbControllerSessionScope
                    sessionId = SecureRandom().nextInt()
                    sessionKey = ByteArray(SESSION_KEY_BYTES).also { SecureRandom().nextBytes(it) }
                    complexChannel = controller.uwbComplexChannel
                    encodeControllerHandshake(
                        address = controller.localAddress,
                        channel = controller.uwbComplexChannel,
                        sessionId = sessionId,
                        sessionKey = sessionKey,
                    )
                } else {
                    val controlee = created as UwbControleeSessionScope
                    encodeControleeHandshake(controlee.localAddress)
                }

                emitPhase("preparing")
                result.success(blob)
            } catch (e: Throwable) {
                sessionScope = null
                result.error("prepare-failed", e.message ?: e.toString(), null)
            }
        }
    }

    /**
     * Begins ranging against the peer described by [peerBlob].
     *
     * The controlee takes every shared parameter from the controller's blob; the
     * controller takes only the peer address from the controlee's and supplies
     * the rest from what it generated in [prepareSession]. Getting that split
     * wrong produces a session that opens and never reports, which is
     * indistinguishable on the readout from a peer standing out of aperture.
     */
    private fun startRanging(peerBlob: ByteArray, result: MethodChannel.Result) {
        val current = sessionScope
        if (current == null) {
            result.error("no-session", "startRanging before prepareSession", null)
            return
        }

        val peer = try {
            parseHandshake(peerBlob)
        } catch (e: Throwable) {
            result.error("bad-handshake", e.message ?: e.toString(), null)
            return
        }

        val channel: UwbComplexChannel
        val id: Int
        val key: ByteArray
        if (localRole == ROLE_CONTROLLER) {
            channel = complexChannel
                ?: run {
                    result.error("no-channel", "controller has no complex channel", null)
                    return
                }
            id = sessionId
            key = sessionKey
        } else {
            // The controlee must be handed controller-issued parameters. A blob
            // from another controlee means both sides elected the same role,
            // which is a Dart-side bug worth failing loudly on rather than
            // ranging into nothing.
            if (peer.role != ROLE_CONTROLLER) {
                result.error(
                    "role-clash",
                    "controlee received a controlee handshake — both sides elected the same role",
                    null,
                )
                return
            }
            channel = peer.channel ?: run {
                result.error("no-channel", "controller handshake carried no channel", null)
                return
            }
            id = peer.sessionId
            key = peer.sessionKey
        }

        val parameters = RangingParameters(
            uwbConfigType = RangingParameters.CONFIG_UNICAST_DS_TWR,
            sessionId = id,
            subSessionId = 0,
            sessionKeyInfo = key,
            subSessionKeyInfo = null,
            complexChannel = channel,
            peerDevices = listOf(UwbDevice.createForAddress(peer.address.address)),
            updateRateType = RangingParameters.RANGING_UPDATE_RATE_AUTOMATIC,
        )

        rangingJob?.cancel()
        rangingJob = scope.launch {
            try {
                emitPhase("ranging")
                current.prepareSession(parameters).collect { update ->
                    when (update) {
                        is RangingResult.RangingResultPosition -> emitPosition(update)
                        is RangingResult.RangingResultPeerDisconnected -> {
                            // Not an error: the peer walking out of range is the
                            // ordinary end of a session. The coordinator rebuilds
                            // when the link says they are back.
                            emitPhase("stopped")
                        }
                        else -> Unit
                    }
                }
                emitPhase("stopped")
            } catch (e: Throwable) {
                emitError("ranging-failed", e.message ?: e.toString(), fatal = false)
                emitPhase("stopped")
            }
        }

        result.success(null)
    }

    private fun stopRanging() {
        rangingJob?.cancel()
        rangingJob = null
        sessionScope = null
        complexChannel = null
        sessionKey = ByteArray(0)
    }

    fun stop() {
        stopRanging()
        scope.cancel()
        main.post { events = null }
    }

    // --- Handshake encoding ---------------------------------------------------

    /**
     * Wire format, little-endian:
     *
     * ```
     *   byte  0      role (0 controller, 1 controlee)
     *   byte  1      address length
     *   bytes 2..    address
     *   -- controller only --
     *   int32        session id
     *   byte         channel
     *   byte         preamble index
     *   byte         key length
     *   bytes        session key
     * ```
     *
     * Length-prefixed rather than fixed-width because `UwbAddress` is 2 bytes in
     * the short-address configurations used here but the API does not promise
     * that, and a hard-coded 2 would silently truncate an 8-byte address into a
     * different device.
     */
    private fun encodeControllerHandshake(
        address: UwbAddress,
        channel: UwbComplexChannel,
        sessionId: Int,
        sessionKey: ByteArray,
    ): ByteArray {
        val addr = address.address
        val buffer = ByteBuffer
            .allocate(2 + addr.size + 4 + 1 + 1 + 1 + sessionKey.size)
            .order(ByteOrder.LITTLE_ENDIAN)
        buffer.put(ROLE_CONTROLLER.toByte())
        buffer.put(addr.size.toByte())
        buffer.put(addr)
        buffer.putInt(sessionId)
        buffer.put(channel.channel.toByte())
        buffer.put(channel.preambleIndex.toByte())
        buffer.put(sessionKey.size.toByte())
        buffer.put(sessionKey)
        return buffer.array()
    }

    private fun encodeControleeHandshake(address: UwbAddress): ByteArray {
        val addr = address.address
        val buffer = ByteBuffer.allocate(2 + addr.size).order(ByteOrder.LITTLE_ENDIAN)
        buffer.put(ROLE_CONTROLEE.toByte())
        buffer.put(addr.size.toByte())
        buffer.put(addr)
        return buffer.array()
    }

    private class PeerHandshake(
        val role: Int,
        val address: UwbAddress,
        val sessionId: Int,
        val sessionKey: ByteArray,
        val channel: UwbComplexChannel?,
    )

    private fun parseHandshake(blob: ByteArray): PeerHandshake {
        val buffer = ByteBuffer.wrap(blob).order(ByteOrder.LITTLE_ENDIAN)
        require(buffer.remaining() >= 2) { "handshake is ${blob.size} bytes" }

        val role = buffer.get().toInt() and 0xFF
        val addrLen = buffer.get().toInt() and 0xFF
        require(addrLen in 1..8 && buffer.remaining() >= addrLen) {
            "handshake declares a $addrLen-byte address, ${buffer.remaining()} bytes remain"
        }
        val addr = ByteArray(addrLen)
        buffer.get(addr)

        if (role != ROLE_CONTROLLER) {
            return PeerHandshake(role, UwbAddress(addr), 0, ByteArray(0), null)
        }

        require(buffer.remaining() >= 7) { "controller handshake is truncated" }
        val sessionId = buffer.int
        val channel = buffer.get().toInt() and 0xFF
        val preamble = buffer.get().toInt() and 0xFF
        val keyLen = buffer.get().toInt() and 0xFF
        require(buffer.remaining() >= keyLen) { "handshake declares a $keyLen-byte key" }
        val key = ByteArray(keyLen)
        buffer.get(key)

        return PeerHandshake(
            role = role,
            address = UwbAddress(addr),
            sessionId = sessionId,
            sessionKey = key,
            channel = UwbComplexChannel(channel, preamble),
        )
    }

    // --- Event channel --------------------------------------------------------

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink?) {
        events = sink
    }

    override fun onCancel(arguments: Any?) {
        events = null
    }

    private fun emitPosition(update: RangingResult.RangingResultPosition) {
        val position = update.position
        val distance = position.distance ?: return

        // `elapsedRealtimeNanos` and not a Dart-side clock: see the class
        // comment. Falling back to reading the clock here is still better than
        // dropping the fix, but it costs the channel latency.
        val t = if (position.elapsedRealtimeNanos > 0L) {
            position.elapsedRealtimeNanos / NANOS_PER_MICRO
        } else {
            SystemClock.elapsedRealtimeNanos() / NANOS_PER_MICRO
        }

        // Angles arrive in degrees and every consumer in Dart is in radians.
        val azimuth = position.azimuth?.value?.let { it * DEG_TO_RAD }
        val elevation = position.elevation?.value?.let { it * DEG_TO_RAD }

        emit(
            mapOf(
                "e" to "range",
                "t" to t,
                "d" to distance.value.toDouble(),
                "az" to azimuth,
                "el" to elevation,
            )
        )
    }

    private fun emitPhase(phase: String) {
        emit(mapOf("e" to "phase", "t" to now(), "phase" to phase))
    }

    private fun emitError(code: String, message: String, fatal: Boolean) {
        emit(
            mapOf(
                "e" to "error",
                "t" to now(),
                "code" to code,
                "message" to message,
                "fatal" to fatal,
            )
        )
    }

    private fun emit(payload: Map<String, Any?>) {
        main.post { events?.success(payload) }
    }

    private fun now(): Long = SystemClock.elapsedRealtimeNanos() / NANOS_PER_MICRO
}
