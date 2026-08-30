import CoreBluetooth
import Flutter
import Foundation

/// Dual-role BLE for the paired-phone link.
///
/// ## Why both roles at once
///
/// Neither phone can know which will spot the other first, so both advertise
/// and scan. The Dart `LinkManager` then elects exactly one to dial. **All
/// policy lives in Dart** — retries, role election, send cadence — which is what
/// makes the interesting half testable on a laptop rather than in a nightclub.
///
/// ## Timestamps
///
/// Events are stamped with `ProcessInfo.processInfo.systemUptime`, the same
/// clock base as `CMLogItem.timestamp` used by the sensor adapter. That shared
/// base is what lets BLE and sensor events occupy one ordered timeline in the
/// `.olog` and replay identically. Stamping in Dart would fold channel latency
/// into the log.
///
/// ## The advertisement difference from Android
///
/// `CBPeripheralManager` accepts only two advertisement keys: service UUIDs and
/// the local name. **Service data cannot be advertised at all on iOS**, so the
/// rotating ephemeral ID travels in the local name as hex, and the Android side
/// reads service data instead. Both arrive in Dart as the same bytes, so
/// `LinkManager` never learns the difference.
class BleHandler: NSObject, FlutterStreamHandler {

  static let methodChannelName = "offline_location/ble"
  static let eventChannelName = "offline_location/ble/events"

  /// Shared verbatim with `BleChannels` in Dart and `BleHandler.kt`.
  static let serviceUuid = CBUUID(string: "8f2a1b40-6d3e-4c58-9a71-2e5b0c7d9f13")
  static let packetUuid = CBUUID(string: "8f2a1b41-6d3e-4c58-9a71-2e5b0c7d9f13")

  private var sink: FlutterEventSink?

  private var central: CBCentralManager?
  private var peripheralManager: CBPeripheralManager?

  /// Peers we dialled, by device id.
  ///
  /// A phone in a group holds several links at once, so what used to be one
  /// peer and one characteristic is a map of each. Retained here for the same
  /// reason `discovered` retains: CoreBluetooth drops a peripheral it has no
  /// strong reference to, and the link would then quietly die.
  private var peers: [String: CBPeripheral] = [:]
  private var peerCharacteristics: [String: CBCharacteristic] = [:]

  /// Centrals subscribed to us, by device id.
  private var subscribedCentrals: [String: CBCentral] = [:]
  private var localCharacteristic: CBMutableCharacteristic?

  private var pendingAdvertiseId: Data?
  private var wantsScanning = false
  private var discovered: [String: CBPeripheral] = [:]

  /// Device ids with a connection attempt in flight.
  private var connecting: Set<String> = []

  // --- Flutter plumbing -----------------------------------------------------

  func onListen(withArguments _: Any?, eventSink: @escaping FlutterEventSink) -> FlutterError? {
    sink = eventSink
    return nil
  }

  func onCancel(withArguments _: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "availability":
      resolveAvailability(result)
    case "startAdvertising":
      let id = (args?["id"] as? FlutterStandardTypedData)?.data ?? Data()
      startAdvertising(id)
      result(nil)
    case "stopAdvertising":
      peripheralManager?.stopAdvertising()
      result(nil)
    case "startScanning":
      startScanning()
      result(nil)
    case "stopScanning":
      wantsScanning = false
      central?.stopScan()
      result(nil)
    case "connect":
      connect(args?["device"] as? String)
      result(nil)
    // A missing `device` means "the only link there is", which is how the
    // pairwise path has always called these.
    case "disconnect":
      disconnect(args?["device"] as? String)
      result(nil)
    case "send":
      let packet = (args?["packet"] as? FlutterStandardTypedData)?.data ?? Data()
      send(packet, to: args?["device"] as? String)
      result(nil)
    case "requestRssi":
      requestRssi(args?["device"] as? String)
      result(nil)
    case "dispose":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Microseconds on the same monotonic base as `CMLogItem.timestamp`.
  private func now() -> Int64 {
    return Int64((ProcessInfo.processInfo.systemUptime * 1_000_000.0).rounded())
  }

  private func emit(_ event: [String: Any?]) {
    // CoreBluetooth already calls back on the main queue by default, but the
    // sink must never be touched from anywhere else.
    DispatchQueue.main.async { [weak self] in
      self?.sink?(event)
    }
  }

  /// [device] names the link this is about.
  ///
  /// Null only for phases that belong to the radio rather than to a link —
  /// scanning, advertising. A connection event without one would be applied to
  /// whichever peer happened to be first in the map, which is one friend's
  /// packets filed under another friend's name.
  private func emitPhase(
    _ phase: String,
    mtu: Int? = nil,
    role: String? = nil,
    device: String? = nil
  ) {
    emit([
      "t": now(), "e": "phase", "phase": phase,
      "mtu": mtu, "role": role, "device": device,
    ])
  }

  private func emitError(_ code: String, _ message: String, fatal: Bool = false) {
    emit(["t": now(), "e": "error", "code": code, "message": message, "fatal": fatal])
  }

  // --- Availability ---------------------------------------------------------

  /// Callers waiting for `central` to report a settled state.
  private var pendingAvailability: [FlutterResult] = []

  /// Answers an `availability` call, waiting for the adapter to settle first.
  ///
  /// A freshly constructed `CBCentralManager` reports `.unknown` — the real
  /// state does not arrive until `centralManagerDidUpdateState` fires, one or
  /// more runloop turns later. Answering synchronously therefore reported
  /// "Bluetooth is off" on a phone whose Bluetooth was on, every time the
  /// managers were built, which is always the case on the first call.
  ///
  /// So the reply is deferred until the state is real. The timeout exists
  /// because a reply that never comes leaves the Dart `await` hanging forever,
  /// which is a worse failure than a pessimistic answer.
  private func resolveAvailability(_ result: @escaping FlutterResult) {
    ensureManagers()
    let state = central?.state ?? .unknown
    guard state == .unknown || state == .resetting else {
      result(availability())
      return
    }

    pendingAvailability.append(result)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
      guard let self = self else { return }
      // Still unsettled: answer pessimistically. Dart re-polls on a timer, so
      // this is a "not yet", not a verdict.
      self.flushPendingAvailability()
    }
  }

  private func flushPendingAvailability() {
    guard !pendingAvailability.isEmpty else { return }
    let waiting = pendingAvailability
    pendingAvailability.removeAll()
    let current = availability()
    for result in waiting { result(current) }
  }

  private func availability() -> [String: Any?] {
    ensureManagers()
    switch central?.state {
    case .poweredOn:
      // iOS supports the peripheral role universally, unlike Android.
      return ["ready": true, "canAdvertise": true, "reason": nil]
    case .poweredOff:
      return unavailable("adapterOff")
    case .unauthorized:
      return unavailable("permissionDenied")
    case .unsupported:
      return unavailable("unsupported")
    default:
      // .resetting or .unknown — the managers have not settled yet. Reported as
      // adapterOff so the Dart side retries rather than giving up permanently.
      return unavailable("adapterOff")
    }
  }

  private func unavailable(_ reason: String) -> [String: Any?] {
    return ["ready": false, "canAdvertise": false, "reason": reason]
  }

  /// Restoration identifiers. **Wire format in the same sense the log tags are:**
  /// iOS keys its saved Bluetooth state by these strings, so changing one is
  /// indistinguishable at runtime from there being no saved state to restore.
  private static let centralRestoreId = "offline_location.central"
  private static let peripheralRestoreId = "offline_location.peripheral"

  /// Both managers are created with a restoration identifier, which is what asks
  /// iOS to relaunch this app into the background when a Bluetooth event arrives
  /// for a session it is holding on our behalf.
  ///
  /// ## Why this is not optional on iOS
  ///
  /// A backgrounded iOS app is suspended within seconds. The
  /// `bluetooth-central` / `bluetooth-peripheral` modes in `Info.plist` let the
  /// system keep the *connection* alive while we are suspended, but if the app
  /// is then terminated under memory pressure the connection goes with it unless
  /// state restoration is set up. With it, iOS holds the connection, relaunches
  /// the app in the background on the next event, and hands the session back
  /// through `willRestoreState`.
  ///
  /// This matters more here than in most apps because of the asymmetry the plan
  /// calls out: a backgrounded iOS app's advertised service UUIDs move into a
  /// scan-response overflow area that Android cannot read at all. So the Android
  /// side can never rediscover a backgrounded iPhone by scanning — the
  /// connection made while the app was in the foreground is the only link there
  /// is, and everything here exists to avoid losing it.
  ///
  /// **NEVER RUN.** Written to spec against the CoreBluetooth documentation; no
  /// part of this file has ever been compiled. See the Phase 6 notes in HANDOFF.
  private func ensureManagers() {
    if central == nil {
      central = CBCentralManager(
        delegate: self,
        queue: nil,
        options: [
          CBCentralManagerOptionRestoreIdentifierKey: BleHandler.centralRestoreId,
          // Suppressed deliberately. The system alert offering to turn Bluetooth
          // on can appear while the app is being relaunched in the background,
          // where there is no context for it and the user has no idea what asked.
          CBCentralManagerOptionShowPowerAlertKey: false,
        ]
      )
    }
    if peripheralManager == nil {
      peripheralManager = CBPeripheralManager(
        delegate: self,
        queue: nil,
        options: [
          CBPeripheralManagerOptionRestoreIdentifierKey: BleHandler.peripheralRestoreId
        ]
      )
    }
  }

  // --- State restoration ----------------------------------------------------

  /// Called before `centralManagerDidUpdateState` when iOS has relaunched us to
  /// hand back a session it kept alive.
  ///
  /// The peripherals arrive already connected. The one thing that must happen
  /// here is **retaining them**: `CBPeripheral` objects handed over in this
  /// dictionary are released the moment this method returns unless something
  /// keeps a strong reference, and a released peripheral stops delivering
  /// notifications without reporting a disconnection. The symptom is a link that
  /// says it is connected and never carries another packet.
  func centralManager(_ manager: CBCentralManager, willRestoreState dict: [String: Any]) {
    guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else {
      return
    }

    for peripheral in restored where peripheral.state == .connected {
      let id = peripheral.identifier.uuidString
      peripheral.delegate = self
      peers[id] = peripheral
      // Also into `discovered`, keyed the same way the scan path keys it, so a
      // later disconnect and redial finds it where it expects to.
      discovered[id] = peripheral
      // The characteristic handle did not survive termination, and writing to a
      // stale one fails silently rather than throwing — so rediscover rather
      // than assume. The entry stays absent until it comes back, which is what
      // `send` already checks.
      peerCharacteristics.removeValue(forKey: id)
      peripheral.discoverServices([BleHandler.serviceUuid])
      emitPhase("connected", role: "central", device: id)
    }
  }

  /// The peripheral-role half. Advertising started before termination is
  /// restored by the system, so this re-adopts the existing characteristic
  /// rather than publishing a second service — `add(_:)` on an already-published
  /// service fails, and the failure would leave us advertising with no readable
  /// characteristic behind it.
  func peripheralManager(_ manager: CBPeripheralManager, willRestoreState dict: [String: Any]) {
    guard
      let services = dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService],
      let service = services.first(where: { $0.uuid == BleHandler.serviceUuid }),
      let characteristic = service.characteristics?.first(where: {
        $0.uuid == BleHandler.packetUuid
      }) as? CBMutableCharacteristic
    else {
      return
    }

    localCharacteristic = characteristic
    // Cleared so `startAdvertising` does not re-publish on the next power-on:
    // the system already restored the advertisement.
    pendingAdvertiseId = nil
    emitPhase("advertising", role: "peripheral")
  }

  // --- Peripheral role ------------------------------------------------------

  private func startAdvertising(_ id: Data) {
    ensureManagers()
    guard let manager = peripheralManager, manager.state == .poweredOn else {
      // Deferred until the manager powers on; see peripheralManagerDidUpdateState.
      pendingAdvertiseId = id
      return
    }
    pendingAdvertiseId = nil

    if localCharacteristic == nil {
      let characteristic = CBMutableCharacteristic(
        type: BleHandler.packetUuid,
        // Notify to the central, write-without-response from it. Both
        // unacknowledged: at 2 Hz a resend is cheaper than an acknowledgement,
        // and a stale packet is worth less than the next fresh one.
        properties: [.notify, .writeWithoutResponse],
        value: nil,
        permissions: [.writeable]
      )
      let service = CBMutableService(type: BleHandler.serviceUuid, primary: true)
      service.characteristics = [characteristic]
      manager.add(service)
      localCharacteristic = characteristic
    }

    manager.stopAdvertising()
    manager.startAdvertising([
      CBAdvertisementDataServiceUUIDsKey: [BleHandler.serviceUuid],
      // iOS cannot advertise service data, so the ID travels as hex here.
      CBAdvertisementDataLocalNameKey: id.map { String(format: "%02x", $0) }.joined(),
    ])
  }

  // --- Central role ---------------------------------------------------------

  private func startScanning() {
    ensureManagers()
    wantsScanning = true
    guard let manager = central, manager.state == .poweredOn else { return }
    manager.scanForPeripherals(
      withServices: [BleHandler.serviceUuid],
      // Report every sighting. Without this iOS coalesces duplicates, and the
      // Dart side needs a fresh sighting to retry against after the peer walks
      // back into range.
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
    )
    emitPhase("scanning")
  }

  private func connect(_ deviceId: String?) {
    guard let deviceId = deviceId, let target = discovered[deviceId], let manager = central
    else { return }
    // Already held, or already being dialled. Connecting twice to one device
    // leaves two half-open links for one peer.
    if peers[deviceId] != nil || connecting.contains(deviceId) { return }

    // Scanning while connecting slows the connection measurably, and we already
    // know where this peer is. Paused rather than stopped: `wantsScanning`
    // survives, so the slots still looking get their scan back the moment this
    // resolves. Without that, one slot dialling would end discovery for every
    // slot still searching, and they would wait forever.
    manager.stopScan()
    connecting.insert(deviceId)
    peers[deviceId] = target
    target.delegate = self
    emitPhase("connecting", device: deviceId)
    manager.connect(target, options: nil)
  }

  /// Puts the scan back once nothing is mid-connection.
  private func resumeScanning() {
    guard wantsScanning, connecting.isEmpty else { return }
    guard let manager = central, manager.state == .poweredOn else { return }
    manager.scanForPeripherals(
      withServices: [BleHandler.serviceUuid],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
    )
  }

  /// Drops one link, or every link when [deviceId] is nil.
  ///
  /// Nil still means "all", which is what `dispose` and the pairwise path want.
  /// A group's slot always names its own device, because a slot giving up on
  /// its peer must not take everybody else's link down with it.
  private func disconnect(_ deviceId: String?) {
    guard let deviceId = deviceId else {
      for peer in peers.values {
        central?.cancelPeripheralConnection(peer)
      }
      peers.removeAll()
      peerCharacteristics.removeAll()
      subscribedCentrals.removeAll()
      connecting.removeAll()
      return
    }

    if let peer = peers.removeValue(forKey: deviceId) {
      central?.cancelPeripheralConnection(peer)
    }
    peerCharacteristics.removeValue(forKey: deviceId)
    subscribedCentrals.removeValue(forKey: deviceId)
    connecting.remove(deviceId)
  }

  /// The one link this phone holds, or nil when it holds none or several.
  ///
  /// Backs the un-named form of `send` and `requestRssi`. Nil on "several" on
  /// purpose: a pairwise caller that finds itself in a group has lost track of
  /// which friend it meant, and guessing would put one friend's packet on
  /// another friend's link.
  private func soleDevice() -> String? {
    let ids = Set(peers.keys).union(subscribedCentrals.keys)
    return ids.count == 1 ? ids.first : nil
  }

  // --- Sending --------------------------------------------------------------

  /// Sends down whichever half of one link we hold.
  ///
  /// A device is central *or* peripheral for a given pair, never both, so for
  /// any one id exactly one branch is live. Across a group this phone can be
  /// central to one friend and peripheral to another at the same time, which is
  /// why both are checked per id rather than once for the phone.
  private func send(_ packet: Data, to deviceId: String?) {
    guard let target = deviceId ?? soleDevice() else { return }

    if let peer = peers[target], let characteristic = peerCharacteristics[target] {
      peer.writeValue(packet, for: characteristic, type: .withoutResponse)
      return
    }
    if let characteristic = localCharacteristic, let subscriber = subscribedCentrals[target] {
      peripheralManager?.updateValue(
        packet, for: characteristic, onSubscribedCentrals: [subscriber]
      )
    }
  }

  /// Only the central can read RSSI, which is why the peripheral half of a pair
  /// is handed the reading over a control frame instead. Nothing to do here for
  /// a link we did not dial.
  private func requestRssi(_ deviceId: String?) {
    guard let target = deviceId ?? soleDevice() else { return }
    peers[target]?.readRSSI()
  }

  func stop() {
    wantsScanning = false
    central?.stopScan()
    peripheralManager?.stopAdvertising()
    // Nil means every link, which is what tearing the session down wants.
    disconnect(nil)
    peripheralManager?.removeAllServices()
    localCharacteristic = nil
  }
}

// MARK: - Central delegate

extension BleHandler: CBCentralManagerDelegate {

  func centralManagerDidUpdateState(_ manager: CBCentralManager) {
    // The state is now real, so anyone who asked before it settled can be told.
    flushPendingAvailability()

    if manager.state == .poweredOn, wantsScanning {
      // The adapter came on after we were asked to scan. Resuming here rather
      // than failing the original call is what makes "switch Bluetooth on"
      // recover without restarting the session.
      startScanning()
    }
  }

  func centralManager(
    _ manager: CBCentralManager,
    didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any],
    rssi RSSI: NSNumber
  ) {
    let key = peripheral.identifier.uuidString
    // Retained deliberately: CoreBluetooth discards peripherals it has no
    // strong reference to, and connect() would then silently do nothing.
    discovered[key] = peripheral

    emit([
      "t": now(), "e": "discovered",
      "device": key,
      "id": FlutterStandardTypedData(bytes: BleHandler.peerId(from: advertisementData)),
      "rssi": RSSI.intValue,
    ])
  }

  func centralManager(_ manager: CBCentralManager, didConnect peripheral: CBPeripheral) {
    peripheral.discoverServices([BleHandler.serviceUuid])
  }

  func centralManager(
    _ manager: CBCentralManager,
    didFailToConnect peripheral: CBPeripheral,
    error: Error?
  ) {
    let id = peripheral.identifier.uuidString
    peers.removeValue(forKey: id)
    connecting.remove(id)
    emitError("connect-failed", error?.localizedDescription ?? "connect failed")
    emitPhase("disconnected", device: id)
    resumeScanning()
  }

  func centralManager(
    _ manager: CBCentralManager,
    didDisconnectPeripheral peripheral: CBPeripheral,
    error: Error?
  ) {
    let id = peripheral.identifier.uuidString
    peerCharacteristics.removeValue(forKey: id)
    peers.removeValue(forKey: id)
    connecting.remove(id)
    emitPhase("disconnected", device: id)
    // The slots still looking get their scan back, whether this link came up
    // and dropped or never came up at all.
    resumeScanning()
  }

  /// Parses the hex local name back into the ephemeral ID bytes. Anything that
  /// is not clean hex yields empty data rather than a partial ID — a stranger's
  /// device name must never be mistaken for a valid tag.
  /// Extracts the peer's ephemeral ID from an advertisement, in whichever of the
  /// two encodings the peer's platform was able to use.
  ///
  /// The two platforms cannot advertise alike. `CBPeripheralManager` accepts
  /// only service UUIDs and a local name, so an iPhone sends the ID as hex in
  /// the local name; Android has no such limit and sends it as service data,
  /// where it costs fewer bytes and leaks no name.
  ///
  /// Both encodings must therefore be *read* here, not just the local one.
  /// Reading only the local name meant an iPhone scanning an Android peer
  /// recovered an empty ID, which fails authentication in Dart, so the peer was
  /// discarded as not ours and the pair never elected roles or connected.
  /// iPhone-to-iPhone and Android-to-Android worked; only the mixed pair broke.
  static func peerId(from advertisementData: [String: Any]) -> Data {
    // Service data first: an Android peer, and the cheaper encoding.
    if let serviceData = advertisementData[CBAdvertisementDataServiceDataKey]
      as? [CBUUID: Data], let id = serviceData[BleHandler.serviceUuid], !id.isEmpty
    {
      return id
    }
    // Local name as hex: an iOS peer.
    let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
    return hexToData(name)
  }

  static func hexToData(_ hex: String) -> Data {
    guard hex.count % 2 == 0, !hex.isEmpty else { return Data() }
    var out = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return Data() }
      out.append(byte)
      index = next
    }
    return out
  }
}

// MARK: - Peripheral (remote) delegate

extension BleHandler: CBPeripheralDelegate {

  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let service = peripheral.services?.first(where: { $0.uuid == BleHandler.serviceUuid })
    else {
      emitError("no-service", "Peer does not expose the link service")
      central?.cancelPeripheralConnection(peripheral)
      return
    }
    peripheral.discoverCharacteristics([BleHandler.packetUuid], for: service)
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    guard
      let characteristic = service.characteristics?
        .first(where: { $0.uuid == BleHandler.packetUuid })
    else {
      emitError("no-characteristic", "Link service has no packet characteristic")
      return
    }
    let id = peripheral.identifier.uuidString
    peerCharacteristics[id] = characteristic
    // Without this the link connects perfectly and never delivers a packet.
    peripheral.setNotifyValue(true, for: characteristic)
    connecting.remove(id)
    emitPhase(
      "ready",
      mtu: peripheral.maximumWriteValueLength(for: .withoutResponse),
      role: "central",
      device: id
    )
    // This link is up; anybody still looking may resume.
    resumeScanning()
  }

  func peripheral(
    _ peripheral: CBPeripheral,
    didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard characteristic.uuid == BleHandler.packetUuid, let value = characteristic.value
    else { return }
    emit([
      "t": now(), "e": "packet",
      "data": FlutterStandardTypedData(bytes: value),
      "device": peripheral.identifier.uuidString,
    ])
  }

  func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
    guard error == nil else { return }
    emit([
      "t": now(), "e": "rssi", "rssi": RSSI.intValue,
      "device": peripheral.identifier.uuidString,
    ])
  }
}

// MARK: - Peripheral manager delegate

extension BleHandler: CBPeripheralManagerDelegate {

  func peripheralManagerDidUpdateState(_ manager: CBPeripheralManager) {
    if manager.state == .poweredOn, let pending = pendingAdvertiseId {
      startAdvertising(pending)
    }
  }

  func peripheralManagerDidStartAdvertising(_ manager: CBPeripheralManager, error: Error?) {
    if let error = error {
      emitError("advertise-failed", error.localizedDescription)
      return
    }
    emitPhase("advertising")
  }

  func peripheralManager(
    _ manager: CBPeripheralManager,
    central: CBCentral,
    didSubscribeTo characteristic: CBCharacteristic
  ) {
    subscribedCentrals[central.identifier.uuidString] = central
    emitPhase(
      "ready",
      mtu: central.maximumUpdateValueLength,
      role: "peripheral",
      device: central.identifier.uuidString
    )
  }

  func peripheralManager(
    _ manager: CBPeripheralManager,
    central: CBCentral,
    didUnsubscribeFrom characteristic: CBCharacteristic
  ) {
    let id = central.identifier.uuidString
    if subscribedCentrals.removeValue(forKey: id) != nil {
      emitPhase("disconnected", device: id)
    }
  }

  func peripheralManager(
    _ manager: CBPeripheralManager,
    didReceiveWrite requests: [CBATTRequest]
  ) {
    for request in requests where request.characteristic.uuid == BleHandler.packetUuid {
      if let value = request.value {
        emit([
          "t": now(), "e": "packet",
          "data": FlutterStandardTypedData(bytes: value),
          "device": request.central.identifier.uuidString,
        ])
      }
    }
    // Required even for write-without-response, or CoreBluetooth stalls the
    // queue and every later packet is silently dropped.
    if let first = requests.first {
      manager.respond(to: first, withResult: .success)
    }
  }
}
