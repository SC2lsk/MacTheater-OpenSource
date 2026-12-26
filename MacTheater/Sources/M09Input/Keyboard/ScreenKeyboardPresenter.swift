// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: ScreenKeyboardPresenter.swift · 责任: 屏幕键盘窗口呈现、焦点捕获与关闭回焦、打开耗时与内存增量测量

import AppKit
import Foundation
import SwiftUI

/// 允许成为 key window 的无边框窗口。
///
/// - Note: `NSWindow` 默认不允许无边框窗口成为 key window；屏幕键盘需要接收手柄/鼠标/键盘事件，
///   因此覆写 `canBecomeKey`。不成为 main window，避免抢主窗口语义。
final class KeyboardWindow: NSWindow {
    /// 是否允许成为 key window。
    override var canBecomeKey: Bool { true }
    /// 是否允许成为 main window；固定为否。
    override var canBecomeMain: Bool { false }

    /// Esc 等取消操作在没有响应链时兜底为空操作。
    var cancelSession: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { cancelSession?() }
    var secretEntry = false
    // Physical password typing belongs to NASMaskedPasswordInput under its secure-input lease.
    // This window accepts navigation only: never translate keyboard characters in secret mode.
    static func secureNavigation(_ code:UInt16) -> Bool { [53,123,124,125,126,36,76,51,117].contains(code) }
    override var undoManager: UndoManager? { nil }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if secretEntry && event.modifierFlags.contains(.command), ["c","x","v","z","a"].contains(event.charactersIgnoringModifiers?.lowercased() ?? "") { return true }
        if !secretEntry, event.type == .keyDown,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "v", let keyboardAction {
            if !event.isARepeat, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                keyboardAction(.insertText(String(text.prefix(4096).map { $0.isNewline ? " " : $0 })))
            }
            return true
        }
        return super.performKeyEquivalent(with:event)
    }
    var keyboardAction: ((ScreenKeyboardAction) -> Void)?
    static func action(code: UInt16, characters: String?, repeating: Bool) -> ScreenKeyboardAction? {
        switch code {
        case 53: return .cancel
        case 123: return .navigate(.left)
        case 124: return .navigate(.right)
        case 125: return .navigate(.down)
        case 126: return .navigate(.up)
        case 36,76: return repeating ? nil : .confirm
        case 51,117: return .press("delete")
        case 116: return .pagePrev
        case 121: return .pageNext
        default:
            guard let characters, !characters.isEmpty, !characters.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || (0xF700...0xF8FF).contains($0.value) }) else { return nil }
            return .insertText(characters)
        }
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, secretEntry && (!Self.secureNavigation(event.keyCode) || !event.modifierFlags.intersection([.command,.control,.option]).isEmpty) { return }
        if event.type == .keyDown, event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
            if event.isARepeat && [36,76].contains(event.keyCode) { return }
            if event.modifierFlags.contains(.shift), [53, 123, 124, 125, 126, 36, 76, 51, 117].contains(event.keyCode) {
                super.sendEvent(event); return
            }
            if let action = Self.action(code:event.keyCode, characters:event.characters, repeating:event.isARepeat), let keyboardAction { keyboardAction(action); return }
        }
        super.sendEvent(event)
    }
}

/// 一次键盘呈现会话：驱动模型、结束后续回焦与写日志。
///
/// - Note: 生命周期与 `ScreenKeyboardPresenter.present` 的 await 对齐；主线程串行使用。
///   窗口本身由 Presenter 复用，会话只持有模型与「打开前的焦点」。
@MainActor
private final class KeyboardScreenSession {
    let model: KeyboardModel
    private let logEvents: KeyboardLogEvents
    private let mode: M09TextMode
    private let initialTextLength: Int
    private let previousKeyWindow: NSWindow?
    private let previousResponder: NSResponder?
    private var continuation: CheckedContinuation<String?, Never>?
    private var finished = false
    private var earlyResult: String?

    /// 打开耗时（毫秒）：从设置根视图到窗口显示并完成首次布局。
    private(set) var openLatencyMs: Double = 0
    /// 打开内存增量（字节）：显示窗口前后 `phys_footprint` 差值。
    private(set) var memoryDeltaBytes = 0

    init(model: KeyboardModel, logEvents: KeyboardLogEvents, mode: M09TextMode, initialTextLength: Int,
         previousKeyWindow: NSWindow?, previousResponder: NSResponder?) {
        self.model = model
        self.logEvents = logEvents
        self.mode = mode
        self.initialTextLength = initialTextLength
        self.previousKeyWindow = previousKeyWindow
        self.previousResponder = previousResponder
    }

    /// 等待用户提交/取消。
    ///
    /// - Returns: 提交文本；取消返回 `nil`。
    /// - Throws: 无。
    /// - Note: 窗口由 Presenter 在调用本方法前显示；本方法只挂起 continuation，不阻塞事件循环。
    func waitForResult() async -> String? {
        await withCheckedContinuation { continuation in
            if finished { continuation.resume(returning: earlyResult); earlyResult = nil }
            else { self.continuation = continuation }
        }
    }

    /// 记录打开耗时与内存增量（由 Presenter 在显示窗口后调用）。
    ///
    /// - Parameters:
    ///   - latencyMs: 打开耗时（毫秒）。
    ///   - memoryDelta: 内存增量（字节）。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 仅赋值，不写日志。
    func recordOpenMetrics(latencyMs: Double, memoryDelta: Int) {
        openLatencyMs = latencyMs
        memoryDeltaBytes = memoryDelta
    }

    /// 记录打开日志（由 Presenter 在显示窗口后调用）。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 只写模式、遮挡标记、长度与耗时，不含明文。
    func logOpened() {
        logEvents.opened(mode: mode, initialLength: initialTextLength, openMs: openLatencyMs)
    }

    /// 把一个屏幕键盘动作喂给模型；提交/取消时结束会话。
    ///
    /// - Parameter action: 屏幕键盘动作。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 会话结束后到的动作被忽略（幂等）。
    func perform(_ action: ScreenKeyboardAction) {
        guard !finished else { return }
        if case .pagePrev = action {
            let effect = model.handle(action)
            logEvents.candidatePageChanged(secure: model.isSecure, page: model.candidatePage)
            apply(effect)
            return
        }
        if case .pageNext = action {
            let effect = model.handle(action)
            logEvents.candidatePageChanged(secure: model.isSecure, page: model.candidatePage)
            apply(effect)
            return
        }
        apply(model.handle(action))
    }

    /// 结束会话（窗口关闭时由 Presenter 兜底调用）。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；结束前写提交/取消日志（只记长度）。
    func cancelFromWindow() {
        finish(result: nil)
    }

    private func apply(_ effect: ScreenKeyboardEffect) {
        switch effect {
        case .changed:
            break
        case .commit(let text):
            finish(result: text)
        case .cancel:
            finish(result: nil)
        }
    }

    private func finish(result: String?) {
        guard !finished else { return }
        finished = true
        if let result {
            logEvents.committed(secure: model.isSecure, length: result.count)
        } else {
            logEvents.cancelled(secure: model.isSecure, length: model.text.count)
        }
        guard let continuation else { earlyResult = result; return }
        self.continuation = nil
        continuation.resume(returning: result)
    }
}

/// 屏幕键盘呈现器：实现 M13/M09 冻结的文字输入协议。
///
/// - Note: 在 App 启动时创建一次并复用（构造时加载拼音词表，约 380KB）；窗口与 SwiftUI 宿主只创建一次，
///   后续打开复用（首次打开前会预热）。打开期间通过 `handle(_:)` 接收手柄语义动作；关闭时恢复打开前的
///   key window 与 first responder。不修改系统设置、不抢全屏、不写 defaults；本类遵守“本地呈现”约束。
@MainActor
public final class ScreenKeyboardPresenter: NSObject, M09TextInputPresenting, NSWindowDelegate {
    /// 最近一次打开耗时（毫秒）：从设置根视图到窗口显示并完成首次布局。
    public private(set) var lastOpenLatencyMs: Double = 0
    /// 最近一次打开的内存增量（字节）：`task_vm_info.phys_footprint` 显示窗口前后差值。
    public private(set) var lastMemoryDeltaBytes = 0

    private let logEvents: KeyboardLogEvents
    private let pinyinTable: PinyinTable
    private var activeSession: KeyboardScreenSession?
    private var publishObstruction: (@MainActor (CGRect?) -> Void)?
    private var lastObstruction: CGRect?
    private weak var browserOwner: NSWindow?
    private func reportFrame() {
        guard let publishObstruction, let window, window.isVisible, activeSession != nil, lastObstruction != window.frame else { return }
        lastObstruction = window.frame; publishObstruction(window.frame)
    }
    public func windowDidMove(_ notification: Notification) { reportFrame() }
    public func windowDidResize(_ notification: Notification) { reportFrame() }
    public func windowDidChangeScreen(_ notification: Notification) {
        guard let browserOwner, let screen = browserOwner.screen, let window else { return }
        let target = Self.pageFrame(on:screen.visibleFrame,browser:publishObstruction != nil)
        if window.frame != target { window.setFrame(target,display:true) }
        reportFrame()
    }
    /// Global screen coordinates in AppKit points. Leave at least 50% of the actual caller's display for its page.
    static func pageFrame(on display:CGRect, browser:Bool) -> CGRect {
        if browser { return browserFrame(on:display) }
        let height = min(display.height, max(360,min(KeyboardDesign.panelMaxHeight, display.height * KeyboardDesign.panelHeightRatio)))
        return CGRect(x:display.minX,y:display.minY,width:display.width,height:height)
    }
    static func restoresOwner(active:Bool, keyboardIsKey:Bool, ownerVisible:Bool) -> Bool { active && keyboardIsKey && ownerVisible }
    static func browserFrame(on display: CGRect) -> CGRect {
        CGRect(x:display.minX, y:display.minY, width:display.width, height:min(KeyboardDesign.panelMaxHeight,floor(display.height * 0.5)))
    }
    private var window: KeyboardWindow?
    private var hostingView: NSHostingView<AnyView>?

    /// 创建呈现器。
    ///
    /// - Parameters:
    ///   - log: 日志接口；默认写 CoreKit 日志文件。
    ///   - table: 已加载的拼音词表；传 `nil` 时按 `environment` 定位并加载。
    ///   - environment: 环境变量表（用于定位词表，可用 `MT_M09_PINYIN_TABLE` 覆盖）。
    /// - Returns: 呈现器实例。
    /// - Throws: `MTError(code: .dependencyUnavailable)`：未传 `table` 且词表缺失/非法。
    /// - Note: 建议 App 启动时创建一次；`table` 已由其他路径加载时传入可避免重复解析 380KB JSON。
    ///   `NSApplication` 已存在时会同步预热隐藏窗口与 SwiftUI 宿主（约 10–30ms），让后续首次打开 <100ms。
    public init(log: any M09Logging = CoreKitM09Log(),
                table: PinyinTable? = nil,
                environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        self.logEvents = KeyboardLogEvents(log: log)
        if let table {
            self.pinyinTable = table
        } else {
            self.pinyinTable = try PinyinTable.load(environment: environment)
        }
        super.init()
        prewarm()
    }

    /// 当前是否已打开屏幕键盘。
    public var isPresenting: Bool { activeSession != nil }
    /// 屏幕键盘打开/关闭时的可选回调（`true`=会话已开始呈现，`false`=会话已结束）。
    ///
    /// - Note: 仅在真正建立/结束会话时触发；`present` 因已有会话/窗口不可用等提前失败时不会
    ///   误报 `false`。供 MTApp 在手机 `/api/state` 中及时广播 `keyboardOpen`。
    public var onPresentationChange: (@MainActor (Bool) -> Void)?
    private var keySince: TimeInterval?
    public func windowDidBecomeKey(_ notification: Notification) { keySince = ProcessInfo.processInfo.systemUptime }
    public func windowDidResignKey(_ notification: Notification) { keySince = nil; activeSession?.cancelFromWindow() }
    /// The focused keyboard child may retain app-wide shortcuts, but rejects stale edges.
    public func ownsKeyWindow(_ candidate: NSWindow, since timestamp: TimeInterval) -> Bool {
        activeSession != nil && window === candidate && candidate.isKeyWindow &&
            keySince.map { timestamp >= $0 } == true
    }
    public func handle(_ action: M09InputAction, at timestamp: TimeInterval) -> Bool {
        guard NSApp.isActive, window?.isKeyWindow == true, let keySince, timestamp >= keySince else { return false }
        return handle(action)
    }

    /// 预热窗口与 SwiftUI 宿主，把首次建窗/渲染成本提前到 App 启动阶段。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；`NSApplication` 尚未创建时跳过（在 `present` 首次调用时会再创建）。
    ///   MTApp 若在 App 对象创建前构造 Presenter，可在 `NSApplication.shared` 就绪后主动调用一次。
    public func prewarm() {
        guard NSApp != nil else { return }
        ensureWindow()
    }

    /// 唤起屏幕键盘并等待一次提交。
    ///
    /// - Parameters:
    ///   - initial: 初始文本；光标置于末尾。
    ///   - prompt: 面向用户的标题（中文）。
    ///   - mode: 输入模式；`.secure` 时关闭候选、掩码显示且日志只记长度。
    /// - Returns: 用户确认的文本；取消返回 `nil`。
    /// - Throws: 无。
    /// - Note: 必须在主线程调用。打开前保存 `NSApp.keyWindow` 与 first responder，关闭后恢复（回焦）。
    ///   同一实例同时只允许一个会话；已打开时再次调用直接返回 `nil`。
    public func present(initial: String, prompt: String, mode: M09TextMode) async -> String? {
        await presentSession(initial: initial, prompt: prompt, mode: mode, obstruction: nil)
    }

    /// Browser-only dock, never used for NAS passwords. Publish the actual ordered window frame
    /// and withdraw it on every exit; the web page owns scrolling and document identity checks.
    public func presentBrowser(initial: String, prompt: String, mode: M09TextMode,
                               onOcclusion: @escaping @MainActor (CGRect?) -> Void) async -> String? {
        guard NSApp?.isActive == true, NSApp?.keyWindow?.screen != nil else { return nil }
        return await presentSession(initial:initial, prompt:prompt, mode:mode, obstruction:onOcclusion)
    }
    /// A canvas doesn't expose existing text; forward explicit deletes without dismissing the dock.
    public func presentCanvas(prompt: String, onOcclusion: @escaping @MainActor (CGRect?) -> Void,
                              onBackspace: @escaping @MainActor () -> Void) async -> String? {
        guard NSApp?.isActive == true, let owner = NSApp?.keyWindow, owner.screen != nil else { return nil }
        return await presentSession(initial: "", prompt: prompt, mode: .text, obstruction: onOcclusion,
                                    onBoundaryDelete: { [weak self, weak owner] in
            guard let self, let owner, NSApp.isActive, self.window?.isKeyWindow == true,
                  self.browserOwner === owner, owner.isVisible else { return }
            onBackspace()
        })
    }

    private func presentSession(initial: String, prompt: String, mode: M09TextMode,
                                 obstruction: (@MainActor (CGRect?) -> Void)?,
                                 onBoundaryDelete: (() -> Void)? = nil) async -> String? {
        guard activeSession == nil, !Task.isCancelled else { return nil }
        ensureWindow()
        guard let window, let hostingView else { return nil }
        let previousKeyWindow = NSApp.keyWindow
        let previousResponder = previousKeyWindow?.firstResponder
        let model = KeyboardModel(table: pinyinTable)
        let seed = mode == .secure ? "" : initial
        model.loadInitial(text: seed, mode: mode)
        model.onBoundaryDelete = onBoundaryDelete
        let session = KeyboardScreenSession(model: model,
                                            logEvents: logEvents,
                                            mode: mode,
                                            initialTextLength: seed.count,
                                            previousKeyWindow: previousKeyWindow,
                                            previousResponder: previousResponder)
        activeSession = session
        onPresentationChange?(true)
        defer {
            activeSession = nil
            onPresentationChange?(false)
        }

        let memoryBefore = KeyboardMetrics.footprintBytes()
        let startTime = DispatchTime.now().uptimeNanoseconds
        let view = ScreenKeyboardView(model: model, prompt: prompt, compact: obstruction != nil) { [weak self] action in
            self?.activeSession?.perform(action)
        }
        window.secretEntry = mode == .secure
        window.sharingType = mode == .secure ? .none : .readOnly
        hostingView.rootView = AnyView(view)
        let display = Self.keyboardWindowFrame(on: previousKeyWindow?.screen)
        let frame = Self.pageFrame(on:display,browser:obstruction != nil)
        window.setFrame(frame, display: false)
        // A nested sheet is constrained by its parent's width; attach a display-sized child
        // above the actual originating window instead. This does not change display mode or Spaces.
        if let previousKeyWindow { previousKeyWindow.addChildWindow(window, ordered:.above) }
        window.setFrame(frame, display:false)
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000
        session.recordOpenMetrics(latencyMs: elapsed, memoryDelta: KeyboardMetrics.footprintBytes() - memoryBefore)
        session.logOpened()
        lastOpenLatencyMs = session.openLatencyMs
        lastMemoryDeltaBytes = session.memoryDeltaBytes

        browserOwner = previousKeyWindow
        publishObstruction = obstruction
        reportFrame()
        if obstruction != nil && !window.isKeyWindow { session.cancelFromWindow() }
        let result = await withTaskCancellationHandler { await session.waitForResult() } onCancel: {
            Task { @MainActor [weak session] in session?.cancelFromWindow() }
        }
        let returnFocus = Self.restoresOwner(active:NSApp.isActive, keyboardIsKey:window.isKeyWindow, ownerVisible:previousKeyWindow?.isVisible == true)
        browserOwner = nil; publishObstruction = nil; lastObstruction = nil
        previousKeyWindow?.removeChildWindow(window)
        model.loadInitial(text:"",mode:mode)
        window.secretEntry = false
        hideWindow()
        if returnFocus, previousKeyWindow?.isVisible == true {
            restoreFocus(previousKeyWindow: previousKeyWindow, previousResponder: previousResponder)
        }
        obstruction?(nil)
        return result
    }

    /// 把 M09 输入语义动作转发给正在打开的屏幕键盘。
    ///
    /// - Parameter action: 手柄/遥控语义动作。
    /// - Returns: `true` 表示键盘打开并消费了该动作；`false` 表示键盘未打开或该动作与键鼠无关。
    /// - Throws: 无。
    /// - Note: 映射见 `KeyboardInputMapping`：`.move`→焦点移动、`.confirm`→确认、`.back`→取消、
    ///   正式外壳单独路由物理 LB/RB（系统音量）；仅隔离旧输入源仍可传入 ±10000ms 候选翻页。
    ///   接线方式：MTApp 的手柄动作分发在键盘打开时先调用本方法，返回 true 则不再走导航。
    @discardableResult
    public func handle(_ action: M09InputAction) -> Bool {
        guard let session = activeSession else { return false }
        guard let screenAction = KeyboardInputMapping.screenAction(for: action) else { return false }
        session.perform(screenAction)
        return true
    }

    /// 直接向当前屏幕键盘会话发送键盘动作（供手机/远程输入桥使用）。
    ///
    /// - Parameter action: 屏幕键盘动作（`.navigate`/`.confirm`/`.cancel`/`.pagePrev`/`.pageNext`/
    ///   `.press`/`.insertText`/`.insertLiteral` 等）。
    /// - Returns: `true` 表示当前有打开的会话并已投递；`false` 表示键盘未打开。
    /// - Throws: 无。
    /// - Note: 与 `handle(_ action: M09InputAction)` 的区别：不做 `ownsKeyWindow` 检查与
    ///   `M09InputAction` 映射，调用方已完成映射并在 `isPresenting` 时调用；与物理手柄的
    ///   `handle(_:at:)` 并行互不影响。会话在 commit/cancel 后已结束时的迟到动作被忽略（幂等），
    ///   仍返回 `true`（键盘在动作投递时仍呈现）。
    @discardableResult
    public func perform(_ action: ScreenKeyboardAction) -> Bool {
        guard let session = activeSession else { return false }
        session.perform(action)
        return true
    }

    // MARK: - 窗口与焦点

    private func ensureWindow() {
        guard window == nil else { return }
        let frame = Self.keyboardWindowFrame()
        let window = KeyboardWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.isOpaque = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.keyboardAction = { [weak self] in self?.activeSession?.perform($0) }
        window.cancelSession = { [weak self] in self?.activeSession?.cancelFromWindow() }
        let hosting = NSHostingView(rootView: AnyView(KeyboardIdleView()))
        hosting.sizingOptions = []
        window.contentView = hosting
        self.window = window
        self.hostingView = hosting
    }

    private func hideWindow() {
        guard let window, let hostingView else { return }
        window.orderOut(nil)
        // 释放上一次会话的模型引用，避免关闭后继续占用内存；宿主对象保留用于下次复用。
        hostingView.rootView = AnyView(KeyboardIdleView())
    }

    private func restoreFocus(previousKeyWindow: NSWindow?, previousResponder: NSResponder?) {
        guard let previousKeyWindow else { return }
        previousKeyWindow.makeKey()
        if let previousResponder {
            previousKeyWindow.makeFirstResponder(previousResponder)
        }
    }

    /// 计算底部面板窗口位置：屏幕可见区域底部，全宽。
    ///
    /// - Returns: 无边框窗口 frame。
    /// - Throws: 无。
    /// - Note: 不修改屏幕分辨率/镜像等系统显示设置。
    private static func keyboardWindowFrame(on screen: NSScreen? = nil) -> NSRect {
        let fallback = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        return (screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? fallback
    }

    /// 窗口被关闭时的兜底结束路径（正常流程不会走到）。
    ///
    /// - Parameter notification: 关闭通知。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 只结束当前会话；窗口本身复用，不释放。
    public func windowWillClose(_ notification: Notification) {
        activeSession?.cancelFromWindow()
    }
}

/// 键盘窗口空闲态占位视图。
///
/// - Note: 会话结束后把宿主根视图换成它，释放对上一份模型的引用；几乎无渲染成本。
private struct KeyboardIdleView: View {
    var body: some View {
        Color.clear
    }
}
