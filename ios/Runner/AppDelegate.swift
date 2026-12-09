import AVFoundation
import Flutter
import Network
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var proxyChannel: FlutterMethodChannel?
  private var formFactorChannel: FlutterMethodChannel?
  private var iosAudioSessionChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let controller = window?.rootViewController as? FlutterViewController {
      formFactorChannel = FlutterMethodChannel(
        name: "s.s.saturn/form_factor",
        binaryMessenger: controller.binaryMessenger
      )
      formFactorChannel?.setMethodCallHandler { call, result in
        guard call.method == "isPhone" else {
          result(FlutterMethodNotImplemented)
          return
        }
        result(UIDevice.current.userInterfaceIdiom == .phone)
      }
      proxyChannel = FlutterMethodChannel(
        name: "s.s.saturn/webview_proxy",
        binaryMessenger: controller.binaryMessenger
      )
      proxyChannel?.setMethodCallHandler { call, result in
        guard call.method == "configure" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let args = call.arguments as? [String: Any]
        guard #available(iOS 17.0, *) else {
          if args?["address"] == nil { result(nil); return }
          result(FlutterError(code: "UNSUPPORTED", message: "WebView proxy requires iOS 17", details: nil))
          return
        }
        guard let address = args?["address"] as? String, !address.isEmpty else {
          WKWebsiteDataStore.default().proxyConfigurations = []
          result(nil)
          return
        }
        guard let components = URLComponents(string: "http://\(address)"),
              let host = components.host,
              let port = components.port,
              let networkPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
          result(FlutterError(code: "INVALID_PROXY", message: "Invalid proxy address", details: nil))
          return
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: networkPort)
        var proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        if let username = args?["username"] as? String, !username.isEmpty {
          proxy.applyCredential(username: username, password: args?["password"] as? String ?? "")
        }
        proxy.excludedDomains = ["localhost", "127.0.0.1", "::1"]
        WKWebsiteDataStore.default().proxyConfigurations = [proxy]
        result(nil)
      }
      iosAudioSessionChannel = FlutterMethodChannel(
        name: "s.s.saturn/ios_audio_session",
        binaryMessenger: controller.binaryMessenger
      )
      iosAudioSessionChannel?.setMethodCallHandler { call, result in
        let session = AVAudioSession.sharedInstance()
        do {
          if call.method == "activate" {
            // Long-form audio policy enables iOS low-power background buffering
            // and proper AirPlay / lockscreen routing.
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            try session.setActive(true)
          } else if call.method == "deactivate" {
            // Deactivating on pause allows iOS to cleanly suspend the app and
            // saves significant background battery.
            try session.setActive(false, options: .notifyOthersOnDeactivation)
          }
          result(nil)
        } catch {
          result(FlutterError(code: "AUDIO_SESSION", message: error.localizedDescription, details: nil))
        }
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
}
