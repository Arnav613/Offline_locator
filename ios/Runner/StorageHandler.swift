import Flutter
import Foundation

/// Tells Dart where to write recordings.
///
/// The Documents directory, which `UIFileSharingEnabled` and
/// `LSSupportsOpeningDocumentsInPlace` expose to Finder and the Files app — so a
/// `.olog` recorded in a venue can be dragged onto the laptop without a share
/// sheet or a cable-side tool. That transfer sits directly between walking a
/// loop and knowing the drift number.
final class StorageHandler {

  static let methodChannelName = "offline_location/storage"

  private static let logsDirectory = "logs"

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "logDirectory":
      do {
        result(try logDirectory().path)
      } catch {
        result(FlutterError(
          code: "no-log-directory",
          message: "Could not create the log directory: \(error)",
          details: nil))
      }
    case "secureDirectory":
      do {
        result(try secureDirectory().path)
      } catch {
        result(FlutterError(
          code: "no-secure-directory",
          message: "Could not create the private directory: \(error)",
          details: nil))
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func logDirectory() throws -> URL {
    let documents = try FileManager.default.url(
      for: .documentDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true)
    let logs = documents.appendingPathComponent(StorageHandler.logsDirectory, isDirectory: true)
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    return logs
  }

  /// Application Support, for the paired session and nothing else.
  ///
  /// Deliberately *not* [logDirectory]. Everything that makes the Documents
  /// directory good — Finder and the Files app can reach it, so a recording can
  /// be dragged off — makes it the wrong place for a session key. Application
  /// Support is not exposed by `UIFileSharingEnabled`.
  ///
  /// That is storage hygiene, not encryption, and it should not be described as
  /// more than it is: an unencrypted device backup still carries this file.
  private func secureDirectory() throws -> URL {
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true)
    // Unlike Documents, Application Support is not guaranteed to exist.
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    return support
  }
}
