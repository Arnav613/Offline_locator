import CoreBluetooth
import CoreLocation
import Flutter
import UIKit

/**
 Runtime permissions, driven from Dart so onboarding can explain each one before
 the system prompt appears.

 ## iOS asks exactly once

 There is no equivalent of Android's "denied but askable" state. A refusal is
 final for the life of the install, and the only route back is the Settings app.
 That is why nothing here requests anything on launch, and why a denial is
 reported as `blocked` rather than `denied` — offering a button that prompts
 again would give the user a button that provably does nothing.

 ## Bluetooth authorization is requested by using Bluetooth

 There is no `requestAuthorization` for CoreBluetooth. Instantiating a
 `CBCentralManager` is what shows the prompt, and the answer arrives as a state
 change on its delegate. So the manager here exists solely to trigger and
 observe that, and is deliberately separate from the one `BleHandler` owns: the
 scan and advertise machinery should not have to be alive for onboarding to ask
 a question.
 */
final class PermissionsHandler: NSObject, CLLocationManagerDelegate, CBCentralManagerDelegate {

  static let methodChannelName = "offline_location/permissions"

  private let location = CLLocationManager()

  /// Created lazily, on the first request. Constructing it is the prompt, so it
  /// must not happen at launch or merely on a status check.
  private var bluetooth: CBCentralManager?

  /// The in-flight request. Held until both answers are in.
  private var pending: FlutterResult?
  private var awaitingLocation = false
  private var awaitingBluetooth = false

  override init() {
    super.init()
    location.delegate = self
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "status":
      result(status())
    case "request":
      request(result)
    case "openSettings":
      openSettings()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Status

  private func status() -> [String: String] {
    return [
      "location": locationState(),
      "bluetooth": bluetoothState(),
    ]
  }

  private func locationState() -> String {
    // The instance property is iOS 14; the deployment target is 13.
    let status: CLAuthorizationStatus
    if #available(iOS 14.0, *) {
      status = location.authorizationStatus
    } else {
      status = CLLocationManager.authorizationStatus()
    }
    switch status {
    case .notDetermined:
      return "undetermined"
    case .authorizedWhenInUse, .authorizedAlways:
      return "granted"
    case .denied, .restricted:
      return "blocked"
    @unknown default:
      return "unknown"
    }
  }

  private func bluetoothState() -> String {
    switch CBManager.authorization {
    case .notDetermined:
      return "undetermined"
    case .allowedAlways:
      return "granted"
    case .denied, .restricted:
      return "blocked"
    @unknown default:
      return "unknown"
    }
  }

  // MARK: - Request

  private func request(_ result: @escaping FlutterResult) {
    // A second request while one is in flight would strand the first result and
    // crash the channel on reply.
    if pending != nil {
      result(status())
      return
    }

    awaitingLocation = locationState() == "undetermined"
    awaitingBluetooth = bluetoothState() == "undetermined"

    // Nothing outstanding that a prompt could change. Anything already blocked
    // stays blocked; that is what `openSettings` is for.
    if !awaitingLocation && !awaitingBluetooth {
      result(status())
      return
    }

    pending = result

    if awaitingLocation {
      location.requestWhenInUseAuthorization()
    }
    if awaitingBluetooth {
      // Constructing it *is* the request. Kept as a property so it outlives
      // this call and its delegate callback can still be delivered.
      bluetooth = CBCentralManager(delegate: self, queue: nil)
    }
  }

  /// Replies once every prompt this request raised has been answered.
  private func settleIfDone() {
    guard let result = pending, !awaitingLocation, !awaitingBluetooth else { return }
    pending = nil
    result(status())
  }

  // MARK: - CLLocationManagerDelegate

  @available(iOS 14.0, *)
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    guard locationState() != "undetermined" else { return }
    awaitingLocation = false
    settleIfDone()
  }

  func locationManager(
    _ manager: CLLocationManager,
    didChangeAuthorization status: CLAuthorizationStatus
  ) {
    // The pre-iOS-14 callback. On 14 and above both fire; the guard makes the
    // second one a no-op rather than a double reply.
    guard status != .notDetermined else { return }
    awaitingLocation = false
    settleIfDone()
  }

  // MARK: - CBCentralManagerDelegate

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    // Fires for the radio being switched on and off as well as for the
    // authorization answer, so the authorization is what is actually checked.
    guard bluetoothState() != "undetermined" else { return }
    awaitingBluetooth = false
    settleIfDone()
  }

  // MARK: - Settings

  private func openSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    DispatchQueue.main.async {
      UIApplication.shared.open(url)
    }
  }
}
