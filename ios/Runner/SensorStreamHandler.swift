import CoreLocation
import CoreMotion
import Flutter
import Foundation
import NearbyInteraction
import UIKit

/// Standard gravity, for converting CoreMotion's G units to m/s^2.
private let kGravity = 9.80665

/// Beyond this many buffered samples we drop rather than grow without bound.
private let kMaxBufferedSamples = 2000

/// iOS side of the sensor contract.
///
/// Streams batched IMU, magnetometer, attitude and pressure to Dart. Every
/// sample carries `CMLogItem.timestamp` — seconds on the monotonic
/// since-boot clock — never the time the handler happened to run. All four
/// CoreMotion sources share that clock, so the timestamps are directly
/// comparable across sensors.
///
/// Batched at ~10 Hz rather than fired per sample: 100 Hz device motion plus
/// 20 Hz magnetometer is ~220 channel messages a second, all night, for nothing.
final class SensorStreamHandler: NSObject, FlutterStreamHandler, CLLocationManagerDelegate {

  static let methodChannelName = "offline_location/sensors"
  static let eventChannelName = "offline_location/sensors/samples"

  private let motion = CMMotionManager()
  private let altimeter = CMAltimeter()

  /// Created on the main thread and only ever touched there. CoreLocation
  /// delivers its callbacks on the run loop the manager was created on, and a
  /// manager built on a bare dispatch queue has no run loop to deliver to — it
  /// simply never calls back, with no error anywhere.
  private let location = CLLocationManager()

  /// Every CoreMotion handler and the batch flush run here, serially, so the
  /// buffers need no lock. Only the hand-off to the event sink leaves it.
  private let work = DispatchQueue(label: "offline_location.sensors")
  private let motionQueue = OperationQueue()

  private var sink: FlutterEventSink?
  private var timer: DispatchSourceTimer?
  private var running = false

  // Buffers. Touched only on `work`.
  private var imuT: [Int64] = []
  private var imuV: [Double] = []
  private var magT: [Int64] = []
  private var magV: [Double] = []
  private var attT: [Int64] = []
  private var attV: [Double] = []
  private var baroT: [Int64] = []
  private var baroV: [Double] = []
  private var gpsT: [Int64] = []
  private var gpsV: [Double] = []
  private var dropped = 0

  private var gpsRunning = false

  override init() {
    super.init()
    motionQueue.maxConcurrentOperationCount = 1
    motionQueue.underlyingQueue = work
    location.delegate = self
  }

  // MARK: - Method channel

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "capabilities":
      result(capabilities())
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func capabilities() -> [String: Any] {
    return [
      "platform": "ios",
      "uwb": supportsUwb(),
      "baro": supportsBarometer(),
      "mag": motion.isMagnetometerAvailable,
      "gyro": motion.isDeviceMotionAvailable && motion.isGyroAvailable,
      // Denied authorization leaves every API present and every update absent,
      // which on the readout is indistinguishable from being under a roof. Said
      // honestly here so the debug screen can name the real reason.
      "gps": supportsLocation(),
      "device": machineIdentifier(),
      "os": "iOS \(UIDevice.current.systemVersion)",
    ]
  }

  private func supportsLocation() -> Bool {
    // The instance property is iOS 14; the deployment target is 13.
    let status: CLAuthorizationStatus
    if #available(iOS 14.0, *) {
      status = location.authorizationStatus
    } else {
      status = CLLocationManager.authorizationStatus()
    }
    switch status {
    case .denied, .restricted:
      return false
    default:
      return true
    }
  }

  private func supportsUwb() -> Bool {
    if #available(iOS 16.0, *) {
      return NISession.deviceCapabilities.supportsPreciseDistanceMeasurement
    }
    if #available(iOS 14.0, *) {
      return NISession.isSupported
    }
    return false
  }

  /// Availability alone is not enough: the barometer sits behind Motion &
  /// Fitness authorization, and a denied prompt leaves `isRelativeAltitude`
  /// available while every update fails. Reporting it as absent is the honest
  /// answer, and the pair negotiation then simply never offers relative altitude.
  private func supportsBarometer() -> Bool {
    guard CMAltimeter.isRelativeAltitudeAvailable() else { return false }
    switch CMAltimeter.authorizationStatus() {
    case .denied, .restricted:
      return false
    default:
      return true
    }
  }

  /// "iPhone14,5" rather than the useless "iPhone" from `UIDevice.model`.
  /// Sensor quirks are per-model, and a log that cannot name its hardware
  /// cannot be compared against another one.
  private func machineIdentifier() -> String {
    var info = utsname()
    uname(&info)
    let machine = info.machine
    let identifier = withUnsafePointer(to: machine) { pointer in
      pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: machine)) {
        String(validatingUTF8: $0) ?? "unknown"
      }
    }
    return identifier
  }

  // MARK: - Event channel

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    sink = events

    let args = arguments as? [String: Any] ?? [:]
    let imuHz = (args["imuHz"] as? NSNumber)?.doubleValue ?? 100
    let magHz = (args["magHz"] as? NSNumber)?.doubleValue ?? 20
    let batchMs = (args["batchMs"] as? NSNumber)?.doubleValue ?? 100
    let gpsMs = (args["gpsMs"] as? NSNumber)?.doubleValue ?? 0

    start(
      imuHz: max(imuHz, 1),
      magHz: max(magHz, 1),
      batchMs: max(batchMs, 10),
      wantsGps: gpsMs > 0
    )
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stop()
    sink = nil
    return nil
  }

  private func start(imuHz: Double, magHz: Double, batchMs: Double, wantsGps: Bool) {
    guard !running else { return }
    running = true

    work.async { self.resetBuffers() }

    if wantsGps { startGps() }

    if motion.isDeviceMotionAvailable {
      motion.deviceMotionUpdateInterval = 1.0 / imuHz
      // xArbitraryZVertical is the *non-magnetic* reference frame: gravity
      // aligned, yaw origin arbitrary and slowly drifting. Deliberate — the
      // magnetometer-referenced frames fold in a signal that a club makes
      // confidently wrong, and our own gate would never get to reject it.
      motion.startDeviceMotionUpdates(
        using: .xArbitraryZVertical,
        to: motionQueue
      ) { [weak self] deviceMotion, _ in
        guard let self = self, let dm = deviceMotion else { return }
        self.appendDeviceMotion(dm)
      }
    }

    if motion.isMagnetometerAvailable {
      motion.magnetometerUpdateInterval = 1.0 / magHz
      // The raw magnetometer, not `deviceMotion.magneticField`: we want the
      // uncorrected body-frame field so our own anomaly gate decides what to
      // trust. iOS supplies no hard-iron estimate alongside it, so `magB` stays
      // absent on this platform.
      motion.startMagnetometerUpdates(to: motionQueue) { [weak self] data, _ in
        guard let self = self, let m = data else { return }
        self.appendMagnetometer(m)
      }
    }

    if supportsBarometer() {
      altimeter.startRelativeAltitudeUpdates(to: motionQueue) { [weak self] data, _ in
        guard let self = self, let a = data else { return }
        self.appendAltitude(a)
      }
    }

    let t = DispatchSource.makeTimerSource(queue: work)
    t.schedule(deadline: .now() + .milliseconds(Int(batchMs)),
               repeating: .milliseconds(Int(batchMs)))
    t.setEventHandler { [weak self] in self?.flush() }
    t.resume()
    timer = t
  }

  /// Brings GNSS up, as a reference track to score dead reckoning against.
  ///
  /// There is no update-interval knob on iOS — CoreLocation delivers when it has
  /// something, which with best accuracy and no distance filter is about 1 Hz.
  /// The requested interval from Dart therefore only decides whether to run at
  /// all, and the Dart side is written not to assume a rate from either platform.
  private func startGps() {
    let begin = { [weak self] in
      guard let self = self else { return }
      self.location.desiredAccuracy = kCLLocationAccuracyBest
      // Every fix, including the ones taken standing still: a stationary stretch
      // is exactly where a step detector firing on nothing shows up.
      self.location.distanceFilter = kCLDistanceFilterNone
      self.location.requestWhenInUseAuthorization()
      self.location.startUpdatingLocation()
      self.gpsRunning = true
    }
    if Thread.isMainThread { begin() } else { DispatchQueue.main.async(execute: begin) }
  }

  func stop() {
    guard running else { return }
    running = false

    motion.stopDeviceMotionUpdates()
    motion.stopMagnetometerUpdates()
    altimeter.stopRelativeAltitudeUpdates()

    if gpsRunning {
      gpsRunning = false
      let end: () -> Void = { [weak self] in self?.location.stopUpdatingLocation() }
      if Thread.isMainThread { end() } else { DispatchQueue.main.async(execute: end) }
    }

    timer?.cancel()
    timer = nil
  }

  // MARK: - Sample handlers (all on `work`)

  private func appendDeviceMotion(_ dm: CMDeviceMotion) {
    let t = micros(dm.timestamp)

    if imuT.count < kMaxBufferedSamples {
      // CoreMotion hands back gravity and user acceleration separately, in G,
      // and in the opposite sign convention to Android's accelerometer: face-up
      // on a table iOS reports -1 G on z where Android reports +9.81. Negating
      // here puts both platforms on Android's convention — proper acceleration,
      // +g along up at rest — which is what the synthetic fixtures and the step
      // detector were built against.
      let g = dm.gravity
      let u = dm.userAcceleration
      imuT.append(t)
      imuV.append(-(g.x + u.x) * kGravity)
      imuV.append(-(g.y + u.y) * kGravity)
      imuV.append(-(g.z + u.z) * kGravity)
      let r = dm.rotationRate
      imuV.append(r.x)
      imuV.append(r.y)
      imuV.append(r.z)
    } else {
      dropped += 1
    }

    if attT.count < kMaxBufferedSamples {
      // CMQuaternion is (x, y, z, w); ours is scalar-first.
      let q = dm.attitude.quaternion
      attT.append(t)
      attV.append(q.w)
      attV.append(q.x)
      attV.append(q.y)
      attV.append(q.z)
    } else {
      dropped += 1
    }
  }

  private func appendMagnetometer(_ data: CMMagnetometerData) {
    guard magT.count < kMaxBufferedSamples else {
      dropped += 1
      return
    }
    magT.append(micros(data.timestamp))
    magV.append(data.magneticField.x)
    magV.append(data.magneticField.y)
    magV.append(data.magneticField.z)
  }

  private func appendAltitude(_ data: CMAltitudeData) {
    guard baroT.count < kMaxBufferedSamples else {
      dropped += 1
      return
    }
    baroT.append(micros(data.timestamp))
    // kPa from CoreMotion, pascals on the wire.
    baroV.append(data.pressure.doubleValue * 1000.0)
  }

  /// Seconds since boot to microseconds on the same clock.
  private func micros(_ timestamp: TimeInterval) -> Int64 {
    return Int64((timestamp * 1_000_000.0).rounded())
  }

  // MARK: - CLLocationManagerDelegate (main thread)

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    // Snapshot on the delivery thread, append on `work` with every other stream.
    let fixes = locations.map {
      (
        t: monotonicMicros(of: $0.timestamp),
        lat: $0.coordinate.latitude,
        lon: $0.coordinate.longitude,
        // CoreLocation signals "invalid" with a negative value rather than nil.
        acc: $0.horizontalAccuracy >= 0 ? $0.horizontalAccuracy : Double.nan,
        course: $0.course >= 0 ? $0.course * .pi / 180.0 : Double.nan,
        speed: $0.speed >= 0 ? $0.speed : Double.nan
      )
    }

    work.async { [weak self] in
      guard let self = self, self.running else { return }
      for f in fixes {
        guard self.gpsT.count < kMaxBufferedSamples else {
          self.dropped += 1
          continue
        }
        self.gpsT.append(f.t)
        self.gpsV.append(f.lat)
        self.gpsV.append(f.lon)
        self.gpsV.append(f.acc)
        self.gpsV.append(f.course)
        self.gpsV.append(f.speed)
      }
    }
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    // Never fatal to the recording. A walk with the IMU and no GPS is still the
    // whole Phase 1 measurement; losing the night's data over a denied prompt
    // would be the expensive outcome.
    NSLog("offline_location: GNSS unavailable (\(error.localizedDescription))")
  }

  /// `CLLocation.timestamp` onto the clock every other sample here uses.
  ///
  /// This conversion is not optional and its absence is invisible. CoreLocation
  /// stamps fixes with a `Date` — wall-clock time since 1970 — while every
  /// `CMLogItem` is stamped in seconds since boot. Both are large increasing
  /// numbers, so a log built from the raw values parses, replays, and reports a
  /// truth track placed decades away from the walk it is scoring.
  ///
  /// Boot time is recomputed per fix rather than cached at startup: the
  /// difference between the two clocks moves whenever the system clock is
  /// adjusted, and a cached offset would silently bake in whatever skew existed
  /// the moment the app launched.
  private func monotonicMicros(of date: Date) -> Int64 {
    let bootWallTime = Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime
    return micros(date.timeIntervalSince1970 - bootWallTime)
  }

  // MARK: - Batching

  private func flush() {
    guard running else { return }
    if imuT.isEmpty && magT.isEmpty && attT.isEmpty && baroT.isEmpty && gpsT.isEmpty { return }

    var payload: [String: Any] = [:]
    if !imuT.isEmpty {
      payload["imuT"] = int64Data(imuT)
      payload["imuV"] = float64Data(imuV)
    }
    if !magT.isEmpty {
      payload["magT"] = int64Data(magT)
      payload["magV"] = float64Data(magV)
    }
    if !attT.isEmpty {
      payload["attT"] = int64Data(attT)
      payload["attV"] = float64Data(attV)
    }
    if !baroT.isEmpty {
      payload["baroT"] = int64Data(baroT)
      payload["baroV"] = float64Data(baroV)
    }
    if !gpsT.isEmpty {
      payload["gpsT"] = int64Data(gpsT)
      payload["gpsV"] = float64Data(gpsV)
    }
    if dropped > 0 {
      payload["drop"] = dropped
      dropped = 0
    }

    resetBuffers()

    // The event sink is only safe to touch from the platform thread.
    DispatchQueue.main.async { [weak self] in
      self?.sink?(payload)
    }
  }

  private func resetBuffers() {
    imuT.removeAll(keepingCapacity: true)
    imuV.removeAll(keepingCapacity: true)
    magT.removeAll(keepingCapacity: true)
    magV.removeAll(keepingCapacity: true)
    attT.removeAll(keepingCapacity: true)
    attV.removeAll(keepingCapacity: true)
    baroT.removeAll(keepingCapacity: true)
    baroV.removeAll(keepingCapacity: true)
    gpsT.removeAll(keepingCapacity: true)
    gpsV.removeAll(keepingCapacity: true)
  }

  private func int64Data(_ values: [Int64]) -> FlutterStandardTypedData {
    return FlutterStandardTypedData(int64: values.withUnsafeBufferPointer { Data(buffer: $0) })
  }

  private func float64Data(_ values: [Double]) -> FlutterStandardTypedData {
    return FlutterStandardTypedData(float64: values.withUnsafeBufferPointer { Data(buffer: $0) })
  }
}
