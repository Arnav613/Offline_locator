import Flutter
import Foundation
import NearbyInteraction
import simd

/// UWB ranging for the paired-phone link, via NearbyInteraction.
///
/// ## Status: written, never run
///
/// Stated up front because every other native file here documents measurements
/// and this one cannot. Development hardware for this project is a Samsung A55,
/// which has no UWB radio and does not run iOS; nothing below has executed. It
/// is written from the NearbyInteraction API surface, and the first bring-up on
/// two U1/U2 iPhones should be treated as the real review.
///
/// ## Why the handshake is out of band
///
/// An `NISession` cannot find a peer by itself. Each side must hand the other
/// its `NIDiscoveryToken` over some channel of the app's own making before
/// `NINearbyPeerConfiguration` can be built. The pair already share a BLE link,
/// so that link carries the archived token as a control frame — see
/// `ControlFrameCodec` in Dart.
///
/// ## Roles are nominal here
///
/// Unlike Android, NearbyInteraction is symmetric: both sides create a session,
/// both publish a token, both run the same configuration. The controller and
/// controlee distinction is carried through the Dart API for one platform's
/// benefit and is deliberately ignored here rather than being allowed to shape
/// an iOS-only asymmetry that does not exist.
@available(iOS 14.0, *)
final class UwbHandler: NSObject, FlutterStreamHandler, NISessionDelegate {

  static let methodChannelName = "offline_location/uwb"
  static let eventChannelName = "offline_location/uwb/events"

  private var session: NISession?
  private var events: FlutterEventSink?

  /// Serialises session mutation against delegate callbacks, which arrive on the
  /// main queue.
  private let queue = DispatchQueue.main

  // MARK: - Method channel

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "availability":
      result(availability())

    case "prepareSession":
      prepareSession(result: result)

    case "startRanging":
      guard
        let args = call.arguments as? [String: Any],
        let data = args["peer"] as? FlutterStandardTypedData
      else {
        result(FlutterError(code: "no-peer", message: "startRanging needs the peer handshake", details: nil))
        return
      }
      startRanging(peerHandshake: data.data, result: result)

    case "stopRanging":
      stopRanging()
      result(nil)

    case "dispose":
      stop()
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Whether ranging can run at all.
  ///
  /// The distinction between reasons matters to the user: a phone without a U1
  /// chip is a permanent "no" worth saying once, whereas a declined consent
  /// prompt is recoverable.
  ///
  /// Consent is deliberately *not* probed here. On iOS the NearbyInteraction
  /// prompt fires on the first `run(_:)`, and there is no API to ask beforehand
  /// — so a device reports ready and surfaces a denial later as a session
  /// invalidation, which is mapped to a fatal error.
  private func availability() -> [String: Any?] {
    if #available(iOS 16.0, *) {
      guard NISession.deviceCapabilities.supportsPreciseDistanceMeasurement else {
        return ["ready": false, "reason": "noHardware"]
      }
      return ["ready": true, "reason": nil]
    } else {
      guard NISession.isSupported else {
        return ["ready": false, "reason": "noHardware"]
      }
      return ["ready": true, "reason": nil]
    }
  }

  // MARK: - Session setup

  /// Creates the session and returns its archived discovery token.
  ///
  /// A fresh `NISession` per call, and the old one is torn down. The token the
  /// peer receives belongs to *this* session; running a peer's token against a
  /// session created later is a configuration the framework rejects, and the
  /// failure surfaces far from its cause.
  private func prepareSession(result: @escaping FlutterResult) {
    stopRanging()

    let created = NISession()
    created.delegate = self
    session = created

    guard let token = created.discoveryToken else {
      session = nil
      result(
        FlutterError(
          code: "no-token",
          message: "NISession produced no discovery token",
          details: nil))
      return
    }

    do {
      // `requiringSecureCoding: true` because NIDiscoveryToken supports it and
      // the unarchiving side below insists on it. The two must agree.
      let data = try NSKeyedArchiver.archivedData(
        withRootObject: token, requiringSecureCoding: true)
      emitPhase("preparing")
      result(FlutterStandardTypedData(bytes: data))
    } catch {
      session = nil
      result(
        FlutterError(
          code: "prepare-failed",
          message: "Could not archive the discovery token: \(error.localizedDescription)",
          details: nil))
    }
  }

  private func startRanging(peerHandshake: Data, result: @escaping FlutterResult) {
    guard let session = session else {
      result(FlutterError(code: "no-session", message: "startRanging before prepareSession", details: nil))
      return
    }

    let peerToken: NIDiscoveryToken?
    do {
      peerToken = try NSKeyedUnarchiver.unarchivedObject(
        ofClass: NIDiscoveryToken.self, from: peerHandshake)
    } catch {
      result(
        FlutterError(
          code: "bad-handshake",
          message: "Peer handshake is not a discovery token: \(error.localizedDescription)",
          details: nil))
      return
    }

    guard let peerToken = peerToken else {
      result(
        FlutterError(
          code: "bad-handshake", message: "Peer handshake unarchived to nil", details: nil))
      return
    }

    let configuration = NINearbyPeerConfiguration(peerToken: peerToken)
    session.run(configuration)
    emitPhase("ranging")
    result(nil)
  }

  private func stopRanging() {
    session?.invalidate()
    session = nil
  }

  func stop() {
    stopRanging()
    events = nil
  }

  // MARK: - NISessionDelegate

  func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
    // Exactly one peer in a NINearbyPeerConfiguration, but the callback is
    // plural and defensive iteration costs nothing.
    for object in nearbyObjects {
      guard let distance = object.distance else { continue }

      var azimuth: Double?
      var elevation: Double?
      if let direction = object.direction {
        azimuth = Double(Self.azimuth(from: direction))
        elevation = Double(Self.elevation(from: direction))
      }

      emit([
        "e": "range",
        "t": now(),
        "d": Double(distance),
        "az": azimuth as Any?,
        "el": elevation as Any?,
      ])
    }
  }

  func session(
    _ session: NISession, didRemove nearbyObjects: [NINearbyObject],
    reason: NINearbyObject.RemovalReason
  ) {
    // Peer out of range or timed out. Not an error: the ordinary end of a
    // session, and the coordinator rebuilds when the BLE link says they are
    // back.
    emitPhase("stopped")
  }

  func sessionWasSuspended(_ session: NISession) {
    emitPhase("stopped")
  }

  func sessionSuspensionEnded(_ session: NISession) {
    // The framework requires the configuration to be re-run after suspension.
    // Reported as `stopped` so the coordinator rebuilds from scratch rather than
    // this file quietly holding a session Dart believes is dead.
    emitPhase("stopped")
  }

  func session(_ session: NISession, didInvalidateWith error: Error) {
    // `NIError.userDidNotAllow` is the declined consent prompt, and it is
    // terminal: iOS will not ask again for the lifetime of the install, so
    // retrying is pure battery.
    let fatal: Bool
    if let niError = error as? NIError, niError.code == .userDidNotAllow {
      fatal = true
    } else {
      fatal = false
    }

    emit([
      "e": "error",
      "t": now(),
      "code": fatal ? "permissionDenied" : "invalidated",
      "message": error.localizedDescription,
      "fatal": fatal,
    ])
    emitPhase("stopped")
    self.session = nil
  }

  // MARK: - Geometry

  /// Horizontal angle to the peer, radians, in the device frame.
  ///
  /// NearbyInteraction's `direction` is a unit vector in the device's own
  /// coordinate system: **+x right, +y up, +z out of the screen toward the
  /// user**. So the direction the back of the phone faces is `-z`, and that is
  /// taken as "forward" here — the axis a bearing is measured from.
  ///
  /// **This convention is the single most likely thing to be wrong at bring-up.**
  /// `Engine._onUwb` adds the device's own heading to this value and hands the
  /// sum to the filter as a world-frame bearing, so a sign error or a 90-degree
  /// offset here rotates the peer's position without making anything fail. No
  /// closed-loop test can catch it: a loop closes just as well when the whole
  /// map is rotated. Check it against a peer at a known bearing before trusting
  /// any number the radar draws.
  ///
  /// `atan2` rather than the small-angle `asin` used in Apple's sample code,
  /// because the latter is only valid inside the narrow field of view and
  /// degrades silently outside it.
  private static func azimuth(from direction: simd_float3) -> Float {
    return atan2(direction.x, -direction.z)
  }

  /// Elevation, radians, positive upward. Unused by the 2-D filter today and
  /// carried because the barometer path may want it.
  private static func elevation(from direction: simd_float3) -> Float {
    return asin(max(-1.0, min(1.0, direction.y)))
  }

  // MARK: - Event channel

  func onListen(withArguments arguments: Any?, eventSink: @escaping FlutterEventSink) -> FlutterError? {
    events = eventSink
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    events = nil
    return nil
  }

  private func emitPhase(_ phase: String) {
    emit(["e": "phase", "t": now(), "phase": phase])
  }

  private func emit(_ payload: [String: Any?]) {
    queue.async { [weak self] in
      self?.events?(payload)
    }
  }

  /// Microseconds on the monotonic since-boot clock — the same base as
  /// `CMLogItem.timestamp`, so ranging fixes and sensor samples share one
  /// ordered timeline.
  ///
  /// Unlike Android, NearbyInteraction attaches no timestamp to a
  /// `NINearbyObject`, so this is the callback time rather than the measurement
  /// time. The difference is the framework's own delivery latency and cannot be
  /// recovered from here; it is the one unavoidable place in the app where a
  /// sample is stamped on arrival.
  private func now() -> Int64 {
    return Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
  }
}
