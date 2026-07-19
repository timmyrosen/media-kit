import AppKit
import Accelerate
import AVFoundation
import AVKit
import CoreMedia
import OSLog

@available(macOS 12.0, *)
final class MediaKitPictureInPictureController: NSObject {
  typealias EventCallback = ([String: Any]) -> Void

  private static let logger = Logger(
    subsystem: "com.alexmercerind.media_kit_video",
    category: "PictureInPicture"
  )
  private static let argbToYpCbCr: vImage_ARGBToYpCbCr = {
    var conversion = vImage_ARGBToYpCbCr()
    var pixelRange = vImage_YpCbCrPixelRange(
      Yp_bias: 16,
      CbCr_bias: 128,
      YpRangeMax: 235,
      CbCrRangeMax: 240,
      YpMax: 255,
      YpMin: 0,
      CbCrMax: 255,
      CbCrMin: 0
    )
    let result = vImageConvert_ARGBToYpCbCr_GenerateConversion(
      kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2,
      &pixelRange,
      &conversion,
      kvImageARGB8888,
      kvImage420Yp8_CbCr8,
      vImage_Flags(kvImageNoFlags)
    )
    precondition(result == kvImageNoError)
    return conversion
  }()

  private let hostView: NSView
  private let outputManager: VideoOutputManager
  private let eventCallback: EventCallback
  private var outputVideoSize: CGSize
  private let displayLayer = AVSampleBufferDisplayLayer()
  private let enqueueQueue = DispatchQueue(
    label: "com.alexmercerind.media_kit_video.pip.enqueue",
    qos: .userInteractive
  )
  private var pipController: AVPictureInPictureController?
  private var handle: Int64?
  private var isPlayingState = true
  private var startRequested = false
  private var firstFrameEnqueued = false
  private var startAttempts = 0
  private var didRestoreInterface = false
  private var contentDurationMs: Int64 = 0
  private var contentPositionMs: Int64 = 0
  private var pixelBufferPool: CVPixelBufferPool?
  private var pixelBufferPoolSize = CGSize.zero
  private var bgraStagingBuffer: CVPixelBuffer?
  private var bgraStagingBufferSize = CGSize.zero
  private var scaledBgraBuffer: CVPixelBuffer?
  #if DEBUG
    private var didLogPixelRange = false
  #endif

  init(
    hostView: NSView,
    outputManager: VideoOutputManager,
    videoSize: CGSize,
    eventCallback: @escaping EventCallback
  ) {
    self.hostView = hostView
    self.outputManager = outputManager
    self.eventCallback = eventCallback
    self.outputVideoSize = Self.aspectFitPixelSize(
      videoSize: videoSize,
      inside: hostView.bounds.size
    )
    super.init()

    hostView.wantsLayer = true
    displayLayer.videoGravity = .resizeAspect
    displayLayer.bounds = CGRect(origin: .zero, size: outputVideoSize)
    displayLayer.position = CGPoint(
      x: hostView.bounds.midX,
      y: hostView.bounds.midY
    )
    displayLayer.isOpaque = false
    displayLayer.backgroundColor = NSColor.clear.cgColor
    hostView.layer?.insertSublayer(displayLayer, at: 0)
  }

  private static func aspectFitPixelSize(
    videoSize: CGSize,
    inside boundsSize: CGSize
  ) -> CGSize {
    guard videoSize.width > 0, videoSize.height > 0,
      boundsSize.width > 0, boundsSize.height > 0
    else { return videoSize }

    let scale = min(
      1,
      boundsSize.width / videoSize.width,
      boundsSize.height / videoSize.height
    )
    return CGSize(
      width: max(2, floor(videoSize.width * scale / 2) * 2),
      height: max(2, floor(videoSize.height * scale / 2) * 2)
    )
  }

  deinit {
    teardown()
  }

  var isActive: Bool {
    pipController?.isPictureInPictureActive ?? false
  }

  func start(handle: Int64, startImmediately: Bool) {
    self.handle = handle
    let contentSource = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: displayLayer,
      playbackDelegate: self
    )
    let controller = AVPictureInPictureController(contentSource: contentSource)
    controller.delegate = self
    pipController = controller

    outputManager.setOnFrameRendered(handle: handle) { [weak self] pixelBuffer in
      self?.enqueue(pixelBuffer: pixelBuffer)
    }
    startRequested = startImmediately
    firstFrameEnqueued = false
    startAttempts = 0
  }

  func enter() {
    startRequested = true
    if firstFrameEnqueued {
      DispatchQueue.main.async { [weak self] in self?.attemptStart() }
    }
  }

  func stop() {
    if let controller = pipController, controller.isPictureInPictureActive {
      controller.stopPictureInPicture()
    }
    teardown()
  }

  func setMetadata(durationMs: Int64?, positionMs: Int64?, isPlaying: Bool?) {
    if let durationMs { contentDurationMs = durationMs }
    if let positionMs { contentPositionMs = positionMs }
    if let isPlaying { isPlayingState = isPlaying }
    pipController?.invalidatePlaybackState()
  }

  private func attemptStart() {
    guard let controller = pipController, !controller.isPictureInPictureActive else { return }
    if controller.isPictureInPicturePossible {
      controller.startPictureInPicture()
      return
    }
    startAttempts += 1
    if startAttempts >= 20 {
      eventCallback(["event": "failed", "reason": "pip_not_possible"])
      return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      self?.attemptStart()
    }
  }

  private func enqueue(pixelBuffer: CVPixelBuffer) {
    enqueueQueue.sync { [weak self] in
      guard let self, displayLayer.isReadyForMoreMediaData,
        let copiedPixelBuffer = copyPixelBuffer(pixelBuffer),
        let sampleBuffer = makeSampleBuffer(from: copiedPixelBuffer)
      else { return }
      displayLayer.enqueue(sampleBuffer)
      if !firstFrameEnqueued {
        firstFrameEnqueued = true
        if startRequested {
          DispatchQueue.main.async { [weak self] in self?.attemptStart() }
        }
      }
    }
  }

  private func copyPixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
    let width = CVPixelBufferGetWidth(source)
    let height = CVPixelBufferGetHeight(source)
    guard width.isMultiple(of: 2), height.isMultiple(of: 2) else { return nil }
    let sourceSize = CGSize(width: width, height: height)
    let outputWidth = Int(outputVideoSize.width)
    let outputHeight = Int(outputVideoSize.height)
    if pixelBufferPool == nil || pixelBufferPoolSize != outputVideoSize {
      let attributes: [CFString: Any] = [
        kCVPixelBufferWidthKey: outputWidth,
        kCVPixelBufferHeightKey: outputHeight,
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey: [:],
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      var pool: CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(
        kCFAllocatorDefault,
        nil,
        attributes as CFDictionary,
        &pool
      ) == kCVReturnSuccess else { return nil }
      pixelBufferPool = pool
      pixelBufferPoolSize = outputVideoSize
      scaledBgraBuffer = makeBgraStagingBuffer(
        width: outputWidth,
        height: outputHeight
      )
    }
    if bgraStagingBuffer == nil || bgraStagingBufferSize != sourceSize {
      bgraStagingBuffer = makeBgraStagingBuffer(width: width, height: height)
      bgraStagingBufferSize = sourceSize
    }

    guard let staging = bgraStagingBuffer else { return nil }

    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(staging, [])
    guard let sourceBase = CVPixelBufferGetBaseAddress(source),
      let stagingBase = CVPixelBufferGetBaseAddress(staging)
    else {
      CVPixelBufferUnlockBaseAddress(staging, [])
      CVPixelBufferUnlockBaseAddress(source, .readOnly)
      return nil
    }

    let sourceBytesPerRow = CVPixelBufferGetBytesPerRow(source)
    let stagingBytesPerRow = CVPixelBufferGetBytesPerRow(staging)
    let copiedBytesPerRow = min(sourceBytesPerRow, stagingBytesPerRow)
    let isBottomUp =
      CVBufferGetAttachment(
        source,
        "MediaKitVideoOpenGLReadbackIsBottomUp" as CFString,
        nil
      ) as? Bool == true
    for row in 0..<height {
      let sourceRow = isBottomUp ? height - row - 1 : row
      memcpy(
        stagingBase.advanced(by: row * stagingBytesPerRow),
        sourceBase.advanced(by: sourceRow * sourceBytesPerRow),
        copiedBytesPerRow
      )
    }
    #if DEBUG
      if !didLogPixelRange {
        logPixelRange(
          baseAddress: stagingBase,
          width: width,
          height: height,
          bytesPerRow: stagingBytesPerRow
        )
        didLogPixelRange = true
      }
    #endif

    CVPixelBufferUnlockBaseAddress(staging, [])
    CVPixelBufferUnlockBaseAddress(source, .readOnly)
    let conversionSource: CVPixelBuffer
    if sourceSize == outputVideoSize {
      conversionSource = staging
    } else {
      guard let scaledBgraBuffer,
        scaleBgra(
          staging,
          into: scaledBgraBuffer,
          width: outputWidth,
          height: outputHeight
        )
      else { return nil }
      conversionSource = scaledBgraBuffer
    }
    guard let destination = convertToNv12(
      conversionSource,
      width: outputWidth,
      height: outputHeight
    ) else { return nil }
    CVBufferPropagateAttachments(source, destination)
    CVBufferSetAttachment(
      destination,
      kCVImageBufferYCbCrMatrixKey,
      kCVImageBufferYCbCrMatrix_ITU_R_709_2,
      .shouldPropagate
    )
    CVBufferSetAttachment(
      destination,
      kCVImageBufferColorPrimariesKey,
      kCVImageBufferColorPrimaries_ITU_R_709_2,
      .shouldPropagate
    )
    CVBufferSetAttachment(
      destination,
      kCVImageBufferTransferFunctionKey,
      kCVImageBufferTransferFunction_ITU_R_709_2,
      .shouldPropagate
    )
    return destination
  }

  private func scaleBgra(
    _ source: CVPixelBuffer,
    into destination: CVPixelBuffer,
    width: Int,
    height: Int
  ) -> Bool {
    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(destination, [])
    defer {
      CVPixelBufferUnlockBaseAddress(destination, [])
      CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }
    guard let sourceBase = CVPixelBufferGetBaseAddress(source),
      let destinationBase = CVPixelBufferGetBaseAddress(destination)
    else { return false }

    var sourceBuffer = vImage_Buffer(
      data: sourceBase,
      height: vImagePixelCount(CVPixelBufferGetHeight(source)),
      width: vImagePixelCount(CVPixelBufferGetWidth(source)),
      rowBytes: CVPixelBufferGetBytesPerRow(source)
    )
    var destinationBuffer = vImage_Buffer(
      data: destinationBase,
      height: vImagePixelCount(height),
      width: vImagePixelCount(width),
      rowBytes: CVPixelBufferGetBytesPerRow(destination)
    )
    return vImageScale_ARGB8888(
      &sourceBuffer,
      &destinationBuffer,
      nil,
      vImage_Flags(kvImageHighQualityResampling)
    ) == kvImageNoError
  }

  private func makeBgraStagingBuffer(width: Int, height: Int) -> CVPixelBuffer? {
    var buffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
      kCVPixelBufferIOSurfacePropertiesKey: [:],
      kCVPixelBufferCGBitmapContextCompatibilityKey: true,
    ]
    guard CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      attributes as CFDictionary,
      &buffer
    ) == kCVReturnSuccess else { return nil }
    return buffer
  }

  private func convertToNv12(
    _ source: CVPixelBuffer,
    width: Int,
    height: Int
  ) -> CVPixelBuffer? {
    guard let pool = pixelBufferPool else { return nil }
    var destination: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(
      kCFAllocatorDefault,
      pool,
      &destination
    ) == kCVReturnSuccess, let destination else { return nil }

    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(destination, [])
    defer {
      CVPixelBufferUnlockBaseAddress(destination, [])
      CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }
    guard let sourceBase = CVPixelBufferGetBaseAddress(source),
      let yBase = CVPixelBufferGetBaseAddressOfPlane(destination, 0),
      let cbCrBase = CVPixelBufferGetBaseAddressOfPlane(destination, 1)
    else { return nil }

    var sourceBuffer = vImage_Buffer(
      data: sourceBase,
      height: vImagePixelCount(height),
      width: vImagePixelCount(width),
      rowBytes: CVPixelBufferGetBytesPerRow(source)
    )
    var yBuffer = vImage_Buffer(
      data: yBase,
      height: vImagePixelCount(height),
      width: vImagePixelCount(width),
      rowBytes: CVPixelBufferGetBytesPerRowOfPlane(destination, 0)
    )
    var cbCrBuffer = vImage_Buffer(
      data: cbCrBase,
      height: vImagePixelCount(height / 2),
      width: vImagePixelCount(width / 2),
      rowBytes: CVPixelBufferGetBytesPerRowOfPlane(destination, 1)
    )
    let permutation: [UInt8] = [3, 2, 1, 0]
    let result = permutation.withUnsafeBufferPointer { permutationPointer in
      withUnsafePointer(to: Self.argbToYpCbCr) { conversionPointer in
        vImageConvert_ARGB8888To420Yp8_CbCr8(
          &sourceBuffer,
          &yBuffer,
          &cbCrBuffer,
          conversionPointer,
          permutationPointer.baseAddress!,
          vImage_Flags(kvImageNoFlags)
        )
      }
    }
    return result == kvImageNoError ? destination : nil
  }

  #if DEBUG
    private func logPixelRange(
      baseAddress: UnsafeMutableRawPointer,
      width: Int,
      height: Int,
      bytesPerRow: Int
    ) {
      let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
      var minimum = [UInt8](repeating: 255, count: 4)
      var maximum = [UInt8](repeating: 0, count: 4)
      for row in stride(from: 0, to: height, by: max(1, height / 18)) {
        for column in stride(from: 0, to: width, by: max(1, width / 32)) {
          let offset = row * bytesPerRow + column * 4
          for channel in 0..<4 {
            minimum[channel] = min(minimum[channel], bytes[offset + channel])
            maximum[channel] = max(maximum[channel], bytes[offset + channel])
          }
        }
      }
      Self.logger.notice(
        "AVKit BGRA range min=\(minimum.description, privacy: .public) max=\(maximum.description, privacy: .public) size=\(width)x\(height)"
      )
    }
  #endif

  private func makeSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
    var formatDescription: CMVideoFormatDescription?
    guard CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      formatDescriptionOut: &formatDescription
    ) == noErr, let formatDescription else { return nil }

    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    guard CMSampleBufferCreateReadyWithImageBuffer(
      allocator: kCFAllocatorDefault,
      imageBuffer: pixelBuffer,
      formatDescription: formatDescription,
      sampleTiming: &timing,
      sampleBufferOut: &sampleBuffer
    ) == noErr, let sampleBuffer else { return nil }

    if let attachments = CMSampleBufferGetSampleAttachmentsArray(
      sampleBuffer,
      createIfNecessary: true
    ) as? [NSMutableDictionary], let first = attachments.first {
      first[kCMSampleAttachmentKey_DisplayImmediately as NSString] = kCFBooleanTrue
    }
    return sampleBuffer
  }

  private func teardown() {
    if let handle {
      outputManager.setOnFrameRendered(handle: handle, nil)
      self.handle = nil
    }
    pipController = nil
    pixelBufferPool = nil
    pixelBufferPoolSize = .zero
    bgraStagingBuffer = nil
    bgraStagingBufferSize = .zero
    scaledBgraBuffer = nil
    displayLayer.flushAndRemoveImage()
    displayLayer.removeFromSuperlayer()
  }
}

@available(macOS 12.0, *)
extension MediaKitPictureInPictureController: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    eventCallback(["event": "willStart"])
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    eventCallback(["event": "didStart"])
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    eventCallback(["event": "failed", "reason": error.localizedDescription])
  }

  func pictureInPictureControllerWillStopPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    didRestoreInterface = false
    eventCallback(["event": "willStop"])
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    eventCallback(["event": didRestoreInterface ? "didStop" : "closed"])
    didRestoreInterface = false
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    didRestoreInterface = true
    eventCallback(["event": "restore"])
    completionHandler(true)
  }
}

@available(macOS 12.0, *)
extension MediaKitPictureInPictureController: AVPictureInPictureSampleBufferPlaybackDelegate {
  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    isPlayingState = playing
    eventCallback(["event": "setPlaying", "playing": playing])
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ controller: AVPictureInPictureController
  ) -> CMTimeRange {
    guard contentDurationMs > 0 else {
      return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    let position = CMTime(seconds: Double(contentPositionMs) / 1000, preferredTimescale: 1000)
    return CMTimeRange(
      start: CMTimeSubtract(now, position),
      duration: CMTime(value: contentDurationMs, timescale: 1000)
    )
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ controller: AVPictureInPictureController
  ) -> Bool {
    !isPlayingState
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {
    let size = CGSize(
      width: max(2, Int(newRenderSize.width) / 2 * 2),
      height: max(2, Int(newRenderSize.height) / 2 * 2)
    )
    enqueueQueue.async { [weak self] in
      guard let self, outputVideoSize != size else { return }
      outputVideoSize = size
      pixelBufferPool = nil
      pixelBufferPoolSize = .zero
      scaledBgraBuffer = nil
      Self.logger.notice(
        "Adapting PiP frames to render size \(Int(size.width))x\(Int(size.height))"
      )
    }
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    eventCallback(["event": "skipByInterval", "seconds": CMTimeGetSeconds(skipInterval)])
    completionHandler()
  }
}