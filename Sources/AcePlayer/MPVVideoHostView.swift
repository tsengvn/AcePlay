import AppKit
import Foundation
import Libmpv
import OpenGL
import OpenGL.GL3
import QuartzCore
import os

internal struct SendableOpaquePointer: @unchecked Sendable, Equatable {
    let rawValue: OpaquePointer

    init(_ rawValue: OpaquePointer) {
        self.rawValue = rawValue
    }
}

internal struct SendableRawPointer: @unchecked Sendable {
    let rawValue: UnsafeMutableRawPointer

    init(_ rawValue: UnsafeMutableRawPointer) {
        self.rawValue = rawValue
    }
}

private struct SendableCGLContext: @unchecked Sendable {
    let rawValue: CGLContextObj

    init(_ rawValue: CGLContextObj) {
        self.rawValue = rawValue
    }
}

private final class RenderCallbackBox: @unchecked Sendable {
    weak var layer: MPVOpenGLLayer?

    init(layer: MPVOpenGLLayer) {
        self.layer = layer
    }
}

private let mpvRenderUpdateCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in
    guard let ctx else { return }
    let box = Unmanaged<RenderCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    box.layer?.scheduleRenderUpdate()
}

internal final class MPVOpenGLLayer: CAOpenGLLayer, @unchecked Sendable {
    private struct State: Sendable {
        var renderContext: SendableOpaquePointer?
        var callbackBoxPtr: SendableRawPointer?
        var isUpdateScheduled: Bool = false
        var inLiveResize: Bool = false
        var didDrawFrame: Bool = false
        var isTornDown: Bool = false
    }

    internal let renderQueue = DispatchQueue(label: "com.aceplay.mpv.render", qos: .userInteractive)

    private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
    private let ownsCGLResources: Bool
    private var cglPixelFormat: CGLPixelFormatObj?
    private var cglContext: CGLContextObj?

    override init() {
        self.ownsCGLResources = true
        super.init()
        self.isAsynchronous = false
        self.needsDisplayOnBoundsChange = true
        self.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        self.backgroundColor = NSColor.black.cgColor
        self.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        setupCGLContext()
    }

    override init(layer: Any) {
        self.ownsCGLResources = false
        super.init(layer: layer)
        if let other = layer as? MPVOpenGLLayer {
            if let pf = other.cglPixelFormat {
                self.cglPixelFormat = CGLRetainPixelFormat(pf)
            }
            if let ctx = other.cglContext {
                self.cglContext = CGLRetainContext(ctx)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    deinit {
        if let ctx = cglContext {
            CGLReleaseContext(ctx)
            cglContext = nil
        }
        if let pf = cglPixelFormat {
            CGLReleasePixelFormat(pf)
            cglPixelFormat = nil
        }
    }

    private func setupCGLContext() {
        let preferredAttributes: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFADoubleBuffer,
            kCGLPFAAllowOfflineRenderers,
            kCGLPFAColorSize, CGLPixelFormatAttribute(24),
            CGLPixelFormatAttribute(0),
        ]

        let fallbackAttributes: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFADoubleBuffer,
            kCGLPFAAllowOfflineRenderers,
            kCGLPFAColorSize, CGLPixelFormatAttribute(24),
            CGLPixelFormatAttribute(0),
        ]

        var pixelFormat: CGLPixelFormatObj?
        var numVirtualScreens: GLint = 0

        var error = preferredAttributes.withUnsafeBufferPointer { buffer in
            CGLChoosePixelFormat(buffer.baseAddress!, &pixelFormat, &numVirtualScreens)
        }
        if error != kCGLNoError || pixelFormat == nil {
            error = fallbackAttributes.withUnsafeBufferPointer { buffer in
                CGLChoosePixelFormat(buffer.baseAddress!, &pixelFormat, &numVirtualScreens)
            }
        }

        guard error == kCGLNoError, let pf = pixelFormat else {
            return
        }

        var context: CGLContextObj?
        let ctxError = CGLCreateContext(pf, nil, &context)
        guard ctxError == kCGLNoError, let ctx = context else {
            CGLReleasePixelFormat(pf)
            return
        }

        var swapInterval: GLint = 1
        CGLSetParameter(ctx, kCGLCPSwapInterval, &swapInterval)

        self.cglPixelFormat = pf
        self.cglContext = ctx
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        if let pf = cglPixelFormat {
            return CGLRetainPixelFormat(pf)
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        if let ctx = cglContext {
            return CGLRetainContext(ctx)
        }
        return super.copyCGLContext(forPixelFormat: pf)
    }

    override func canDraw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) -> Bool {
        let isTornDown = stateLock.withLock { $0.isTornDown }
        return !isTornDown
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        CGLLockContext(ctx)
        defer { CGLUnlockContext(ctx) }
        CGLSetCurrentContext(ctx)

        let renderCtx: OpaquePointer? = stateLock.withLock { state -> SendableOpaquePointer? in
            guard !state.isTornDown else { return nil }
            return state.renderContext
        }?.rawValue

        guard let renderCtx else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
            return
        }

        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)

        var viewport: [GLint] = [0, 0, 0, 0]
        glGetIntegerv(GLenum(GL_VIEWPORT), &viewport)

        let width = viewport[2]
        let height = viewport[3]
        guard width > 0, height > 0 else {
            super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
            return
        }

        var openglFBO = mpv_opengl_fbo(
            fbo: fbo,
            w: width,
            h: height,
            internal_format: GLint(GL_RGBA8)
        )
        var flipY: CInt = 1

        withUnsafeMutablePointer(to: &openglFBO) { fboPtr in
            withUnsafeMutablePointer(to: &flipY) { flipYPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: flipYPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                mpv_render_context_render(renderCtx, &params)
            }
        }

        super.draw(inCGLContext: ctx, pixelFormat: pf, forLayerTime: t, displayTime: ts)
        mpv_render_context_report_swap(renderCtx)

        stateLock.withLock { state in
            state.didDrawFrame = true
        }
    }

    internal func setLiveResize(_ inLiveResize: Bool) {
        stateLock.withLock { state in
            state.inLiveResize = inLiveResize
        }
    }

    /// Creates and attaches an OpenGL `mpv_render_context` using this layer's CGL context.
    internal func attachMPV(_ mpvHandle: OpaquePointer) -> Int32 {
        guard let ctx = cglContext else {
            return Int32(MPV_ERROR_VO_INIT_FAILED.rawValue)
        }

        CGLLockContext(ctx)
        defer { CGLUnlockContext(ctx) }
        CGLSetCurrentContext(ctx)

        let getProcAddress: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? = { _, name in
            guard let name else { return nil }
            guard let symbolName = CFStringCreateWithCString(
                kCFAllocatorDefault,
                name,
                CFStringBuiltInEncodings.ASCII.rawValue
            ) else {
                return nil
            }
            guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString) else {
                return nil
            }
            return CFBundleGetFunctionPointerForName(bundle, symbolName)
        }

        var initParams = mpv_opengl_init_params(
            get_proc_address: getProcAddress,
            get_proc_address_ctx: nil
        )
        var advancedControl: CInt = 1
        var renderContext: OpaquePointer?

        let rc: Int32 = MPV_RENDER_API_TYPE_OPENGL.withCString { apiTypePtr in
            withUnsafeMutablePointer(to: &initParams) { initParamsPtr in
                withUnsafeMutablePointer(to: &advancedControl) { advPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_API_TYPE,
                            data: UnsafeMutableRawPointer(mutating: apiTypePtr)
                        ),
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,
                            data: initParamsPtr
                        ),
                        mpv_render_param(
                            type: MPV_RENDER_PARAM_ADVANCED_CONTROL,
                            data: advPtr
                        ),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                    ]
                    return mpv_render_context_create(&renderContext, mpvHandle, &params)
                }
            }
        }

        guard rc >= 0, let renderContext else {
            return rc
        }

        let callbackBox = RenderCallbackBox(layer: self)
        let retainedPtr = Unmanaged.passRetained(callbackBox).toOpaque()
        let sendableRenderCtx = SendableOpaquePointer(renderContext)
        let sendableCallbackPtr = SendableRawPointer(retainedPtr)

        stateLock.withLock { state in
            state.renderContext = sendableRenderCtx
            state.callbackBoxPtr = sendableCallbackPtr
            state.isTornDown = false
        }

        mpv_render_context_set_update_callback(renderContext, mpvRenderUpdateCallback, retainedPtr)
        return rc
    }

    /// Invoked from mpv's update callback on an arbitrary mpv thread. Never calls mpv APIs or main.sync.
    internal func scheduleRenderUpdate() {
        let shouldEnqueue = stateLock.withLock { state -> Bool in
            guard !state.isTornDown, state.renderContext != nil, !state.isUpdateScheduled else {
                return false
            }
            state.isUpdateScheduled = true
            return true
        }
        guard shouldEnqueue else { return }

        renderQueue.async { [weak self] in
            self?.processRenderUpdate()
        }
    }

    private func processRenderUpdate() {
        let (renderCtxBox, inLiveResize) = stateLock.withLock { state -> (SendableOpaquePointer?, Bool) in
            state.isUpdateScheduled = false
            guard !state.isTornDown else { return (nil, false) }
            return (state.renderContext, state.inLiveResize)
        }
        guard let renderCtx = renderCtxBox?.rawValue, let ctx = cglContext else { return }

        CGLLockContext(ctx)
        CGLSetCurrentContext(ctx)
        let flags = mpv_render_context_update(renderCtx)
        CGLUnlockContext(ctx)

        guard (flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue)) != 0 else {
            return
        }

        stateLock.withLock { state in
            state.didDrawFrame = false
        }

        if inLiveResize {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let stillActive = self.stateLock.withLock { !$0.isTornDown }
                guard stillActive else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.display()
                CATransaction.commit()
            }
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.display()
        CATransaction.commit()

        let didDraw = stateLock.withLock { $0.didDrawFrame }
        if !didDraw {
            skipFrameRender(renderCtx: renderCtx, cglContext: ctx)
        }
    }

    private func skipFrameRender(renderCtx: OpaquePointer, cglContext ctx: CGLContextObj) {
        CGLLockContext(ctx)
        defer { CGLUnlockContext(ctx) }
        CGLSetCurrentContext(ctx)

        let target = SendableOpaquePointer(renderCtx)
        let stillValid = stateLock.withLock { !$0.isTornDown && $0.renderContext == target }
        guard stillValid else { return }

        var skip: CInt = 1
        var blockForTargetTime: CInt = 0
        withUnsafeMutablePointer(to: &skip) { skipPtr in
            withUnsafeMutablePointer(to: &blockForTargetTime) { blockPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: skipPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, data: blockPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                mpv_render_context_render(renderCtx, &params)
            }
        }
        mpv_render_context_report_swap(renderCtx)
    }

    /// Disables the update callback immediately and frees the `mpv_render_context` safely on `renderQueue`
    /// under `CGLLockContext` + `CGLSetCurrentContext`.
    internal func detachAndFreeRenderContext(timeoutSeconds: Double) {
        let (renderCtxBox, callbackPtrBox) = stateLock.withLock { state -> (SendableOpaquePointer?, SendableRawPointer?) in
            state.isTornDown = true
            let ctx = state.renderContext
            let cb = state.callbackBoxPtr
            state.renderContext = nil
            state.callbackBoxPtr = nil
            return (ctx, cb)
        }

        guard let renderCtxBox else {
            if let callbackPtrBox {
                Unmanaged<RenderCallbackBox>.fromOpaque(callbackPtrBox.rawValue).release()
            }
            return
        }

        // Step 1: Unregister update callback before freeing so mpv won't invoke it again.
        mpv_render_context_set_update_callback(renderCtxBox.rawValue, nil, nil)

        // Step 2: Free render context on renderQueue with CGLContext locked and current.
        let semaphore = DispatchSemaphore(value: 0)
        let cglCtxBox = self.cglContext.map(SendableCGLContext.init)

        renderQueue.async {
            if let cglCtx = cglCtxBox?.rawValue {
                CGLLockContext(cglCtx)
                CGLSetCurrentContext(cglCtx)
                mpv_render_context_free(renderCtxBox.rawValue)
                CGLUnlockContext(cglCtx)
            } else {
                mpv_render_context_free(renderCtxBox.rawValue)
            }

            if let callbackPtrBox {
                Unmanaged<RenderCallbackBox>.fromOpaque(callbackPtrBox.rawValue).release()
            }
            semaphore.signal()
        }

        let deadline = DispatchTime.now() + max(0.1, timeoutSeconds)
        _ = semaphore.wait(timeout: deadline)
    }
}

public final class MPVVideoHostView: NSView, NSViewLayerContentScaleDelegate {
    internal nonisolated let openGLLayer: MPVOpenGLLayer
    private var maxRenderPixelHeight: CGFloat?

    public override init(frame frameRect: NSRect) {
        let glLayer = MPVOpenGLLayer()
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        glLayer.contentsScale = scale
        self.openGLLayer = glLayer
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .duringViewResize
        self.autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    public override func makeBackingLayer() -> CALayer {
        openGLLayer
    }

    @MainActor
    public func setMaxRenderPixelHeight(_ height: CGFloat?) {
        let sanitized = height.flatMap { $0 > 0 ? $0 : nil }
        guard maxRenderPixelHeight != sanitized else { return }
        maxRenderPixelHeight = sanitized
        syncBackingScale()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncBackingScale()
    }

    public override func layout() {
        super.layout()
        syncBackingScale()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScale()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScale()
    }

    /// Prevent AppKit from resetting a capped contentsScale when moving across displays.
    public nonisolated func layer(
        _ layer: CALayer,
        shouldInheritContentsScale newScale: CGFloat,
        from window: NSWindow
    ) -> Bool {
        MainActor.assumeIsolated {
            syncBackingScale(nativeScaleOverride: newScale)
            return maxRenderPixelHeight == nil
        }
    }

    private func syncBackingScale(nativeScaleOverride: CGFloat? = nil) {
        let nativeScale = nativeScaleOverride ?? window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let targetScale: CGFloat
        if let maxH = maxRenderPixelHeight {
            let fittedHeight = min(bounds.height, bounds.width * 9.0 / 16.0)
            guard fittedHeight > 0 else { return }
            targetScale = min(nativeScale, max(0.25, maxH / fittedHeight))
        } else {
            targetScale = nativeScale
        }

        if abs(openGLLayer.contentsScale - targetScale) > 0.001 {
            openGLLayer.contentsScale = targetScale
            openGLLayer.setNeedsDisplay()
        }
    }

    public override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        openGLLayer.setLiveResize(true)
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        openGLLayer.setLiveResize(false)
        openGLLayer.scheduleRenderUpdate()
    }
}
