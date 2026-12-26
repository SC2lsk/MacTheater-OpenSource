// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserView.swift · 责任: 浏览器页面视图（AppKit 页面 + 虚拟光标 + 顶部状态条 + DRM 提示）

import AppKit
import ContractKit
import CoreKit
import SwiftUI
import WebKit

public typealias BrowserCanvasKeyboard = @MainActor (String, @escaping @MainActor (CGRect?) -> Void, @escaping @MainActor () -> Void) async -> String?
public typealias BrowserDockedKeyboard = @MainActor (String, String, @escaping @MainActor (CGRect?) -> Void) async -> String?

/// 浏览器页面视图。外壳把它嵌入浏览器路由，提供返回回调与屏幕键盘适配。
///
/// - Note: 页面本体是 AppKit 视图（避免 SwiftUI `.focusable` 与网页抢焦点，也避免
/// SwiftUI 宏在 SwiftPM 隔离构建中的工具链依赖）；外层只做 NSViewRepresentable 包装。
/// 手柄输入经 ``BrowserController/handle(_:)`` 注入；键盘兜底仅用于隔离演示与无手柄调试。
public struct BrowserView: View {
    private let controller: BrowserController
    private let dockedKeyboard: BrowserDockedKeyboard?
    private let canvasKeyboard: BrowserCanvasKeyboard?
    private let secureDockedKeyboard: BrowserDockedKeyboard?
    private let textInput: (@MainActor (String) async -> String?)?
    private let onExit: @MainActor () -> Void
    private let keyboardFallback: Bool
    private let submitOnInsert: Bool

    /// 创建浏览器页面视图。
    ///
    /// - Parameters:
    ///   - controller: 已创建的浏览器控制器。
    ///   - textInput: 屏幕键盘适配；参数为网页焦点元素提示语，返回 `nil` 表示取消。
    ///   - onExit: 页面无历史且再次按 B 时由外壳退出浏览器路由。
    ///   - keyboardFallback: 是否安装本地键盘监听（隔离演示用，正式外壳应关闭）。
    ///   - submitOnInsert: 文本插入后是否自动派发回车（搜索场景建议开启）。
    /// - Returns: 可直接嵌入的视图。
    /// - Throws: 无。
    /// - Note: 视图不接管控制器生命周期；离开路由时由外壳调用 `shutdown()` 并移除视图。
    public init(controller: BrowserController,
                textInput: (@MainActor (String) async -> String?)? = nil,
                dockedKeyboard: BrowserDockedKeyboard? = nil, canvasKeyboard: BrowserCanvasKeyboard? = nil,
                secureDockedKeyboard: BrowserDockedKeyboard? = nil,
                onExit: @escaping @MainActor () -> Void,
                keyboardFallback: Bool = false,
                submitOnInsert: Bool = true) {
        self.controller = controller
        self.dockedKeyboard = dockedKeyboard
        self.canvasKeyboard = canvasKeyboard
        self.secureDockedKeyboard = secureDockedKeyboard
        self.textInput = textInput
        self.onExit = onExit
        self.keyboardFallback = keyboardFallback
        self.submitOnInsert = submitOnInsert
    }

    /// 视图主体：交给 AppKit 页面实现。
    ///
    /// - Returns: 浏览器页面。
    /// - Throws: 无。
    /// - Note: 主线程渲染；页面内容由控制器事件驱动，SwiftUI 不参与逐帧刷新。
    public var body: some View {
        BrowserCanvas(controller: controller, dockedKeyboard: dockedKeyboard, canvasKeyboard: canvasKeyboard, secureDockedKeyboard: secureDockedKeyboard, textInput: textInput, onExit: onExit,
                      keyboardFallback: keyboardFallback, submitOnInsert: submitOnInsert)
    }
}

/// SwiftUI 与 AppKit 页面之间的桥。
private struct BrowserCanvas: NSViewRepresentable {
    let controller: BrowserController
    let dockedKeyboard: BrowserDockedKeyboard?
    let canvasKeyboard: BrowserCanvasKeyboard?
    let secureDockedKeyboard: BrowserDockedKeyboard?
    let textInput: (@MainActor (String) async -> String?)?
    let onExit: @MainActor () -> Void
    let keyboardFallback: Bool
    let submitOnInsert: Bool

    func makeNSView(context: Context) -> BrowserPageContent {
        BrowserPageContent(controller: controller, textInput: textInput, dockedKeyboard: dockedKeyboard, canvasKeyboard: canvasKeyboard, secureDockedKeyboard: secureDockedKeyboard, onExit: onExit,
                           keyboardFallback: keyboardFallback, submitOnInsert: submitOnInsert)
    }

    func updateNSView(_ nsView: BrowserPageContent, context: Context) {}

    static func dismantleNSView(_ nsView: BrowserPageContent, coordinator: ()) {
        nsView.detach()
    }
}

/// 顶栏中间的空档。时间居中，左右仍把标题和缩放挤在两边。
private final class BrowserClockSlot: NSView {
    let label: NSTextField
    init(label: NSTextField) {
        self.label = label
        super.init(frame: .zero)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize {
        NSSize(width: label.intrinsicContentSize.width, height: NSView.noIntrinsicMetric)
    }
}

/// 浏览器页面 AppKit 实现：顶部状态条 + 网页面 + 虚拟光标 + DRM 提示层。
@MainActor
final class BrowserPageContent: NSView {
    private let controller: BrowserController
    private let dockedKeyboard: BrowserDockedKeyboard?
    private let canvasKeyboard: BrowserCanvasKeyboard?
    private let secureDockedKeyboard: BrowserDockedKeyboard?
    private let textInput: (@MainActor (String) async -> String?)?
    private let onExit: @MainActor () -> Void
    private let keyboardFallback: Bool
    private let submitOnInsert: Bool

    private let header = NSStackView()
    private let titleLabel = BrowserPageContent.label(BrowserStrings.Chrome.noTitle, size: 27,
                                                      weight: .semibold, color: .white)
    private let hostLabel = BrowserPageContent.label("", size: 21, weight: .regular,
                                                     color: BrowserPageContent.dimText)
    private let readingLabel = BrowserPageContent.label(BrowserStrings.Chrome.readingMode, size: 21,
                                                       weight: .semibold, color: .systemOrange)
    private let zoomLabel = BrowserPageContent.label("100%", size: 21, weight: .regular,
                                                     color: BrowserPageContent.dimText)
    private let clockLabel: NSTextField = {
        let field = BrowserPageContent.label("00:00", size: 25, weight: .medium,
                                             color: NSColor.white.withAlphaComponent(0.87))
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 25, weight: .medium)
        field.alignment = .center
        field.setAccessibilityLabel("当前时间")
        return field
    }()
    private lazy var clockSlot = BrowserClockSlot(label: clockLabel)
    private var clockTimer: Timer?
    private let spinner = NSProgressIndicator()
    private let webContainer = BrowserSurfaceContainer(frame: .zero)
    private let noticeView = NSView()
    private let decisionPanel = NSStackView()
    private let decisionLabel = NSTextField(wrappingLabelWithString: "")
    private let decisionField = NSTextField()
    private lazy var decisionAccept = NSButton(title: "确定", target: self, action: #selector(acceptDecision))
    private lazy var decisionCancel = NSButton(title: "取消", target: self, action: #selector(cancelDecision))
    private var decisionID: UUID?
    private let statusBanner = BrowserPassthroughView()
    private let statusTitle = BrowserPageContent.label("", size: 27, weight: .semibold,
                                                       color: .systemOrange)
    private let statusDetail = BrowserPageContent.label("", size: 21, weight: .regular,
                                                        color: BrowserPageContent.dimText)
    private let noticeTitle = BrowserPageContent.label("", size: 28, weight: .bold, color: .white)
    private let noticeDetail = BrowserPageContent.label("", size: 20, weight: .regular,
                                                        color: BrowserPageContent.dimText)
    private let noticeHint = BrowserPageContent.label(BrowserStrings.Chrome.exitHint, size: 18,
                                                      weight: .regular, color: BrowserPageContent.dimText)

    private var stateTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var keyboardMonitor: Any?
    private var fieldTask: Task<Void, Never>?
    private var keyboardRect: CGRect?
    private var presentation = MTBrowserPresentation()
    private var appliedPresentation = false
    private var stickLink: CADisplayLink?
    private var stickVelocity = CGVector.zero
    private var stickFrameTime: CFTimeInterval?
    private var hoverPoint: CGPoint?

    /// 创建页面并绑定控制器。
    ///
    /// - Parameters:
    ///   - controller: 浏览器控制器。
    ///   - textInput: 屏幕键盘适配。
    ///   - onExit: 退出浏览器路由回调。
    ///   - keyboardFallback: 是否启用键盘兜底。
    ///   - submitOnInsert: 文本插入后是否自动回车。
    /// - Returns: 页面视图。
    /// - Throws: 无。
    /// - Note: 主线程调用；订阅在加入窗口后开始。
    init(controller: BrowserController, textInput: (@MainActor (String) async -> String?)?,
         dockedKeyboard: BrowserDockedKeyboard? = nil, canvasKeyboard: BrowserCanvasKeyboard? = nil, secureDockedKeyboard: BrowserDockedKeyboard? = nil,
         onExit: @escaping @MainActor () -> Void, keyboardFallback: Bool, submitOnInsert: Bool) {
        self.controller = controller
        self.dockedKeyboard = dockedKeyboard
        self.canvasKeyboard = canvasKeyboard
        self.secureDockedKeyboard = secureDockedKeyboard
        self.textInput = textInput
        self.onExit = onExit
        self.keyboardFallback = keyboardFallback
        self.submitOnInsert = submitOnInsert
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        buildHeader()
        buildContent()
        webContainer.onMouseHover = { [weak self] in self?.updateNativeHover($0) }
        presentation = MTBrowserPresentation()
        apply(controller.presentation())
        apply(state: controller.currentState())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { true }

    /// 加入窗口时开始订阅；离开窗口时停止。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 订阅使用控制器独立流；视图拆除后不会继续持有回调。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stop()
        } else {
            start()
        }
    }

    private var lastPublishedPageFrame = CGRect.null

    /// 把网页视图的窗口矩形交给外壳，用来把手机画面裁成这一页。
    private func publishPageFrame() {
        guard let (host, rect) = webContainer.pageFrameInWindow() else { return }
        guard !lastPublishedPageFrame.equalTo(rect) else { return }
        lastPublishedPageFrame = rect
        controller.onPageFrame?(host, rect)
    }

    override func layout() {
        super.layout()
        let headerHeight: CGFloat = controller.presentation().isVideoFullscreen ? 0 : 56
        header.isHidden = headerHeight == 0
        header.frame = NSRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: headerHeight)
        let covered = keyboardRect.flatMap { rect in window.map { convert($0.convertFromScreen(rect), from:nil).intersection(bounds) } }
        let bottom = covered.flatMap { $0.isNull || $0.isEmpty ? nil : $0.minY } ?? bounds.maxY
        let top = bounds.minY + headerHeight
        let previousFrame = webContainer.frame
        webContainer.frame = NSRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bottom - top))
        webContainer.layoutSubtreeIfNeeded()
        layoutHeader()
        layoutStatusBanner()
        layoutNotice()
        controller.setViewportSize(webContainer.viewportSize)
        publishPageFrame()
        if previousFrame != webContainer.frame {
            webContainer.settleCursor(at: controller.presentation().cursor)
            refreshHover(force: true)
        }
    }

    /// 停止事件订阅与键盘监听。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；不释放控制器。
    func detach() {
        stop()
        webContainer.detach()
    }

    // MARK: - 构建

    private func buildHeader() {
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 16
        header.edgeInsets = NSEdgeInsets(top: 8, left: 20, bottom: 8, right: 20)
        header.wantsLayer = true
        header.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        readingLabel.isHidden = true
        header.addArrangedSubview(titleLabel)
        header.addArrangedSubview(hostLabel)
        header.addArrangedSubview(clockSlot)
        clockSlot.setContentHuggingPriority(.defaultLow, for: .horizontal)
        clockSlot.setContentCompressionResistancePriority(.required, for: .horizontal)
        header.addArrangedSubview(readingLabel)
        header.addArrangedSubview(zoomLabel)
        header.addArrangedSubview(spinner)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hostLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(header)
        scheduleClock()
    }

    private func buildContent() {
        addSubview(webContainer)
        webContainer.attach(controller.surfaceView())
        buildStatusBanner()
        decisionPanel.orientation = .vertical
        decisionPanel.alignment = .leading
        decisionPanel.wantsLayer = true; decisionPanel.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        decisionPanel.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        decisionPanel.addArrangedSubview(decisionLabel); decisionPanel.addArrangedSubview(decisionField)
        decisionPanel.addArrangedSubview(NSStackView(views: [decisionAccept, decisionCancel]))
        decisionPanel.isHidden = true; addSubview(decisionPanel)
        noticeView.wantsLayer = true
        noticeView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.9).cgColor
        noticeView.layer?.cornerRadius = 18
        noticeView.layer?.borderWidth = 2
        noticeView.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.7).cgColor
        noticeView.isHidden = true
        let stack = NSStackView(views: [noticeTitle, noticeDetail, noticeHint])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 26, left: 30, bottom: 26, right: 30)
        stack.translatesAutoresizingMaskIntoConstraints = false
        noticeView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: noticeView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: noticeView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: noticeView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: noticeView.bottomAnchor),
        ])
        addSubview(noticeView)
    }

    private func layoutHeader() {
        let available = max(0, header.bounds.width - 40)
        let fixed: CGFloat = zoomLabel.intrinsicContentSize.width
            + readingLabel.intrinsicContentSize.width + spinner.intrinsicContentSize.width
            + clockLabel.intrinsicContentSize.width
            + 5 * header.spacing
        let flexible = available - fixed
        titleLabel.preferredMaxLayoutWidth = max(120, flexible * 0.45)
        hostLabel.preferredMaxLayoutWidth = max(80, flexible * 0.25)
    }

    /// 构建“加载较慢/自动恢复/加载失败”横幅：覆盖在网页面顶部，不拦截任何点击。
    private func buildStatusBanner() {
        statusBanner.wantsLayer = true
        statusBanner.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        statusBanner.layer?.cornerRadius = 12
        statusBanner.layer?.borderWidth = 1
        statusBanner.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.55).cgColor
        statusBanner.isHidden = true
        statusTitle.maximumNumberOfLines = 2
        statusDetail.maximumNumberOfLines = 2
        statusTitle.lineBreakMode = .byWordWrapping
        statusDetail.lineBreakMode = .byWordWrapping
        let stack = NSStackView(views: [statusTitle, statusDetail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 18, bottom: 8, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        statusBanner.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: statusBanner.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: statusBanner.trailingAnchor),
            stack.topAnchor.constraint(equalTo: statusBanner.topAnchor),
            stack.bottomAnchor.constraint(equalTo: statusBanner.bottomAnchor),
        ])
        addSubview(statusBanner, positioned: .above, relativeTo: webContainer)
    }

    private func layoutStatusBanner() {
        guard !statusBanner.isHidden else { return }
        let width = min(max(360, bounds.width - 160), 1000)
        let height = statusBanner.fittingSize.height
        statusBanner.frame = NSRect(x: (bounds.width - width) / 2,
                                    y: (presentation.isVideoFullscreen ? 16 : 68),
                                    width: width, height: height)
    }

    @objc private func acceptDecision() {
        if let id = decisionID { controller.resolveDecision(id, value: decisionField.stringValue) }
    }
    @objc private func cancelDecision() {
        if let id = decisionID { controller.resolveDecision(id, value: nil) }
    }
    private func layoutNotice() {
        let decisionWidth = max(100, min(700, bounds.width - 40))
        let decisionHeight: CGFloat = presentation.decision?.isTorrentImport == true ? 185 : 145
        decisionPanel.frame = CGRect(x: (bounds.width - decisionWidth) / 2,
                                     y: max(8, min(148, bounds.height - decisionHeight - 8)),
                                     width: decisionWidth, height: decisionHeight)
        decisionLabel.preferredMaxLayoutWidth = max(60, decisionWidth - 32)
        decisionField.setFrameSize(CGSize(width: decisionWidth - 40, height: 26))
        let width = min(max(360, bounds.width - 160), 900)
        noticeView.frame = NSRect(x: (bounds.width - width) / 2, y: 120, width: width,
                                  height: noticeView.fittingSize.height)
    }

    /// 顶栏空档里的时间，和首页时钟一样只显示时和分，走到下一分钟再更新。
    private func scheduleClock() {
        clockTimer?.invalidate()
        let parts = Calendar.autoupdatingCurrent.dateComponents([.hour, .minute, .second], from: Date())
        clockLabel.stringValue = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        let delay = TimeInterval(max(1, 60 - (parts.second ?? 0)))
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.scheduleClock() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    /// 暗色家电界面的次要文字颜色（不依赖系统外观）。
    static let dimText = NSColor(calibratedWhite: 0.78, alpha: 1)

    private static func label(_ text: String, size: CGFloat, weight: NSFont.Weight,
                              color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        return field
    }

    // MARK: - 订阅与渲染

    private func start() {
        guard stateTask == nil else { return }
        webContainer.attach(controller.surfaceView())
        scheduleClock()
        bindFieldEditor()
        controller.onSurfaceChanged = { [weak self] view in
            self?.webContainer.attach(view)
            self?.bindFieldEditor()
        }
        controller.textInputActive = { [weak self] in self?.fieldTask != nil }
        controller.displayedCursorPoint = { [weak self] in self?.webContainer.displayedCursorPoint }
        controller.windowPointToViewport = { [weak self] point, window in
            guard let self else { return nil }
            return self.webContainer.windowPointToViewport(point, in: window)
        }
        controller.viewportPointToWindow = { [weak self] point, window in
            guard let self else { return nil }
            return self.webContainer.windowPoint(forViewportPoint: point, in: window)
        }
        controller.settleCursor = { [weak self] in
            guard let self else { return }
            // The presentation stream is asynchronous. Flush layout and use the latest
            // model even when a direction event has not reached the view subscriber yet.
            self.layoutSubtreeIfNeeded()
            self.webContainer.settleCursor(at: self.controller.presentation().cursor)
            self.refreshHover(force: true)
        }
        controller.stickHandler = { [weak self] x, y in self?.steer(x: x, y: y) }
        controller.editDecision = { [weak self] decision in
            guard let self, let keyboard = self.dockedKeyboard else { return }
            let answer = await keyboard(decision.initial ?? "", "输入网页请求的内容", { _ in })
            self.controller.resolveDecision(decision.id, value: answer)
        }
        controller.onSummonKeyboard = { [weak self] in await self?.summonKeyboard() }
        stateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.apply(state: self.controller.currentState())
            for await update in self.controller.updates() {
                self.apply(state: update)
            }
        }
        eventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.apply(self.controller.presentation())
            for await event in self.controller.events() {
                switch event {
                case .presentationChanged(let next):
                    self.apply(next)
                case .exitRequested:
                    self.onExit()
                }
            }
        }
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(browserWindowBlurred(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(browserWindowBlurred(_:)),
                                                   name: NSWindow.willBeginSheetNotification, object: window)
        }
        installKeyboardMonitorIfNeeded()
    }

    #if DEBUG
    /// 隔离测试进程通常无法成为前台应用；仅 DEBUG 下允许无 key window 验证自动呼出。
    static var debugAllowCanvasFocusWithoutKeyWindow = false
    #endif

    private func bindFieldEditor() {
        controller.fieldEditor?.onRequest = { [weak self] frame,token,prompt,initial,secure in self?.editField(frame,token,prompt,initial,secure:secure) }
        controller.fieldEditor?.onUnsupported = { [weak self] in self?.hostLabel.stringValue = "嵌入网页不支持屏幕键盘，请用实体键盘。" }
        // Unity 页面在画布上绘制输入框，点击后由游戏创建并聚焦真正的 input；此时自动
        // 呼出画布键盘，不再要求用户另按 L3。不读取字段内容；网页普通输入框仍走显式点按。
        controller.fieldEditor?.onCanvasFocus = { [weak self] in
            guard let self else { return }
            // 1.3.8 缺陷一：手机来源点按落在画布输入（overlay input / mth-canvas-focus）时不呼出
            // Mac 屏幕键盘；记录手机画布输入目标，手机文字/回车/退格随后改走按键通道。
            // 物理手柄 A/L3、Mac 本机点击与显式 summonKeyboard() 不经过该标记，行为不变。
            if self.controller.consumeRemoteKeyboardSuppression() {
                self.controller.noteRemoteCanvasTarget()
                MTLog.info("browser.keyboard.remote.suppressed", ["route": "canvas"])
                return
            }
            guard self.fieldTask == nil, self.presentation.drmNotice == nil,
                  !self.presentation.isVideoFullscreen,
                  self.canvasKeyboard != nil || self.dockedKeyboard != nil else { return }
            #if DEBUG
            let routeAvailable = Self.debugAllowCanvasFocusWithoutKeyWindow
                || (self.window?.isKeyWindow == true && NSApp.isActive)
            #else
            let routeAvailable = self.window?.isKeyWindow == true && NSApp.isActive
            #endif
            guard routeAvailable else { return }
            Task { @MainActor [weak self] in await self?.summonKeyboard() }
        }
    }

    @objc private func browserWindowBlurred(_ notification: Notification) {
        controller.fieldEditor?.invalidateNativeTaps()
        stopSteering()
        updateHover(nil)
    }

    private func stop() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willBeginSheetNotification, object: nil)
        controller.onSurfaceChanged = nil
        controller.textInputActive = nil
        controller.displayedCursorPoint = nil
        controller.windowPointToViewport = nil
        controller.viewportPointToWindow = nil
        controller.settleCursor = nil
        controller.stickHandler = nil
        controller.editDecision = nil
        controller.onSummonKeyboard = nil
        stopSteering()
        updateHover(nil)
        controller.fieldEditor?.onRequest = nil; controller.fieldEditor?.onUnsupported = nil
        controller.fieldEditor?.onCanvasFocus = nil
        fieldTask?.cancel(); keyboardRect = nil; needsLayout = true
        clockTimer?.invalidate()
        clockTimer = nil
        stateTask?.cancel()
        stateTask = nil
        eventTask?.cancel()
        eventTask = nil
        removeKeyboardMonitor()
    }

    private func steer(x: Double, y: Double) {
        stickVelocity = MTBrowserGeometry.stickVelocity(x: x, y: y)
        guard stickVelocity != .zero, window?.isKeyWindow == true, NSApp.isActive,
              window?.attachedSheet == nil, NSApp.modalWindow == nil, fieldTask == nil,
              controller.presentation().decision == nil else {
            if stickLink != nil {
                if fieldTask == nil { refreshHover() } else { updateHover(nil) }
            }
            stopSteering(); return
        }
        guard stickLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(tickStick(_:)))
        stickLink = link
        link.add(to: .main, forMode: .common)
    }

    private func stopSteering() {
        let wasSteering = stickLink != nil
        stickLink?.invalidate()
        if wasSteering { controller.cursorSteeringStopped() }
        stickLink = nil
        stickFrameTime = nil
        stickVelocity = .zero
    }

    @objc private func tickStick(_ link: CADisplayLink) {
        guard link === stickLink, controller.presentation().decision == nil else {
            stopSteering(); updateHover(nil); return
        }
        guard let window, window.isKeyWindow, NSApp.isActive, !isHiddenOrHasHiddenAncestor,
              window.attachedSheet == nil, NSApp.modalWindow == nil, fieldTask == nil,
              presentation.drmNotice == nil else {
            stopSteering(); updateHover(nil); return
        }
        let dt = min(0.04, max(0, link.targetTimestamp - (stickFrameTime ?? link.timestamp)))
        stickFrameTime = link.targetTimestamp
        controller.advanceCursor(dx: stickVelocity.dx * dt, dy: stickVelocity.dy * dt)
        // Render this position on the same display tick, rather than waiting for the hub.
        let next = controller.presentation()
        if next.cursor != presentation.cursor {
            webContainer.updateCursor(next.cursor); presentation.cursor = next.cursor
            updateHover(webContainer.displayedCursorPoint)
        }
    }

    private var webHoverPoint: CGPoint?
    /// Last pointer position handed to the page. Hiding the ring is only a visual change;
    /// the pointer itself did not move, so the page must not receive a synthetic mouseleave.
    private var lastHoverPoint: CGPoint?

    private func updateNativeHover(_ point: CGPoint?) {
        updateHover(point)
    }

    /// Reapply the current pointer position without requiring a movement. When the ring is
    /// hidden, keep the page's hover state at the last real position instead of clearing it;
    /// moving again sends the normal leave/enter transition. A hidden ring must not force the
    /// Bilibili player strip, otherwise its elapsed time stays on screen after auto-hide.
    private func refreshHover(force: Bool = false) {
        guard controller.presentation().cursor.isVisible else {
            controller.releaseControllerStrip()
            return
        }
        if let point = webContainer.displayedCursorPoint {
            updateHover(point, force: force)
        } else if let last = lastHoverPoint {
            updateHover(last, force: force)
        } else {
            updateHover(nil, force: force)
        }
    }

    private func updateHover(_ point: CGPoint?, force: Bool = false) {
        #if DEBUG
        let testing = WKWebEngine.debugPermitInactiveNativeClick
        #else
        let testing = false
        #endif
        let interactive = (window?.isKeyWindow == true && NSApp.isActive || testing) &&
            window?.attachedSheet == nil && NSApp.modalWindow == nil && fieldTask == nil &&
            !isHiddenOrHasHiddenAncestor && controller.presentation().decision == nil
        if let point { lastHoverPoint = point }
        hoverPoint = interactive ? point : nil
        guard force || hoverPoint != webHoverPoint else { return }
        webHoverPoint = hoverPoint
        controller.hover(at: hoverPoint)
    }

    private func apply(state: MTBrowserState) {
        let title = state.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = !title.isEmpty ? title
            : (state.url?.host ?? BrowserStrings.Chrome.noTitle)
        hostLabel.stringValue = state.url?.host ?? ""
        updateLoadIndicator()
    }

    private func updateLoadIndicator() {
        if controller.currentState().isLoading && !controller.presentation().hasCommitted {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
    }

    /// 按提示类型调整横幅边框颜色（失败=红，恢复=绿，其余=橙）。
    private func applyStatusAccent(_ kind: MTBrowserNotice.Kind) {
        let color: NSColor
        switch kind {
        case .navigationFailed, .processFailed: color = .systemRed
        case .recovered: color = .systemGreen
        default: color = .systemOrange
        }
        statusBanner.layer?.borderColor = color.withAlphaComponent(0.65).cgColor
    }

    private func apply(_ next: MTBrowserPresentation) {
        var next = next
        next.cursor = controller.presentation().cursor // a display tick may be newer than this queued event
        defer { presentation = next }
        if next.cursor != presentation.cursor {
            webContainer.updateCursor(next.cursor)
            if next.cursor.isVisible {
                // Revealing the ring at an unchanged position still has to reach a fresh page.
                updateHover(webContainer.displayedCursorPoint, force: presentation.cursor.isVisible == false)
            } else {
                // Hiding the ring is visual only: keep the page hover at the last real position,
                // but release the Bilibili control strip so the player can hide its elapsed time.
                controller.releaseControllerStrip()
            }
        }
        if next.drmNotice != nil { updateHover(nil) }
        if next.isVideoFullscreen != presentation.isVideoFullscreen { needsLayout = true }
        if next.hasCommitted != presentation.hasCommitted { updateLoadIndicator() }
        if next.decision?.id != decisionID {
            decisionID = next.decision?.id; decisionPanel.isHidden = decisionID == nil
            decisionLabel.stringValue = next.decision?.message ?? ""
            let torrent = next.decision?.isTorrentImport == true
            decisionAccept.title = torrent ? "添加 BT 项目" : "确定"
            decisionCancel.title = torrent ? "保留种子，不添加" : "取消"
            decisionField.stringValue = next.decision?.initial ?? ""; decisionField.isHidden = next.decision?.initial == nil
            needsLayout = true
        }
        if next.notice != presentation.notice {
            if let notice = next.notice {
                statusTitle.stringValue = notice.title
                statusDetail.stringValue = notice.detail
                statusDetail.isHidden = notice.detail.isEmpty
                statusBanner.isHidden = false
                applyStatusAccent(notice.kind)
            } else {
                statusBanner.isHidden = true
            }
            needsLayout = true
        }
        guard next.zoomPercent != presentation.zoomPercent || next.readingMode != presentation.readingMode
                || next.drmNotice != presentation.drmNotice || !appliedPresentation else { return }
        appliedPresentation = true
        zoomLabel.stringValue = "\(next.zoomPercent)%"
        readingLabel.isHidden = !next.readingMode
        if let notice = next.drmNotice {
            noticeTitle.stringValue = notice.title
            noticeDetail.stringValue = notice.detail
            noticeView.isHidden = false
            layoutNotice()
        } else {
            noticeView.isHidden = true
        }
        needsLayout = true
    }

    /// 网页没有可编辑 DOM 元素时（Unity/WebGL/画布）的屏幕键盘兜底输入。
    ///
    /// 屏幕键盘负责取字，提交后经 `BrowserController.typeText` 走 WKWebView 的真实按键通道。
    private func summonKeyboard() async {
        guard fieldTask == nil, window != nil else { return }
        guard canvasKeyboard != nil || dockedKeyboard != nil else {
            hostLabel.stringValue = "此页面不支持屏幕键盘。"
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopSteering(); self.updateHover(nil)
            let originalWindow = self.window
            let originalURL = self.controller.currentState().url
            defer {
                self.fieldTask = nil
                self.keyboardRect = nil; self.needsLayout = true
                self.layoutSubtreeIfNeeded()
                self.controller.fieldEditor?.noteKeyboardSessionEnded()
            }
            let coverage: @MainActor (CGRect?) -> Void = { [weak self] rect in
                guard let self else { return }
                // Use the actual dock frame to shrink the WKWebView; Unity sees a resize,
                // instead of continuing to draw the lower part underneath the keyboard.
                self.keyboardRect = rect; self.needsLayout = true; self.layoutSubtreeIfNeeded()
            }
            let text: String?
            if let keyboard = self.canvasKeyboard {
                text = await keyboard("输入网页内容", coverage) { [weak self] in
                    guard let self, let originalWindow, self.window === originalWindow,
                          self.controller.currentState().url == originalURL, self.fieldTask?.isCancelled == false,
                          let editor = self.controller.fieldEditor else { return }
                    editor.canvasBackspace()
                }
            } else { text = await self.dockedKeyboard?("", "输入网页内容", coverage) }
            coverage(nil)
            guard !Task.isCancelled, let originalWindow, self.window === originalWindow,
                  self.controller.currentState().url == originalURL, let text, !text.isEmpty else { return }
            _ = await self.controller.typeText(text)
        }
        fieldTask = task
        await task.value
    }

    private func editField(_ frame: WKFrameInfo,_ token:String,_ prompt:String,_ initial:String,secure:Bool) {
        guard let editor = controller.fieldEditor else { return }
        let cancel = "return window.mtEditor?.finish(t,null,false)"
        guard fieldTask == nil, window != nil else {
            Task { _ = await editor.run(cancel,frame:frame,args:["t":token]) }; return
        }
        // 1.3.8 缺陷一：手机来源点按网页输入框时不呼出 Mac 屏幕键盘（手机看不到独立键盘窗口）。
        // 清掉 mtEditor 的 current 以清理焦点监听并保留字段焦点（finish 不 blur），随后手机文本框
        // 经 remoteText/pressEnter 写入该字段；不设置 fieldTask。日志不记录提示语或字段内容。
        if controller.consumeRemoteKeyboardSuppression() {
            MTLog.info("browser.keyboard.remote.suppressed", ["route": "field", "secure": secure ? "1" : "0"])
            Task { _ = await editor.run(cancel, frame: frame, args: ["t": token]) }
            return
        }
        fieldTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopSteering(); self.updateHover(nil)
            defer {
                self.fieldTask = nil
                self.controller.fieldEditor?.noteKeyboardSessionEnded()
            }
            let coverage: @MainActor (CGRect?) -> Void = { [weak self] rect in
                guard let self else {return}; self.keyboardRect = rect; self.needsLayout = true; self.layoutSubtreeIfNeeded()
                if rect != nil { Task { [weak self] in
                    // WK may throttle animation frames while its keyboard child is key. Do not
                    // wait on page animation callbacks to reveal the field. Check once after layout
                    // and again after the WebContent process has received the new viewport.
                    let reveal = "return window.mtEditor?.reveal(t)"
                    _ = await editor.run(reveal,frame:frame,args:["t":token])
                    try? await Task.sleep(for:.milliseconds(90))
                    guard self?.keyboardRect == rect else { return }
                    let status = await editor.run(reveal,frame:frame,args:["t":token])
                    if status == "obscured", self?.keyboardRect != nil { self?.hostLabel.stringValue = "此网页限制滚动，输入框未能完整显示。" }
                } }
            }
            let result: String?
            if secure { result = await secureDockedKeyboard?("",prompt,coverage) }
            else if let dockedKeyboard { result = await dockedKeyboard(initial,prompt,coverage) }
            else { result = await textInput?(prompt) }
            coverage(nil)
            let valid = !Task.isCancelled && self.window != nil
            let payload: Any = (valid ? result : nil).map { $0 as Any } ?? NSNull()
            _ = await editor.run("return window.mtEditor?.finish(t,v,submit)",frame:frame,args:["t":token,"v":payload,"submit":submitOnInsert && !secure])
        }
    }

    // MARK: - 键盘兜底

    enum FallbackAction: Sendable, Equatable {
        case input(MTBrowserInputEvent)
    }

    private func installKeyboardMonitorIfNeeded() {
        guard keyboardFallback, keyboardMonitor == nil, window != nil else { return }
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let action = BrowserPageContent.fallbackAction(for: event) else { return event }
            let consumed = MainActor.assumeIsolated {
                guard let window = self.window, window === event.window, window.isKeyWindow,
                      window.attachedSheet == nil, NSApp.modalWindow == nil, self.fieldTask == nil,
                      !(window.firstResponder is NSTextView), !self.controller.isEditingText else { return false }
                self.dispatch(action)
                return true
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyboardMonitor() {
        if let keyboardMonitor {
            NSEvent.removeMonitor(keyboardMonitor)
        }
        keyboardMonitor = nil
    }

    nonisolated static func fallbackAction(for event: NSEvent) -> FallbackAction? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !flags.intersection([.command, .control, .option, .shift, .help]).isEmpty { return nil }
        switch event.keyCode {
        case 123: return .input(.focus(.left))
        case 124: return .input(.focus(.right))
        case 125: return .input(.focus(.down))
        case 126: return .input(.focus(.up))
        case 36, 76: return .input(.confirm)
        case 53: return .input(.back)
        case 116: return .input(.scroll(.up))
        case 121: return .input(.scroll(.down))
        default: return nil // Text, Tab, editing shortcuts and media keys go to AppKit/WebKit.
        }
    }

    private func dispatch(_ action: FallbackAction) {
        Task { @MainActor [weak self] in
            guard let self, window?.isKeyWindow == true, fieldTask == nil else { return }
            if case .input(let event) = action { _ = await controller.handle(event) }
        }
    }
}

/// 网页面容器：WKWebView + 虚拟光标覆盖层。
final class BrowserSurfaceContainer: NSView {
    private let cursorView = BrowserCursorOverlayView(frame: .zero)
    private weak var attachedWebView: NSView?
    private var mouseTracking: NSTrackingArea?
    var onMouseHover: ((CGPoint?) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true // Clip the ring at the surface edge, not its click hotspot.
        addSubview(cursorView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let mouseTracking { removeTrackingArea(mouseTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        mouseTracking = area
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) { reportMouse(event) }
    override func mouseEntered(with event: NSEvent) { reportMouse(event) }
    override func mouseExited(with event: NSEvent) { onMouseHover?(nil) }

    private func reportMouse(_ event: NSEvent) {
        guard let web = attachedWebView else { return }
        let local = web.convert(event.locationInWindow, from: nil)
        onMouseHover?(MTBrowserGeometry.viewportPoint(local, in: web))
    }

    var viewportSize: CGSize { attachedWebView?.bounds.size ?? bounds.size }

    /// 当前网页视图在其窗口基坐标中的矩形。全屏时窗口是 WK 全屏窗口。
    func pageFrameInWindow() -> (NSWindow, CGRect)? {
        guard let web = attachedWebView, let window = web.window else { return nil }
        let rect = web.convert(web.bounds, to: nil).integral
        guard rect.width > 8, rect.height > 8 else { return nil }
        return (window, rect)
    }

    /// 嵌入网页视图；已经嵌入同一视图时不重复添加。
    ///
    /// - Parameter webView: 网页视图，可为 `nil`。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 主线程调用。
    func attach(_ webView: NSView?) {
        if attachedWebView === webView { return }
        attachedWebView?.removeFromSuperview()
        attachedWebView = webView
        guard let webView else { return }
        webView.autoresizingMask = [.width, .height]
        webView.frame = bounds
        addSubview(webView, positioned: .below, relativeTo: subviews.first)
    }

    /// 从视图树移除网页视图。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 主线程调用；不释放引擎，释放由控制器负责。
    func detach() {
        attachedWebView?.removeFromSuperview()
        attachedWebView = nil
    }

    override func layout() {
        super.layout()
        cursorView.frame = bounds
        attachedWebView?.frame = bounds
        cursorView.update(cursorState, center: cursorLocation(cursorState.position))
    }

    private var cursorState = MTBrowserCursorState()
    var displayedCursorPoint: CGPoint? {
        guard let local = cursorView.displayedPoint else { return nil }
        guard let web = attachedWebView else { return MTBrowserGeometry.viewportPoint(local, in: cursorView) }
        return MTBrowserGeometry.viewportPoint(web.convert(local, from: cursorView), in: web)
    }

    /// 把目标窗口内容区坐标（AppKit 左下原点，`RemoteGesture.point` 约定）换算为网页视口点。
    ///
    /// - Parameters:
    ///   - point: 目标窗口内容区坐标。
    ///   - window: 目标窗口；普通影院窗口或 `nativeBrowserKey` 原生全屏 WK 窗口。
    /// - Returns: 网页视口点（左上原点）；窗口不匹配或点不在网页视图 bounds 内（顶部标题栏/
    ///   浏览器 chrome）时返回 `nil`。
    /// - Note: 影院窗口的 `contentView`（`NSHostingView`/`FieldHostingView`）是 flipped 的，而
    ///   远程点按用 AppKit 左下原点；直接 `convert(point, from: content)` 会把 Y 上下镜像。这里先按
    ///   `isFlipped` 换算到 contentView 自身坐标再转换；非 flipped 时与直接转换等价。
    ///   原生全屏时 WKWebView 会搬进全屏窗口，故以 `web.window === window` 判断窗口。
    func windowPointToViewport(_ point: CGPoint, in window: NSWindow) -> CGPoint? {
        guard let web = attachedWebView, web.window === window, let content = window.contentView else { return nil }
        let bounds = content.bounds
        let inContent = CGPoint(x: bounds.minX + point.x,
                                y: content.isFlipped ? bounds.minY + (bounds.height - point.y)
                                                     : bounds.minY + point.y)
        let local = web.convert(inContent, from: content)
        guard web.bounds.contains(local) else { return nil }
        return MTBrowserGeometry.viewportPoint(local, in: web)
    }

    /// 把网页视口点（左上原点，与 `MTBrowserPresentation.cursor.position` 同一坐标）换算为
    /// 目标窗口坐标（左下原点），供手机双指滚动落在虚拟光标处。
    ///
    /// - Parameters:
    ///   - point: 网页视口点（视图点）。
    ///   - window: 目标窗口；须与网页视图所在窗口一致。
    /// - Returns: 窗口基坐标（左下原点）；网页未挂窗或不在该窗口时 `nil`。
    /// - Note: 与 `windowPointToViewport` 互逆：先按视图翻转用 `MTBrowserGeometry.localPoint` 换算到
    ///   网页视图本地坐标，再 `web.convert(local, to: nil)` 得到窗口基坐标。不移动系统鼠标。
    func windowPoint(forViewportPoint point: CGPoint, in window: NSWindow) -> CGPoint? {
        guard let web = attachedWebView, web.window === window,
              point.x.isFinite, point.y.isFinite else { return nil }
        let local = MTBrowserGeometry.localPoint(point, in: web)
        return web.convert(local, to: nil)
    }

    private func cursorLocation(_ point: CGPoint) -> CGPoint {
        guard let web = attachedWebView else { return MTBrowserGeometry.localPoint(point, in: cursorView) }
        return cursorView.convert(MTBrowserGeometry.localPoint(point, in: web), from: web)
    }

    func settleCursor(at state: MTBrowserCursorState) {
        layoutSubtreeIfNeeded()
        cursorState = state
        cursorView.update(state, center: cursorLocation(state.position))
    }

    /// 刷新光标位置与可见性。
    ///
    /// - Parameter state: 光标状态。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 主线程调用。
    func updateCursor(_ state: MTBrowserCursorState) {
        cursorState = state
        cursorView.update(state, center: cursorLocation(state.position))
    }
}

/// 虚拟光标绘制视图：黑白双环 + 橙色中心点 + 光晕，保证 3 米外可见。
final class BrowserCursorOverlayView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private let pointerLayer = CALayer()
    private let haloLayer = CAShapeLayer()
    private let outlineLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()
    private let dotLayer = CAShapeLayer()
    private var currentDiameter: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        configure(haloLayer, fill: NSColor.systemOrange.withAlphaComponent(0.22), stroke: nil, width: 0)
        configure(outlineLayer, fill: nil, stroke: NSColor.black.withAlphaComponent(0.92), width: 7)
        configure(ringLayer, fill: nil, stroke: NSColor.white.withAlphaComponent(0.98), width: 3.5)
        configure(dotLayer, fill: NSColor.systemOrange, stroke: nil, width: 0)
        layer?.addSublayer(pointerLayer)
        for shape in [haloLayer, outlineLayer, ringLayer, dotLayer] { pointerLayer.addSublayer(shape) }
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    private func configure(_ shape: CAShapeLayer, fill: NSColor?, stroke: NSColor?, width: CGFloat) {
        shape.fillColor = fill?.cgColor
        shape.strokeColor = stroke?.cgColor
        shape.lineWidth = width
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowOpacity = 0.85
        shape.shadowRadius = 6
        shape.shadowOffset = .zero
    }

    var displayedPoint: CGPoint? { isHidden ? nil : pointerLayer.position }

    // One hotspot for drawing, hover and confirm; interpolating only the drawing made
    // rapid D-pad/A target a different point than the dot on screen.
    func update(_ state: MTBrowserCursorState, center: CGPoint) {
        isHidden = !state.isVisible
        guard state.isVisible else { return }
        let diameter = max(24, state.diameterPoints)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if diameter != currentDiameter {
            currentDiameter = diameter
            haloLayer.path = circlePath(radius: diameter * 0.95)
            outlineLayer.path = circlePath(radius: diameter / 2)
            ringLayer.path = circlePath(radius: diameter / 2 - 1)
            dotLayer.path = circlePath(radius: max(4, diameter * 0.12))
        }
        pointerLayer.position = center
    }

    private func circlePath(radius: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2),
               transform: nil)
    }
}


/// 不拦截鼠标的覆盖层容器：横幅只是信息展示，不能挡住网页点击。
final class BrowserPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
