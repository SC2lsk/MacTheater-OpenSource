// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 宿主提供的 AppKit GPU 视频面；不拥有 mpv client handle。
import AppKit
import CMpv
import ContractKit
import CoreVideo
import Darwin
import Dispatch
import OpenGL.GL3
import os

/// 供宿主挂入影片页的原生视图。此视图不创建窗口、不读片源、不执行播放命令。
/// Sendable 只允许保留引用跨域；所有视图及渲染访问必须在 MainActor。
@MainActor public final class CinemaVideoSurface: NSOpenGLView, @unchecked Sendable {
    private static let logger = Logger(subsystem: "MacTheater", category: "M07.CinemaVideoSurface")

    struct RenderDiagnostics {
        var activeContexts = 0
        var contextsCreated: UInt64 = 0
        var contextsFreed: UInt64 = 0
        var successfulDraws: UInt64 = 0
        var frameWakes: UInt64 = 0
        var nonFrameWakes: UInt64 = 0
        var backingWidth = 0
        var backingHeight = 0
        var lastRenderError: Int32?
        var generation: UInt64 = 0
        var videoAllowed = false
    }

    private struct Binding {
        let handle: MpvRenderHandle
        let context: OpaquePointer
        let gl: NSOpenGLContext
        let relay: CinemaRenderRelay
        let recorder: CinemaFrameRecorder
        let onError: @Sendable (Int32) -> Void
    }

    // Deferred swap reporting: report_swap must land on a real display refresh, not at
    // flushBuffer return. The display link consumes the pending report each refresh;
    // draw() falls back to an immediate report when the link has not run yet. Protected
    // by reportLock; the context is freed only after the pending report is settled.
    nonisolated(unsafe) private var reportLock = os_unfair_lock()
    nonisolated(unsafe) private var pendingReportContext: OpaquePointer?
    nonisolated(unsafe) private var displayLink: CVDisplayLink?

    private var binding: Binding?
    private(set) var renderDiagnostics = RenderDiagnostics()
    /// 屏幕/合盖拓扑变化会异步重配 WindowServer。保留观察者并在短延迟后再次刷新
    /// drawable 与 CVDisplayLink，避免开盖后视频面仍绑定旧显示或旧 backing 尺寸。
    nonisolated(unsafe) private var screenObservers: [any NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [any NSObjectProtocol] = []
    private var displayRecovery: Task<Void, Never>?
    private var lastDrawableSize = CGSize.zero

    /// 创建尚未绑定播放器的视图。宿主应先将其挂到窗口并完成非零布局。
    public static func make() throws -> CinemaVideoSurface {
        let attributes: [NSOpenGLPixelFormatAttribute] = [
            UInt32(NSOpenGLPFAOpenGLProfile), UInt32(NSOpenGLProfileVersion3_2Core),
            UInt32(NSOpenGLPFAAccelerated), UInt32(NSOpenGLPFADoubleBuffer),
            UInt32(NSOpenGLPFAColorSize), 24, UInt32(NSOpenGLPFAAlphaSize), 8, 0,
        ]
        guard let format = NSOpenGLPixelFormat(attributes: attributes),
              let view = CinemaVideoSurface(frame: .zero, pixelFormat: format) else {
            throw renderUnavailable("无法创建 AppKit OpenGL 视频面")
        }
        view.wantsBestResolutionOpenGLSurface = true
        view.autoresizingMask = [.width, .height]
        return view
    }

    // 所有权：caller 先以 vo=libmpv（无 wid）初始化，再 bind，成功后才能 load。
    // caller 须保留 view 和 handle，先 unbind（含失败、换片和退出），再销毁 handle/卸载视图。
    // 只做 render API 调用，不在主线程执行客户端属性、命令或事件等待。
    func bind(_ handle: MpvRenderHandle, onError: @escaping @Sendable (Int32) -> Void = { _ in }) throws {
        if let binding {
            guard binding.handle == handle else { throw Self.renderUnavailable("视频面已绑定另一播放会话") }
            return
        }
        guard window != nil, backingSize() != nil, let gl = openGLContext else {
            throw Self.renderUnavailable("视频面尚未挂窗或布局尺寸为零")
        }

        let previous = NSOpenGLContext.current
        gl.makeCurrentContext()
        // A video surface must always present on vsync boundaries; tearing otherwise.
        var vsync: GLint = 1
        gl.setValues(&vsync, for: .swapInterval)
        defer { Self.restore(previous) }

        var loader = mpv_opengl_init_params(get_proc_address: { _, name in
            guard let name else { return nil }
            return dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) // Darwin RTLD_DEFAULT
        }, get_proc_address_ctx: nil)
        var context: OpaquePointer?
        let result = "opengl".withCString { api in
            withUnsafeMutablePointer(to: &loader) { pointer in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: UnsafeMutableRawPointer(pointer)),
                    mpv_render_param(),
                ]
                return mpv_render_context_create(&context, handle.pointer, &params)
            }
        }
        guard result >= 0, let context else {
            throw Self.renderUnavailable("mpv_render_context_create: \(result)")
        }

        renderDiagnostics.generation &+= 1
        renderDiagnostics.activeContexts = 1
        renderDiagnostics.contextsCreated &+= 1
        renderDiagnostics.lastRenderError = nil
        renderDiagnostics.videoAllowed = false
        let generation = renderDiagnostics.generation
        let source = DispatchSource.makeUserDataOrSource(queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.renderDiagnostics.generation == generation,
                      let binding = self.binding else { return }
                // Wakeups can coalesce, and not every wake represents a frame. Only
                // frame wakes ask AppKit for a new draw; expose/resize still repaint.
                let previous = NSOpenGLContext.current
                binding.gl.makeCurrentContext()
                let flags = mpv_render_context_update(binding.context)
                Self.restore(previous)
                guard flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 else {
                    self.renderDiagnostics.nonFrameWakes &+= 1; return
                }
                self.renderDiagnostics.frameWakes &+= 1
                self.needsDisplay = true
            }
        }
        let relay = CinemaRenderRelay(source)
        binding = Binding(handle: handle, context: context, gl: gl, relay: relay, recorder: CinemaFrameRecorder(), onError: onError)
        source.resume()
        mpv_render_context_set_update_callback(context, cinemaRenderWake, Unmanaged.passUnretained(relay).toOpaque())
        startDisplayLink(for: window)
        needsDisplay = true
    }

    // The render API requires report_swap on a real presentation boundary. Run the link
    // on the movie window's display; a missing window/screen degrades to immediate reports.
    private func startDisplayLink(for host: NSWindow?) {
        guard displayLink == nil else { return }
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithActiveCGDisplays(&link) == kCVReturnSuccess, let link else { return }
        let opaque = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, { _, _, _, _, _, context in
            guard let context else { return kCVReturnSuccess }
            Unmanaged<CinemaVideoSurface>.fromOpaque(context).takeUnretainedValue().presentPendingSwap()
            return kCVReturnSuccess
        }, opaque)
        if let id = Self.displayID(of: host) { CVDisplayLinkSetCurrentCGDisplay(link, id) }
        guard CVDisplayLinkStart(link) == kCVReturnSuccess else { return }
        displayLink = link
    }

    private static func displayID(of window: NSWindow?) -> UInt32? {
        guard let screen = window?.screen else { return nil }
        return (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Runs on the display link's refresh thread; the lock also serializes context free.
    nonisolated private func presentPendingSwap() {
        os_unfair_lock_lock(&reportLock)
        let owed = pendingReportContext
        pendingReportContext = nil
        if owed != nil { mpv_render_context_report_swap(owed) }
        os_unfair_lock_unlock(&reportLock)
    }

    /// Owe this frame's swap report to the next refresh; settle the previous one now if
    /// the link has not fired yet (report_swap must stay one per rendered frame, in order).
    private func deferReportedSwap(for context: OpaquePointer) {
        os_unfair_lock_lock(&reportLock)
        let owed = pendingReportContext
        pendingReportContext = context
        os_unfair_lock_unlock(&reportLock)
        if owed != nil { mpv_render_context_report_swap(owed) }
    }

    // 只有控制 actor 确认本会话的硬解后，才允许将真实帧写到 drawable。
    func allowVideo(_ handle: MpvRenderHandle) {
        guard binding?.handle == handle, renderDiagnostics.lastRenderError == nil else { return }
        renderDiagnostics.videoAllowed = true
        needsDisplay = true
    }

    // 旧句柄及重复释放为空操作，否则同步释放；不销毁 client handle。
    func recordSourceTiming(_ handle: MpvRenderHandle, nas: Bool, cache: Int64?, stalled: Bool, outputDrops: Int?, decoderDrops: Int?, hz: Double?) {
        guard let binding, binding.handle == handle else { return }
        binding.recorder.latestSourceSnapshot = .init(mountSource:nas, cacheAheadMs:cache, pausedForCache:stalled, outputDrops:outputDrops, decoderDrops:decoderDrops, displayHz:hz, backingWidth:renderDiagnostics.backingWidth, backingHeight:renderDiagnostics.backingHeight)
    }

    func unbind(_ handle: MpvRenderHandle) {
        guard let binding, binding.handle == handle else { return }
        renderDiagnostics.generation &+= 1
        self.binding = nil
        binding.recorder.flush()
        renderDiagnostics.videoAllowed = false
        stopDisplayLinkAndSettleReports()
        // 保持 relay 存活，直至回调注销和 context 释放均返回。
        withExtendedLifetime(binding.relay) {
            let previous = NSOpenGLContext.current
            binding.gl.makeCurrentContext()
            defer { Self.restore(previous) }
            mpv_render_context_set_update_callback(binding.context, nil, nil)
            binding.relay.source.cancel()
            mpv_render_context_free(binding.context)
        }
        renderDiagnostics.activeContexts = 0
        renderDiagnostics.contextsFreed &+= 1
        needsDisplay = true
    }

    // Stop the refresh callback first so no report can race the context free below,
    // then settle the last owed swap report while the context is still valid.
    private func stopDisplayLinkAndSettleReports() {
        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
        os_unfair_lock_lock(&reportLock)
        let owed = pendingReportContext
        pendingReportContext = nil
        if owed != nil { mpv_render_context_report_swap(owed) }
        os_unfair_lock_unlock(&reportLock)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installScreenObservers()
        refreshDrawableBinding()
    }

    public override func reshape() {
        super.reshape()
        openGLContext?.update()
        needsDisplay = true
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // layer-backed 的 NSOpenGLView 不会自动把 surface 的 contentsScale 提到 Retina 值。
        layer?.contentsScale = window?.backingScaleFactor ?? 1
        // 同步只更新 drawable；display link 的重绑交给去抖任务，避免在 AppKit 的
        // live-resize/backing 通知栈里同步 stop/start 造成重入。
        openGLContext?.update()
        scheduleDisplayRecovery()
    }

    private func installScreenObservers() {
        let center = NotificationCenter.default
        for observer in screenObservers { center.removeObserver(observer) }
        screenObservers = []
        guard let window else { return }
        screenObservers.append(center.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleDisplayRecovery() }
            })
        screenObservers.append(center.addObserver(
            forName: NSWindow.didChangeBackingPropertiesNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleDisplayRecovery() }
            })
        screenObservers.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleDisplayRecovery() }
            })
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { workspaceCenter.removeObserver(observer) }
        workspaceObservers = [workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleDisplayRecovery() }
            }]
    }

    private func scheduleDisplayRecovery() {
        displayRecovery?.cancel()
        displayRecovery = Task { @MainActor [weak self] in
            // 第一跳尽快恢复 drawable；第二跳覆盖系统异步完成模式/缩放切换的窗口。
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.refreshDrawableBinding()
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.refreshDrawableBinding()
        }
    }

    /// 重新绑定 AppKit drawable 与 CVDisplayLink。
    ///
    /// - Note: 只调用 `NSOpenGLContext.update()`，不会销毁 mpv render context，因此播放不会中断；
    ///   重启 display link 让回调继续落在当前屏幕的刷新节奏上。
    private func refreshDrawableBinding() {
        guard let window, let gl = openGLContext else { return }
        wantsBestResolutionOpenGLSurface = true
        layer?.contentsScale = window.backingScaleFactor
        gl.update()
        if let link = displayLink, let id = Self.displayID(of: window) {
            // Rebind only when the output actually changed or the link stopped. Unconditional
            // stop/start on every notification would drop a refresh and disturb mpv pacing.
            let current = CVDisplayLinkGetCurrentCGDisplay(link)
            if current != id || !CVDisplayLinkIsRunning(link) {
                CVDisplayLinkStop(link)
                let setResult = CVDisplayLinkSetCurrentCGDisplay(link, id)
                if setResult == kCVReturnSuccess {
                    let startResult = CVDisplayLinkStart(link)
                    if startResult != kCVReturnSuccess {
                        Self.logger.error("CVDisplayLinkStart failed after display change: \(startResult, privacy: .public)")
                    }
                } else {
                    Self.logger.error("CVDisplayLinkSetCurrentCGDisplay failed: \(setResult, privacy: .public)")
                }
            }
        }
        lastDrawableSize = .zero
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard window != nil, let size = backingSize(), let gl = binding?.gl ?? openGLContext else { return }
        let previous = NSOpenGLContext.current
        gl.makeCurrentContext()
        defer { Self.restore(previous) }
        renderDiagnostics.backingWidth = Int(size.width)
        renderDiagnostics.backingHeight = Int(size.height)
        // A display-mode/backing-scale change can arrive between two draws. Updating here
        // is the last line of defense against a stale drawable (garbled or scrambled video).
        let drawable = CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
        if drawable != lastDrawableSize {
            gl.update()
            lastDrawableSize = drawable
        }

        guard let binding, renderDiagnostics.lastRenderError == nil else {
            Self.clearBlack(width: size.width, height: size.height)
            gl.flushBuffer()
            return
        }
        guard renderDiagnostics.videoAllowed else {
            // 消费 mpv 初始帧信号以推进首帧握手，但不将解码帧写入 drawable。
            var skip: Int32 = 1
            let result = withUnsafeMutablePointer(to: &skip) { pointer in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: UnsafeMutableRawPointer(pointer)),
                    mpv_render_param(),
                ]
                return mpv_render_context_render(binding.context, &params)
            }
            Self.clearBlack(width: size.width, height: size.height)
            gl.flushBuffer()
            if result < 0 { reportRenderFailure(result, binding: binding) }
            else { mpv_render_context_report_swap(binding.context) }
            return
        }

        // Same mpv monotonic clock for the optional requested display target and CPU-side boundaries.
        // No event polling, decoder query, GPU fence, movie position or sync-policy changes.
        var info = mpv_render_frame_info()
        let gotInfo = withUnsafeMutablePointer(to: &info) { ptr in
            mpv_render_context_get_info(binding.context, .init(type: MPV_RENDER_PARAM_NEXT_FRAME_INFO, data: UnsafeMutableRawPointer(ptr))) >= 0
        }
        // The swap interval is fixed at bind() time; mpv's NEXT_FRAME_INFO still supplies
        // the requested presentation target for telemetry and pacing diagnostics.
        let target = gotInfo && info.flags & UInt64(MPV_RENDER_FRAME_INFO_PRESENT.rawValue) != 0 && info.target_time != 0 ? info.target_time : nil
        let clock = binding.handle.pointer
        let start = mpv_get_time_us(clock)
        var fbo = mpv_opengl_fbo(fbo: 0, w: size.width, h: size.height, internal_format: 0)
        var flip: Int32 = 1
        let result = withUnsafeMutablePointer(to: &fbo) { fboPointer in
            withUnsafeMutablePointer(to: &flip) { flipPointer in
                var params = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: UnsafeMutableRawPointer(fboPointer)),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: UnsafeMutableRawPointer(flipPointer)),
                    mpv_render_param(),
                ]
                return mpv_render_context_render(binding.context, &params)
            }
        }
        let end = mpv_get_time_us(clock)
        guard result >= 0 else {
            Self.clearBlack(width: size.width, height: size.height)
            gl.flushBuffer()
            reportRenderFailure(result, binding: binding)
            return
        }
        renderDiagnostics.successfulDraws &+= 1
        gl.flushBuffer()
        let swap = mpv_get_time_us(clock)
        deferReportedSwap(for: binding.context)
        binding.recorder.append(flags: gotInfo ? info.flags : nil, target: target, start: start, end: end, swap: swap)
    }

    private func reportRenderFailure(_ result: Int32, binding: Binding) {
        guard renderDiagnostics.lastRenderError == nil else { return }
        renderDiagnostics.lastRenderError = result
        renderDiagnostics.videoAllowed = false
        Self.logger.error("mpv OpenGL render failed: \(result, privacy: .public)")
        // 不在 draw()/current GL context 里执行调用方；仍需防解绑/换片丢弃旧失败。
        let generation = renderDiagnostics.generation
        let onError = binding.onError
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard self?.renderDiagnostics.generation == generation else { return }
                onError(result)
            }
        }
    }

    private func backingSize() -> (width: Int32, height: Int32)? {
        let size = convertToBacking(bounds).integral.size
        guard size.width > 0, size.height > 0,
              let width = Int32(exactly: size.width), let height = Int32(exactly: size.height) else { return nil }
        return (width, height)
    }

    private static func restore(_ previous: NSOpenGLContext?) {
        if let previous { previous.makeCurrentContext() } else { NSOpenGLContext.clearCurrentContext() }
    }

    private static func clearBlack(width: Int32, height: Int32) {
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        glViewport(0, 0, width, height)
        glDisable(GLenum(GL_SCISSOR_TEST))
        glColorMask(1, 1, 1, 1)
        glClearColor(0, 0, 0, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
    }

    deinit {
        // Last-resort teardown if the host drops the view without unbind.
        displayRecovery?.cancel()
        for observer in screenObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let link = displayLink {
            CVDisplayLinkStop(link)
            displayLink = nil
        }
        os_unfair_lock_lock(&reportLock)
        pendingReportContext = nil
        os_unfair_lock_unlock(&reportLock)
    }

    private static func renderUnavailable(_ detail: String) -> MTError {
        MTError(code: .dependencyUnavailable, message: Strings.engineUnavailable, detail: detail)
    }
}

// File scope: the C callback may run on mpv's VO thread, never inherit MainActor.
private func cinemaRenderWake(_ opaque: UnsafeMutableRawPointer?) {
    guard let opaque else { return }
    Unmanaged<CinemaRenderRelay>.fromOpaque(opaque).takeUnretainedValue().source.or(data: 1)
}

private final class CinemaRenderRelay {
    let source: DispatchSourceUserDataOr
    init(_ source: DispatchSourceUserDataOr) { self.source = source }
}
