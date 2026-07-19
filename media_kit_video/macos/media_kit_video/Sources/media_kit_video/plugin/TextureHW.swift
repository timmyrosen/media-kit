import FlutterMacOS
import OpenGL.GL
import OpenGL.GL3

#if SWIFT_PACKAGE
  import Mpv
#endif

public class TextureHW: NSObject, FlutterTexture, ResizableTextureProtocol {
  public typealias UpdateCallback = () -> Void

  private let handle: OpaquePointer
  private let updateCallback: UpdateCallback
  private let pixelFormat: CGLPixelFormatObj
  private let context: CGLContextObj
  private let textureCache: CVOpenGLTextureCache
  private var renderContext: OpaquePointer?
  private var textureContexts = SwappableObjectManager<TextureGLContext>(
    objects: [],
    skipCheckArgs: true
  )
  private var pipPixelBuffer: CVPixelBuffer?
  #if DEBUG
    private var didLogPipPixelRange = false
  #endif

  public var onFrameRendered: ((CVPixelBuffer) -> Void)?

  init(
    handle: OpaquePointer,
    updateCallback: @escaping UpdateCallback
  ) {
    self.handle = handle
    self.updateCallback = updateCallback
    self.pixelFormat = OpenGLHelpers.createPixelFormat()
    self.context = OpenGLHelpers.createContext(pixelFormat)
    self.textureCache = OpenGLHelpers.createTextureCache(context, pixelFormat)

    super.init()

    self.initMPV()
  }

  deinit {
    disposePixelBuffer()
    disposeMPV()
    OpenGLHelpers.deleteTextureCache(textureCache)
    OpenGLHelpers.deletePixelFormat(pixelFormat)

    // Deleting the context may cause potential RAM or VRAM memory leaks, as it
    // is used in the `deinit` method of the `TextureGLContext`.
    // Potential fix: use a counter, and delete it only when the counter reaches
    // zero
    OpenGLHelpers.deleteContext(context)
  }

  public func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    let textureContext = textureContexts.current
    if textureContext == nil {
      return nil
    }

    return Unmanaged.passRetained(textureContext!.pixelBuffer)
  }

  private func initMPV() {
    CGLSetCurrentContext(context)
    defer {
      OpenGLHelpers.checkError("initMPV")
      CGLSetCurrentContext(nil)
    }

    let api = UnsafeMutableRawPointer(
      mutating: (MPV_RENDER_API_TYPE_OPENGL as NSString).utf8String
    )
    var procAddress = mpv_opengl_init_params(
      get_proc_address: {
        (ctx, name) in
        return TextureHW.getProcAddress(ctx, name)
      },
      get_proc_address_ctx: nil
    )

    var params: [mpv_render_param] = withUnsafeMutableBytes(of: &procAddress) {
      procAddress in
      return [
        mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: api),
        mpv_render_param(
          type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,
          data: procAddress.baseAddress.map {
            UnsafeMutableRawPointer($0)
          }
        ),
        mpv_render_param(),
      ]
    }

    MPVHelpers.checkError(
      mpv_render_context_create(&renderContext, handle, &params)
    )

    mpv_render_context_set_update_callback(
      renderContext,
      { (ctx) in
        let that = unsafeBitCast(ctx, to: TextureHW.self)
        DispatchQueue.main.async {
          that.updateCallback()
        }
      },
      UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
    )
  }

  private func disposeMPV() {
    CGLSetCurrentContext(context)
    defer {
      OpenGLHelpers.checkError("disposeMPV")
      CGLSetCurrentContext(nil)
    }

    mpv_render_context_set_update_callback(renderContext, nil, nil)
    mpv_render_context_free(renderContext)
  }

  public func resize(_ size: CGSize) {
    if size.width == 0 || size.height == 0 {
      return
    }

    NSLog("TextureGL: resize: \(size.width)x\(size.height)")
    createPixelBuffer(size)
  }

  private func createPixelBuffer(_ size: CGSize) {
    disposePixelBuffer()
    pipPixelBuffer = OpenGLHelpers.createPixelBuffer(size)

    textureContexts.reinit(
      objects: [
        TextureGLContext(
          context: context,
          textureCache: textureCache,
          size: size
        ),
        TextureGLContext(
          context: context,
          textureCache: textureCache,
          size: size
        ),
        TextureGLContext(
          context: context,
          textureCache: textureCache,
          size: size
        ),
      ],
      skipCheckArgs: true
    )
  }

  private func disposePixelBuffer() {
    textureContexts.reinit(objects: [], skipCheckArgs: true)
    pipPixelBuffer = nil
  }

  public func render(_ size: CGSize) {
    let textureContext = textureContexts.nextAvailable()
    if textureContext == nil {
      return
    }

    CGLSetCurrentContext(context)
    defer {
      OpenGLHelpers.checkError("render")
      CGLSetCurrentContext(nil)
    }

    glBindFramebuffer(GLenum(GL_FRAMEBUFFER), textureContext!.frameBuffer)
    defer {
      glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
    }

    var fbo = mpv_opengl_fbo(
      fbo: Int32(textureContext!.frameBuffer),
      w: Int32(size.width),
      h: Int32(size.height),
      internal_format: 0
    )
    let fboPtr = withUnsafeMutablePointer(to: &fbo) { $0 }

    var params: [mpv_render_param] = [
      mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
      mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
    ]
    mpv_render_context_render(renderContext, &params)

    glFlush()

    if let onFrameRendered, let pipPixelBuffer {
      glBindFramebuffer(
        GLenum(GL_READ_FRAMEBUFFER),
        textureContext!.frameBuffer
      )
      glReadBuffer(GLenum(GL_COLOR_ATTACHMENT0))
      CVPixelBufferLockBaseAddress(pipPixelBuffer, [])
      if let baseAddress = CVPixelBufferGetBaseAddress(pipPixelBuffer) {
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pipPixelBuffer)
        glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 4)
        glPixelStorei(
          GLenum(GL_PACK_ROW_LENGTH),
          GLint(bytesPerRow / MemoryLayout<UInt32>.size)
        )
        glReadPixels(
          0,
          0,
          GLsizei(size.width),
          GLsizei(size.height),
          GLenum(GL_BGRA),
          GLenum(GL_UNSIGNED_INT_8_8_8_8_REV),
          baseAddress
        )
        glPixelStorei(GLenum(GL_PACK_ROW_LENGTH), 0)
        #if DEBUG
          if !didLogPipPixelRange {
            logPipPixelRange(
              baseAddress: baseAddress,
              width: Int(size.width),
              height: Int(size.height),
              bytesPerRow: bytesPerRow
            )
            didLogPipPixelRange = true
          }
        #endif
      }
      CVPixelBufferUnlockBaseAddress(pipPixelBuffer, [])
      CVBufferSetAttachment(
        pipPixelBuffer,
        "MediaKitVideoOpenGLReadbackIsBottomUp" as CFString,
        kCFBooleanTrue,
        .shouldNotPropagate
      )
      onFrameRendered(pipPixelBuffer)
    }

    textureContexts.pushAsReady(textureContext!)
  }

  #if DEBUG
    private func logPipPixelRange(
      baseAddress: UnsafeMutableRawPointer,
      width: Int,
      height: Int,
      bytesPerRow: Int
    ) {
      let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
      var minimum = [UInt8](repeating: 255, count: 4)
      var maximum = [UInt8](repeating: 0, count: 4)
      let horizontalStep = max(1, width / 32)
      let verticalStep = max(1, height / 18)
      for row in stride(from: 0, to: height, by: verticalStep) {
        for column in stride(from: 0, to: width, by: horizontalStep) {
          let offset = row * bytesPerRow + column * 4
          for channel in 0..<4 {
            minimum[channel] = min(minimum[channel], bytes[offset + channel])
            maximum[channel] = max(maximum[channel], bytes[offset + channel])
          }
        }
      }
      NSLog(
        "MediaKitPiP: framebuffer BGRA range min=%@ max=%@ size=%dx%d",
        minimum.description,
        maximum.description,
        width,
        height
      )
    }
  #endif

  static private func getProcAddress(
    _ ctx: UnsafeMutableRawPointer?,
    _ name: UnsafePointer<Int8>?
  ) -> UnsafeMutableRawPointer? {
    let symbol: CFString = CFStringCreateWithCString(
      kCFAllocatorDefault,
      name,
      kCFStringEncodingASCII
    )
    let indentifier = CFBundleGetBundleWithIdentifier(
      "com.apple.opengl" as CFString
    )
    let addr = CFBundleGetFunctionPointerForName(indentifier, symbol)

    if addr == nil {
      NSLog("Cannot get OpenGL function pointer!")
    }
    return addr
  }
}
