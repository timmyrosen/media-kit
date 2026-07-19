import AppKit
import AVKit
import FlutterMacOS

final class MediaKitPictureInPicturePlugin: NSObject, FlutterStreamHandler {
  private static let methodChannelName = "com.alexmercerind/media_kit_video/pip"
  private static let eventChannelName = "com.alexmercerind/media_kit_video/pip/events"

  private var eventSink: FlutterEventSink?

  init(registrar: FlutterPluginRegistrar, outputManager: VideoOutputManager) {
    super.init()

    let methodChannel = FlutterMethodChannel(
      name: Self.methodChannelName,
      binaryMessenger: registrar.messenger
    )
    let eventChannel = FlutterEventChannel(
      name: Self.eventChannelName,
      binaryMessenger: registrar.messenger
    )
    methodChannel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    eventChannel.setStreamHandler(self)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "isSupported":
      result(false)
    case "isActive":
      result(false)
    case "start":
      result(
        FlutterError(
          code: "UNSUPPORTED",
          message: "Picture-in-Picture is temporarily disabled on macOS",
          details: nil
        )
      )
    case "enter":
      result(nil)
    case "stop":
      result(nil)
    case "setAutoEnter":
      result(nil)
    case "setMetadata":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }
}