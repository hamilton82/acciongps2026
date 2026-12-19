import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  // Diagnostico APNs: captura el resultado nativo del registro con Apple.
  // iOS devuelve aqui el motivo exacto del fallo (firma, red, entitlement...).
  // Se guarda en UserDefaults (mismo almacén que usa shared_preferences en
  // Dart) para que el SnackBar pueda mostrarlo en pantalla sin depender del
  // timing de un MethodChannel.
  static let apnsErrorKey = "apns_last_error"
  static let apnsTokenKey = "apns_token_prefix"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UserDefaults.standard.set("aun no intentado", forKey: AppDelegate.apnsErrorKey)
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
    UserDefaults.standard.set("", forKey: AppDelegate.apnsErrorKey)
    UserDefaults.standard.set(String(hex.prefix(16)), forKey: AppDelegate.apnsTokenKey)
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    let ns = error as NSError
    let msg = "iOS rechazo APNs: \(ns.domain) code \(ns.code) - \(ns.localizedDescription)"
    UserDefaults.standard.set(msg, forKey: AppDelegate.apnsErrorKey)
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }
}
