import AVFoundation
import Flutter
import MediaPlayer
import Network
import UIKit
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var proxyChannel: FlutterMethodChannel?
  private var formFactorChannel: FlutterMethodChannel?
  private var iosAudioSessionChannel: FlutterMethodChannel?
  private var iosMediaBridgeChannel: FlutterMethodChannel?

  private var nowPlayingInfo: [String: Any] = [:]
  private var currentArtUrl: String = ""
  private var artworkCache: [String: MPMediaItemArtwork] = [:]
  private var remoteCommandsConfigured = false
  private var audioNotificationsConfigured = false
  private var ignoreInterruptions = false
  private var isPlayingState = false
  private var wasPlayingBeforeInterruption = false
  private var hiddenVolumeView: MPVolumeView?
  private var volumeKeysChannel: FlutterMethodChannel?
  private var captureVolumeKeys = false
  private var lastObservedVolume: Float = AVAudioSession.sharedInstance().outputVolume
  private var volumeObservation: NSKeyValueObservation?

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

      volumeKeysChannel = FlutterMethodChannel(
        name: "s.s.saturn/volume_keys",
        binaryMessenger: controller.binaryMessenger
      )
      volumeKeysChannel?.setMethodCallHandler { [weak self] call, result in
        guard let self = self, call.method == "setCapture" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let args = call.arguments as? [String: Any]
        self.captureVolumeKeys = (args?["enabled"] as? Bool) ?? false
        if self.captureVolumeKeys && self.volumeObservation == nil {
          let session = AVAudioSession.sharedInstance()
          try? session.setActive(true)
          self.lastObservedVolume = session.outputVolume
          self.volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self = self, self.captureVolumeKeys, let v = change.newValue else { return }
            let direction = v > self.lastObservedVolume ? "up" : "down"
            self.lastObservedVolume = v
            DispatchQueue.main.async {
              self.volumeKeysChannel?.invokeMethod("onVolumeKey", arguments: ["direction": direction])
            }
          }
        }
        result(nil)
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
      iosAudioSessionChannel?.setMethodCallHandler { [weak self] call, result in
        let session = AVAudioSession.sharedInstance()
        do {
          if call.method == "activate" {
            if self?.ignoreInterruptions == true {
              try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            } else {
              // Long-form audio policy enables iOS low-power background buffering
              // and proper AirPlay / lockscreen routing.
              try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            }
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

      iosMediaBridgeChannel = FlutterMethodChannel(
        name: "s.s.saturn/ios_media_bridge",
        binaryMessenger: controller.binaryMessenger
      )
      iosMediaBridgeChannel?.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(nil)
          return
        }
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "initialize":
          self.setupRemoteCommands()
          self.setupAudioSessionNotifications()
          result(true)
        case "updateMetadata":
          self.handleUpdateMetadata(args)
          result(nil)
        case "updatePlaybackState":
          self.isPlayingState = (args["playing"] as? Bool) ?? false
          self.handleUpdatePlaybackState(args)
          result(nil)
        case "setIgnoreInterruptions":
          self.ignoreInterruptions = (args["ignore"] as? Bool) ?? false
          if self.ignoreInterruptions {
            self.wasPlayingBeforeInterruption = false
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
          } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
          }
          result(nil)
        case "getSystemVolume":
          result(Double(AVAudioSession.sharedInstance().outputVolume))
        case "setSystemVolume":
          if let vol = (args["volume"] as? NSNumber)?.floatValue {
            self.setIosSystemVolume(max(0.0, min(1.0, vol)))
          }
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func setIosSystemVolume(_ volume: Float) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if self.hiddenVolumeView == nil {
        let view = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 1, height: 1))
        view.alpha = 0.01
        self.window?.addSubview(view)
        self.hiddenVolumeView = view
      }
      if let slider = self.hiddenVolumeView?.subviews.first(where: { $0 is UISlider }) as? UISlider {
        slider.value = volume
      }
    }
  }

  private func emitMediaControl(_ action: String, seekMs: Int = 0) {
    DispatchQueue.main.async { [weak self] in
      self?.iosMediaBridgeChannel?.invokeMethod("onMediaControl", arguments: [
        "action": action,
        "seekMs": seekMs,
      ])
    }
  }

  private func setupRemoteCommands() {
    guard !remoteCommandsConfigured else { return }
    remoteCommandsConfigured = true
    UIApplication.shared.beginReceivingRemoteControlEvents()

    let center = MPRemoteCommandCenter.shared()
    center.playCommand.isEnabled = true
    center.playCommand.addTarget { [weak self] _ in
      self?.emitMediaControl("play")
      return .success
    }

    center.pauseCommand.isEnabled = true
    center.pauseCommand.addTarget { [weak self] _ in
      self?.emitMediaControl("pause")
      return .success
    }

    center.togglePlayPauseCommand.isEnabled = true
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      self?.emitMediaControl("toggle")
      return .success
    }

    center.stopCommand.isEnabled = true
    center.stopCommand.addTarget { [weak self] _ in
      self?.emitMediaControl("stop")
      return .success
    }

    center.nextTrackCommand.isEnabled = true
    center.nextTrackCommand.addTarget { [weak self] _ in
      self?.emitMediaControl("next")
      return .success
    }

    center.previousTrackCommand.isEnabled = true
    center.previousTrackCommand.addTarget { [weak self] _ in
      self?.emitMediaControl("previous")
      return .success
    }

    center.changePlaybackPositionCommand.isEnabled = true
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      let ms = max(0, Int(posEvent.positionTime * 1000.0))
      self?.emitMediaControl("seek", seekMs: ms)
      return .success
    }
  }

  private func setupAudioSessionNotifications() {
    guard !audioNotificationsConfigured else { return }
    audioNotificationsConfigured = true

    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleAudioInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: AVAudioSession.sharedInstance()
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance()
    )
  }

  @objc private func handleAudioInterruption(_ notification: Notification) {
    if ignoreInterruptions { return }
    guard let info = notification.userInfo,
          let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
      return
    }
    if type == .began {
      wasPlayingBeforeInterruption = isPlayingState
      if isPlayingState {
        emitMediaControl("pause")
      }
    } else if type == .ended {
      let shouldResume = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
        .map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
      let wasPlaying = wasPlayingBeforeInterruption
      wasPlayingBeforeInterruption = false
      if shouldResume && wasPlaying {
        emitMediaControl("play")
      }
    }
  }

  @objc private func handleRouteChange(_ notification: Notification) {
    if ignoreInterruptions { return }
    guard let info = notification.userInfo,
          let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
          let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else {
      return
    }
    // Auto-pause when headphones / AirPods are disconnected
    if reason == .oldDeviceUnavailable && isPlayingState {
      wasPlayingBeforeInterruption = false
      emitMediaControl("pause")
    }
  }

  private func handleUpdateMetadata(_ args: [String: Any]) {
    let title = args["title"] as? String ?? "Saturn"
    let artist = args["artist"] as? String ?? ""
    let album = args["album"] as? String ?? ""
    let artUrl = args["artUrl"] as? String ?? ""
    let durationMs = (args["durationMs"] as? NSNumber)?.doubleValue ?? 0.0

    nowPlayingInfo[MPMediaItemPropertyTitle] = title
    nowPlayingInfo[MPMediaItemPropertyArtist] = artist
    nowPlayingInfo[MPMediaItemPropertyAlbumTitle] = album
    nowPlayingInfo[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.audio.rawValue
    nowPlayingInfo[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
    if durationMs > 0 {
      nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = durationMs / 1000.0
    } else {
      nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
    }

    if artUrl != currentArtUrl {
      currentArtUrl = artUrl
      if let cached = artworkCache[artUrl] {
        nowPlayingInfo[MPMediaItemPropertyArtwork] = cached
      } else {
        nowPlayingInfo.removeValue(forKey: MPMediaItemPropertyArtwork)
        if !artUrl.isEmpty {
          fetchArtworkAsync(artUrl)
        }
      }
    }

    MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
  }

  private func handleUpdatePlaybackState(_ args: [String: Any]) {
    let playing = args["playing"] as? Bool ?? false
    let positionMs = (args["positionMs"] as? NSNumber)?.doubleValue ?? 0.0

    nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0.0, positionMs / 1000.0)
    nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
    if #available(iOS 13.0, *) {
      MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }
  }

  private func fetchArtworkAsync(_ artUrl: String) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      var data: Data?
      if artUrl.hasPrefix("file://"), let url = URL(string: artUrl) {
        data = try? Data(contentsOf: url)
      } else if artUrl.hasPrefix("/") {
        data = try? Data(contentsOf: URL(fileURLWithPath: artUrl))
      } else if let url = URL(string: artUrl),
                (url.scheme == "http" || url.scheme == "https") {
        data = try? Data(contentsOf: url)
      }
      guard let imgData = data, let rawImage = UIImage(data: imgData) else { return }

      // Downscale to 192x192 for fast Lock Screen / Apple Watch transfer
      let targetSize = CGSize(width: 192, height: 192)
      let renderer = UIGraphicsImageRenderer(size: targetSize)
      let scaled = renderer.image { _ in
        rawImage.draw(in: CGRect(origin: .zero, size: targetSize))
      }
      let artwork = MPMediaItemArtwork(boundsSize: targetSize) { _ in scaled }

      DispatchQueue.main.async {
        guard let self = self else { return }
        if self.artworkCache.count >= 32, let firstKey = self.artworkCache.keys.first {
          self.artworkCache.removeValue(forKey: firstKey)
        }
        self.artworkCache[artUrl] = artwork
        if self.currentArtUrl == artUrl {
          self.nowPlayingInfo[MPMediaItemPropertyArtwork] = artwork
          MPNowPlayingInfoCenter.default().nowPlayingInfo = self.nowPlayingInfo
        }
      }
    }
  }
}
