import Flutter
import UIKit
#if canImport(AdServices)
import AdServices
#endif

/// Native side of nestcore_flutter analytics: device / app info and the
/// AdServices attribution token (Apple Search Ads). Best-effort: errors are
/// returned as FlutterError, never raised into the app.
public class NestCoreFlutterPlugin: NSObject, FlutterPlugin {
  static let channelName = "nestcore_flutter/analytics"

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: channelName, binaryMessenger: registrar.messenger())
    let instance = NestCoreFlutterPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getDeviceInfo":
      result(deviceInfo())
    case "getAppleAdsToken":
      appleAdsToken(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func deviceInfo() -> [String: Any?] {
    let device = UIDevice.current
    let bundle = Bundle.main
    return [
      "model": machineIdentifier() ?? device.model,
      "brand": "Apple",
      "os_version": device.systemVersion,
      "app_version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      "build_number": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      "timezone": TimeZone.current.identifier,
      "is_tablet": device.userInterfaceIdiom == .pad,
    ]
  }

  /// Hardware identifier such as "iPhone15,2" ("x86_64"/"arm64" on simulators).
  private func machineIdentifier() -> String? {
    var systemInfo = utsname()
    uname(&systemInfo)
    let identifier = withUnsafePointer(to: &systemInfo.machine) {
      $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
    return identifier.isEmpty ? nil : identifier
  }

  /// nil when AdServices is unavailable (iOS < 14.3); a FlutterError when the
  /// token could not be generated right now (try again on a later launch).
  private func appleAdsToken(result: @escaping FlutterResult) {
    #if canImport(AdServices)
    if #available(iOS 14.3, *) {
      // attributionToken() makes a network-free but potentially slow call:
      // keep it off the main thread.
      DispatchQueue.global(qos: .utility).async {
        do {
          let token = try AAAttribution.attributionToken()
          DispatchQueue.main.async { result(token) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "token_unavailable",
                                message: error.localizedDescription,
                                details: nil))
          }
        }
      }
      return
    }
    #endif
    result(nil)
  }
}
