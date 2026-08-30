package com.arnav.offline_location

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.os.SystemClock
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/**
 * Dual-role BLE for the paired-phone link.
 *
 * ## Why both roles at once
 *
 * Neither phone can know which of the two will spot the other first, so both
 * advertise *and* scan. Once they have seen each other the Dart side elects
 * exactly one to dial — see `LinkManager` — and this handler simply does as it
 * is told. **All policy lives in Dart**: when to retry, who dials, how often to
 * send. Nothing here decides anything, which is what makes the interesting half
 * testable on a laptop.
 *
 * ## Timestamps
 *
 * Every event is stamped with [SystemClock.elapsedRealtimeNanos], the same clock
 * base as `SensorEvent.timestamp`. That is what lets BLE events and sensor
 * samples share one ordered timeline in the `.olog` and replay identically.
 * Stamping in Dart instead would fold platform-channel latency into the log.
 *
 * ## Advertisement budget
 *
 * A legacy advertisement is 31 bytes. A 128-bit service UUID costs 18 of them
 * once headers are counted, and the 6-byte ephemeral ID as service data costs a
 * further 24 — which does not fit. So the UUID goes in the advertisement (where
 * it drives scan filtering) and the ephemeral ID goes in the **scan response**,
 * which has its own 31 bytes. The device name is suppressed: it would overflow
 * the budget and leak a stable identity, which is the one thing the rotating ID
 * exists to avoid.
 */
class BleHandler(private val context: Context) : EventChannel.StreamHandler {

    companion object {
        const val METHOD_CHANNEL = "offline_location/ble"
        const val EVENT_CHANNEL = "offline_location/ble/events"

        /** Shared verbatim with `BleChannels` in Dart. */
        val SERVICE_UUID: UUID = UUID.fromString("8f2a1b40-6d3e-4c58-9a71-2e5b0c7d9f13")
        val PACKET_UUID: UUID = UUID.fromString("8f2a1b41-6d3e-4c58-9a71-2e5b0c7d9f13")

        /** Standard Client Characteristic Configuration descriptor. */
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")

        private const val NANOS_PER_MICRO = 1000L

        /** Requested ATT MTU. An optimisation; the peer may grant less. */
        private const val GATT_MTU = 185

        /** The MTU every BLE link starts at before any negotiation. */
        private const val DEFAULT_MTU = 23
    }

    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null

    private val manager: BluetoothManager? =
        context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
    private val adapter: BluetoothAdapter? get() = manager?.adapter

    private var advertiser: BluetoothLeAdvertiser? = null
    private var gattServer: BluetoothGattServer? = null
    private var serverCharacteristic: BluetoothGattCharacteristic? = null

    /**
     * One open link, as central.
     *
     * A phone in a group holds several at once, so everything that used to be a
     * single field — the gatt, its characteristic, its MTU — belongs to one of
     * these instead. The MTU in particular: it is negotiated per connection, and
     * one shared field meant the second link's negotiation silently overwrote
     * what the first had recorded.
     */
    private class Link(val gatt: BluetoothGatt) {
        var characteristic: BluetoothGattCharacteristic? = null
        var mtu: Int = DEFAULT_MTU
    }

    /** Links we opened, by device address. */
    private val links = mutableMapOf<String, Link>()

    /** Centrals that have subscribed to us, by device address. */
    private val centrals = mutableMapOf<String, BluetoothDevice>()

    private var scanning = false

    /**
     * Whether Dart has asked for a scan, as opposed to whether one is running.
     *
     * The two come apart because [connect] pauses scanning — it measurably
     * slows the connection on several stacks — and with more than one link that
     * pause would otherwise be permanent for everybody else: one slot dialling
     * would end discovery for every slot still looking, and they would wait
     * forever for a sighting that could no longer arrive.
     */
    private var scanWanted = false

    private var advertising = false

    // --- Flutter plumbing -----------------------------------------------------

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }

    fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "availability" -> result.success(availability())
                "startAdvertising" -> {
                    startAdvertising(call.argument<ByteArray>("id") ?: ByteArray(0))
                    result.success(null)
                }
                "stopAdvertising" -> { stopAdvertising(); result.success(null) }
                "startScanning" -> { startScanning(); result.success(null) }
                "stopScanning" -> { stopScanning(); result.success(null) }
                "connect" -> {
                    connect(call.argument<String>("device"))
                    result.success(null)
                }
                // The `device` argument is absent on a pairwise session, and
                // absent means "the only link there is" — which is what keeps a
                // two-phone session behaving exactly as it always did.
                "disconnect" -> {
                    disconnect(call.argument<String>("device"))
                    result.success(null)
                }
                "send" -> {
                    send(
                        call.argument<ByteArray>("packet") ?: ByteArray(0),
                        call.argument<String>("device"),
                    )
                    result.success(null)
                }
                "requestRssi" -> {
                    requestRssi(call.argument<String>("device"))
                    result.success(null)
                }
                "dispose" -> { stop(); result.success(null) }
                else -> result.notImplemented()
            }
        } catch (e: SecurityException) {
            // Permission revoked mid-session. Reported rather than crashed:
            // the user can grant it and carry on without losing the recording.
            result.error("permission", e.message, null)
        }
    }

    private fun now(): Long = SystemClock.elapsedRealtimeNanos() / NANOS_PER_MICRO

    private fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    /**
     * [device] names the link this is about.
     *
     * Null only for phases that belong to the radio rather than to a link —
     * scanning, advertising. A connection event without one would be applied to
     * whichever peer happened to be first in the map, which is a friend's
     * packets filed under somebody else's name.
     */
    private fun emitPhase(
        phase: String,
        mtu: Int? = null,
        role: String? = null,
        device: String? = null,
    ) = emit(
        mapOf(
            "t" to now(), "e" to "phase", "phase" to phase,
            "mtu" to mtu, "role" to role, "device" to device,
        )
    )

    private fun emitError(code: String, message: String, fatal: Boolean = false) =
        emit(mapOf("t" to now(), "e" to "error", "code" to code,
            "message" to message, "fatal" to fatal))

    // --- Availability ---------------------------------------------------------

    private fun availability(): Map<String, Any?> {
        val adapter = this.adapter
        return when {
            manager == null || adapter == null -> unavailable("unsupported")
            !adapter.isEnabled -> unavailable("adapterOff")
            !hasPermissions() -> unavailable("permissionDenied")
            else -> mapOf(
                "ready" to true,
                // Genuinely absent on some devices. A pair where neither can
                // advertise never connects, and the user deserves to be told
                // that rather than watching a spinner all night.
                // Whether this radio can advertise *at all*, which is what the
                // Dart side actually branches on. Not
                // `isMultipleAdvertisementSupported`: that reports the ability to
                // run several concurrent advertisements, and a large number of
                // otherwise capable phones answer false to it. Those phones were
                // being told they could not advertise, so Dart never called
                // startAdvertising and the peer never saw them.
                "canAdvertise" to (adapter.bluetoothLeAdvertiser != null),
                "reason" to null,
            )
        }
    }

    private fun unavailable(reason: String) =
        mapOf("ready" to false, "canAdvertise" to false, "reason" to reason)

    private fun hasPermissions(): Boolean {
        val needed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            listOf(
                Manifest.permission.BLUETOOTH_SCAN,
                Manifest.permission.BLUETOOTH_ADVERTISE,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
        } else {
            // Pre-12, a BLE scan is gated behind location permission.
            listOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        return needed.all {
            ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    // --- Peripheral role ------------------------------------------------------

    private fun startAdvertising(id: ByteArray) {
        if (advertising) stopAdvertising()
        val adapter = this.adapter ?: return
        openGattServer()

        val settings = AdvertiseSettings.Builder()
            // Discovery latency is what the user experiences as "it isn't
            // working". Battery is reclaimed in Phase 6 by duty cycling, not by
            // advertising slowly now.
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_HIGH)
            .setConnectable(true)
            .setTimeout(0)
            .build()

        val advertisement = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .setIncludeTxPowerLevel(false)
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()

        // The ephemeral ID rides in the scan response because the 128-bit UUID
        // has already consumed most of the advertisement's 31 bytes.
        val scanResponse = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceData(ParcelUuid(SERVICE_UUID), id)
            .build()

        advertiser = adapter.bluetoothLeAdvertiser
        if (advertiser == null) {
            emitError("no-advertiser", "This device cannot advertise", fatal = true)
            return
        }
        advertiser?.startAdvertising(settings, advertisement, scanResponse, advertiseCallback)
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            advertising = true
            emitPhase("advertising")
        }

        override fun onStartFailure(errorCode: Int) {
            advertising = false
            // DATA_TOO_LARGE is the one that bites: it means the advertisement
            // budget was miscalculated, and it fails silently at runtime rather
            // than at build time.
            val reason = when (errorCode) {
                ADVERTISE_FAILED_DATA_TOO_LARGE -> "advertisement payload too large"
                ADVERTISE_FAILED_FEATURE_UNSUPPORTED -> "advertising unsupported"
                ADVERTISE_FAILED_TOO_MANY_ADVERTISERS -> "too many advertisers"
                ADVERTISE_FAILED_ALREADY_STARTED -> "already advertising"
                else -> "advertise error $errorCode"
            }
            emitError("advertise-failed", reason,
                fatal = errorCode == ADVERTISE_FAILED_FEATURE_UNSUPPORTED)
        }
    }

    private fun stopAdvertising() {
        if (advertising) {
            try { advertiser?.stopAdvertising(advertiseCallback) } catch (_: SecurityException) {}
        }
        advertising = false
    }

    private fun openGattServer() {
        if (gattServer != null) return
        val server = manager?.openGattServer(context, serverCallback) ?: return

        val characteristic = BluetoothGattCharacteristic(
            PACKET_UUID,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY or
                BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
            BluetoothGattCharacteristic.PERMISSION_WRITE,
        )
        // Write-without-response and notify, both unacknowledged. Reliability is
        // handled a layer up by the packet sequence number: at 2 Hz, resending
        // is cheaper and simpler than acknowledging, and a stale packet is
        // worth less than the next fresh one anyway.
        characteristic.addDescriptor(
            BluetoothGattDescriptor(
                CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or
                    BluetoothGattDescriptor.PERMISSION_WRITE,
            )
        )

        val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        service.addCharacteristic(characteristic)
        server.addService(service)

        gattServer = server
        serverCharacteristic = characteristic
    }

    private val serverCallback = object : BluetoothGattServerCallback() {
        /**
         * Deliberately does **not** report a link.
         *
         * Opening a GATT server immediately reports every device already
         * connected to this phone for any reason — a watch, earbuds — as
         * "connected" to the new server, in the same millisecond as
         * `addService`. Treating that as the peer makes the app believe it has
         * a link to a stranger's headphones, stop scanning, and send state
         * packets into a characteristic nobody is reading. Observed on an A55
         * with a paired device present.
         *
         * The only trustworthy signal that the peer is really there is that it
         * subscribed to our characteristic — see [onDescriptorWriteRequest].
         * This matches what CoreBluetooth reports on iOS, where `didSubscribeTo`
         * is the equivalent moment.
         */
        override fun onConnectionStateChange(device: BluetoothDevice?, status: Int, newState: Int) {
            val address = device?.address
            if (newState == BluetoothProfile.STATE_DISCONNECTED &&
                address != null && centrals.remove(address) != null
            ) {
                emitPhase("disconnected", device = address)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice?,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic?,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (characteristic?.uuid == PACKET_UUID && value != null) {
                emit(mapOf(
                    "t" to now(), "e" to "packet", "data" to value,
                    "device" to device?.address,
                ))
            }
            if (responseNeeded) {
                try {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, null)
                } catch (_: SecurityException) {}
            }
        }

        /**
         * A CCCD write enabling notifications is the peer identifying itself:
         * only a device running this app knows to subscribe to this
         * characteristic. That, not mere connection, is what promotes the link
         * to ready.
         */
        override fun onDescriptorWriteRequest(
            device: BluetoothDevice?,
            requestId: Int,
            descriptor: BluetoothGattDescriptor?,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?,
        ) {
            if (descriptor?.uuid == CCCD_UUID && device != null) {
                val enabling = value != null &&
                    value.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                if (enabling) {
                    centrals[device.address] = device
                    emitPhase("ready", role = "peripheral", device = device.address)
                } else if (centrals.remove(device.address) != null) {
                    emitPhase("disconnected", device = device.address)
                }
            }
            if (responseNeeded) {
                try {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, null)
                } catch (_: SecurityException) {}
            }
        }
    }

    // --- Central role ---------------------------------------------------------

    private fun startScanning() {
        scanWanted = true
        startScanningInternal()
    }

    private fun startScanningInternal() {
        if (scanning) return
        val scanner = adapter?.bluetoothLeScanner ?: return

        val filter = ScanFilter.Builder()
            .setServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            // Report every sighting, not just the first. The Dart side needs a
            // fresh sighting to retry against after the peer walks back into
            // range, and CALLBACK_TYPE_FIRST_MATCH would deliver exactly one.
            .setCallbackType(ScanSettings.CALLBACK_TYPE_ALL_MATCHES)
            .build()

        scanner.startScan(listOf(filter), settings, scanCallback)
        scanning = true
        emitPhase("scanning")
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult?) {
            val device = result?.device ?: return
            // Present only once the scan response has been read, which is why
            // the ID lives there rather than in the advertisement itself.
            val id = peerId(result)
            emit(
                mapOf(
                    "t" to now(), "e" to "discovered",
                    "device" to device.address,
                    "id" to id,
                    "rssi" to result.rssi,
                )
            )
        }

        /**
         * Extracts the peer's ephemeral ID in whichever encoding its platform
         * could manage.
         *
         * Android sends the ID as service data in the scan response. iOS cannot:
         * `CBPeripheralManager` advertises only service UUIDs and a local name,
         * so an iPhone sends the ID as hex in the name instead.
         *
         * Reading only service data meant an iPhone peer arrived with an empty
         * ID, which fails authentication in Dart, so it was discarded as not
         * ours and the two phones never connected.
         */
        private fun peerId(result: ScanResult): ByteArray {
            val record = result.scanRecord ?: return ByteArray(0)
            val serviceData = record.getServiceData(ParcelUuid(SERVICE_UUID))
            if (serviceData != null && serviceData.isNotEmpty()) return serviceData
            return hexToBytes(record.deviceName ?: "")
        }

        override fun onScanFailed(errorCode: Int) {
            scanning = false
            emitError("scan-failed", "scan error $errorCode")
        }
    }

    /** Mirror of `BleHandler.hexToData` on iOS, which produces this hex. */
    private fun hexToBytes(hex: String): ByteArray {
        if (hex.isEmpty() || hex.length % 2 != 0) return ByteArray(0)
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            val byte = hex.substring(i * 2, i * 2 + 2).toIntOrNull(16) ?: return ByteArray(0)
            out[i] = byte.toByte()
        }
        return out
    }

    private fun stopScanning() {
        scanWanted = false
        pauseScanning()
    }

    /** Stops the radio scanning without forgetting that Dart wants one. */
    private fun pauseScanning() {
        if (!scanning) return
        try { adapter?.bluetoothLeScanner?.stopScan(scanCallback) } catch (_: SecurityException) {}
        scanning = false
    }

    /**
     * Puts the scan back after a connection attempt resolves.
     *
     * Only while nothing else is mid-connection: several slots dialling at once
     * would otherwise have the first to finish restart the scan under the ones
     * still connecting, which is the slowdown [connect] pauses it to avoid.
     */
    private fun resumeScanning() {
        if (!scanWanted || scanning || connecting.isNotEmpty()) return
        startScanningInternal()
    }

    /** Addresses with a connection attempt in flight. */
    private val connecting = mutableSetOf<String>()

    private fun connect(address: String?) {
        if (address == null) return
        // Already held, or already being dialled. Connecting twice to one
        // device leaves two gatt objects for one link, and closing either takes
        // the other down with it.
        if (links.containsKey(address) || connecting.contains(address)) return

        val device = adapter?.getRemoteDevice(address) ?: return
        // Scanning while connecting measurably slows the connection on several
        // Android stacks, and we already know where this peer is. Paused rather
        // than stopped, so the slots still looking get their scan back the
        // moment this resolves — see [resumeScanning].
        pauseScanning()
        connecting.add(address)
        emitPhase("connecting", device = address)
        device.connectGatt(context, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
    }

    private val gattCallback = object : BluetoothGattCallback() {
        /**
         * Which link a callback is about.
         *
         * Off the gatt's own device rather than off any field here: one callback
         * object serves every link, and the framework hands it the gatt it
         * concerns. Reading a field instead would attribute whichever link
         * happened to be last to whichever callback happened to fire.
         */
        private fun addressOf(g: BluetoothGatt?): String? = g?.device?.address

        override fun onConnectionStateChange(g: BluetoothGatt?, status: Int, newState: Int) {
            val address = addressOf(g)
            when (newState) {
                BluetoothProfile.STATE_CONNECTED -> {
                    // Ask for the bigger MTU before discovering services. The
                    // packet fits in the default 23-byte MTU by design, so this
                    // is an optimisation and never a precondition.
                    //
                    // requestMtu returns false when the stack refuses to queue
                    // the request. Service discovery used to be driven solely
                    // from onMtuChanged, so a refusal meant that callback never
                    // arrived, services were never discovered, and the link sat
                    // in "connecting" until Dart's 10s timeout tore it down —
                    // forever, on any stack that reliably refuses. Discovery is
                    // therefore started directly whenever the request does not
                    // take.
                    // Registered here rather than in [connect], because this is
                    // the first moment there is a live gatt to hold. The
                    // connectGatt return value is the same object, but recording
                    // it there would leave a phantom entry for a link that never
                    // came up.
                    if (g != null && address != null) links[address] = Link(g)

                    val requested = try {
                        g?.requestMtu(GATT_MTU) ?: false
                    } catch (_: SecurityException) {
                        false
                    }
                    if (!requested) {
                        try { g?.discoverServices() } catch (_: SecurityException) {}
                    }
                }
                BluetoothProfile.STATE_DISCONNECTED -> {
                    g?.close()
                    if (address != null) {
                        links.remove(address)
                        connecting.remove(address)
                    }
                    emitPhase("disconnected", device = address)
                    // The slots still looking get their scan back, whether this
                    // link came up and dropped or never came up at all.
                    resumeScanning()
                }
            }
        }

        override fun onMtuChanged(g: BluetoothGatt?, mtu: Int, status: Int) {
            // The negotiated value, not the requested one: the peer is free to
            // grant less, and a refused request still lands here with the old
            // MTU and a failure status. Recorded against this link and no
            // other — each connection negotiates its own.
            val link = addressOf(g)?.let { links[it] }
            link?.mtu = if (status == BluetoothGatt.GATT_SUCCESS) mtu else DEFAULT_MTU
            try { g?.discoverServices() } catch (_: SecurityException) {}
        }

        override fun onServicesDiscovered(g: BluetoothGatt?, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                // Distinguished from a peer that genuinely lacks the service:
                // discovery failing is a transport problem and worth retrying,
                // and reporting it as "no service" sent the user hunting for
                // the wrong fault.
                emitError("discovery-failed", "Service discovery failed ($status)")
                try { g?.disconnect() } catch (_: SecurityException) {}
                return
            }
            val characteristic = g?.getService(SERVICE_UUID)?.getCharacteristic(PACKET_UUID)
            if (characteristic == null) {
                emitError("no-service", "Peer does not expose the link service")
                try { g?.disconnect() } catch (_: SecurityException) {}
                return
            }
            val address = addressOf(g)
            links[address]?.characteristic = characteristic
            try {
                g.setCharacteristicNotification(characteristic, true)
                // Enabling notification locally is not enough — the CCCD write
                // is what actually tells the peer to start sending. Missing it
                // yields a link that connects perfectly and never delivers a
                // single packet.
                characteristic.getDescriptor(CCCD_UUID)?.let { descriptor ->
                    writeDescriptorCompat(g, descriptor,
                        BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                }
            } catch (_: SecurityException) {}
            connecting.remove(address)
            emitPhase(
                "ready",
                mtu = links[address]?.mtu ?: DEFAULT_MTU,
                role = "central",
                device = address,
            )
            // This link is up; anybody still looking may resume.
            resumeScanning()
        }

        // API 33+ delivers the value explicitly. Non-null parameters here are
        // not cosmetic — this overload is @NonNull-annotated, and a nullable
        // signature silently overrides nothing at all.
        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray,
        ) {
            if (characteristic.uuid == PACKET_UUID) {
                emit(mapOf(
                    "t" to now(), "e" to "packet", "data" to value,
                    "device" to addressOf(g),
                ))
            }
        }

        // Pre-33 the framework calls this one instead and leaves the bytes on
        // the characteristic. Both are needed: minSdk is 24, and dropping this
        // overload loses every inbound packet on Android 12 and below while the
        // link still connects perfectly — the peer would simply never move.
        @Deprecated("Superseded by the three-argument overload on API 33+")
        @Suppress("DEPRECATION")
        override fun onCharacteristicChanged(
            g: BluetoothGatt?,
            characteristic: BluetoothGattCharacteristic?,
        ) {
            if (characteristic?.uuid == PACKET_UUID) {
                val value = characteristic.value ?: return
                emit(mapOf(
                    "t" to now(), "e" to "packet", "data" to value,
                    "device" to addressOf(g),
                ))
            }
        }

        override fun onReadRemoteRssi(g: BluetoothGatt?, rssi: Int, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS) {
                emit(mapOf(
                    "t" to now(), "e" to "rssi", "rssi" to rssi,
                    "device" to addressOf(g),
                ))
            }
        }
    }

    /**
     * Drops one link, or every link when [address] is null.
     *
     * Null still means "all", which is what `dispose` and the pairwise path
     * want. A group's slot always names its own device, because a slot giving
     * up on its peer must not take everybody else's link down with it.
     */
    private fun disconnect(address: String?) {
        if (address == null) {
            for (link in links.values.toList()) {
                try { link.gatt.disconnect() } catch (_: SecurityException) {}
                link.gatt.close()
            }
            links.clear()
            connecting.clear()
            centrals.clear()
            return
        }

        links.remove(address)?.let { link ->
            try { link.gatt.disconnect() } catch (_: SecurityException) {}
            link.gatt.close()
        }
        connecting.remove(address)
        centrals.remove(address)
    }

    // --- Sending --------------------------------------------------------------

    /**
     * Sends one packet down whichever half of one link we actually hold.
     *
     * A device is central *or* peripheral for a given pair, never both, so for
     * any one address exactly one of these branches is live. Across a group it
     * can be central to one friend and peripheral to another at the same time,
     * which is why both are checked per address rather than once for the phone.
     *
     * A null [address] means "the only link there is" and is how the pairwise
     * path has always called this. It resolves to the single link when there is
     * exactly one and does nothing when there are several — silently picking one
     * of four friends to send to would be worse than not sending.
     */
    private fun send(packet: ByteArray, address: String?) {
        val target = address ?: soleAddress() ?: return

        val link = links[target]
        val characteristic = link?.characteristic
        if (link != null && characteristic != null) {
            writeCharacteristicCompat(link.gatt, characteristic, packet)
            return
        }

        val central = centrals[target]
        val serverCharacteristic = this.serverCharacteristic
        if (central != null && serverCharacteristic != null) {
            notifyCompat(central, serverCharacteristic, packet)
        }
    }

    private fun requestRssi(address: String?) {
        val target = address ?: soleAddress() ?: return
        // Only the central can read RSSI, which is why the peripheral half of a
        // pair is handed the reading over a control frame instead. Nothing to
        // do here for a link we did not dial.
        try { links[target]?.gatt?.readRemoteRssi() } catch (_: SecurityException) {}
    }

    /**
     * The one link this phone holds, or null when it holds none or several.
     *
     * Backs the un-named form of [send] and [requestRssi]. Null on "several" on
     * purpose: a pairwise caller that finds itself in a group has lost track of
     * which friend it meant, and guessing would put one friend's packet on
     * another friend's link.
     */
    private fun soleAddress(): String? {
        val addresses = links.keys + centrals.keys
        return if (addresses.size == 1) addresses.first() else null
    }

    // --- API-level shims ------------------------------------------------------
    //
    // Android 13 replaced the "set the value on the object, then call write"
    // pattern with explicit value arguments. Both forms are kept because the
    // A55 runs 14 while the minSdk is far lower, and the old path is not merely
    // deprecated — on 13+ it is ignored.

    private fun writeCharacteristicCompat(
        g: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                g.writeCharacteristic(
                    characteristic, value,
                    BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE,
                )
            } else {
                @Suppress("DEPRECATION")
                run {
                    characteristic.writeType =
                        BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
                    characteristic.value = value
                    g.writeCharacteristic(characteristic)
                }
            }
        } catch (_: SecurityException) {}
    }

    private fun writeDescriptorCompat(
        g: BluetoothGatt,
        descriptor: BluetoothGattDescriptor,
        value: ByteArray,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                g.writeDescriptor(descriptor, value)
            } else {
                @Suppress("DEPRECATION")
                run {
                    descriptor.value = value
                    g.writeDescriptor(descriptor)
                }
            }
        } catch (_: SecurityException) {}
    }

    private fun notifyCompat(
        device: BluetoothDevice,
        characteristic: BluetoothGattCharacteristic,
        value: ByteArray,
    ) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gattServer?.notifyCharacteristicChanged(device, characteristic, false, value)
            } else {
                @Suppress("DEPRECATION")
                run {
                    characteristic.value = value
                    gattServer?.notifyCharacteristicChanged(device, characteristic, false)
                }
            }
        } catch (_: SecurityException) {}
    }

    // --- Teardown -------------------------------------------------------------

    /**
     * Releases the radio. Called from [MainActivity.onDestroy] as well as from
     * Dart: an advertiser or scanner left running outlives the Dart side and
     * keeps the radio — and its battery drain — alive after the app is gone.
     */
    fun stop() {
        stopScanning()
        stopAdvertising()
        // Null means every link, which is what tearing the session down wants.
        disconnect(null)
        try { gattServer?.close() } catch (_: SecurityException) {}
        gattServer = null
        serverCharacteristic = null
    }
}
