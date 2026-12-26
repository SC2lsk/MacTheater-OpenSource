// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ContractKit
import Foundation
import M09Input
import M13Shell

/// One ordered M09 callback, one reader, bounded memory. Overflow invalidates the ENTIRE
/// queued batch; never let a dropped release authorize a hold. Keyboard fallback survives.
final class ShellMailbox: @unchecked Sendable {
    private let lock = NSLock(); private var queue: [CinemaShellInput] = [], stopped = false
    private var waiter: CheckedContinuation<CinemaShellInput?, Never>?
    private var foregroundSince: TimeInterval?
    private var menuHeld = false, confirmHeld = false
    func focus(_ active: Bool) { lock.withLock {
        guard !stopped, active != (foregroundSince != nil) else { return }
        if active { foregroundSince = ProcessInfo.processInfo.systemUptime }
        else { foregroundSince = nil; menuHeld = false; confirmHeld = false; queue = [.cancelHolds]; if let waiter { self.waiter = nil; queue.removeAll(); waiter.resume(returning:.cancelHolds) } }
    } }
    private var shoulderEpoch: UInt64 = 0
    func shoulderTicket() -> UInt64? { lock.withLock { stopped ? nil : shoulderEpoch } }
    func revokeShoulders() { lock.withLock { shoulderEpoch &+= 1 } }
    func validShoulder(_ ticket:UInt64) -> Bool { lock.withLock { !stopped && shoulderEpoch == ticket } }
    func accepts(_ timestamp:TimeInterval) -> Bool { lock.withLock { !stopped && foregroundSince.map { timestamp >= $0 } == true } }
    func next() async -> CinemaShellInput? {
        await withTaskCancellationHandler { await withCheckedContinuation { c in lock.withLock {
            if !queue.isEmpty { c.resume(returning:queue.removeFirst()) }
            else if stopped || Task.isCancelled { c.resume(returning:nil) } else { waiter = c }
        } } } onCancel: { [weak self] in self?.finish() }
    }
    func send(_ event: CinemaShellInput, at: TimeInterval) { lock.withLock {
        guard !stopped, let since = foregroundSince, at >= since else { return }
        switch event {
        case .menuDown: guard !menuHeld else { return }; menuHeld = true
        case .confirmDown: guard !confirmHeld else { return }; confirmHeld = true
        case .menuUp: guard menuHeld else { return }; menuHeld = false
        case .confirmUp: guard confirmHeld else { return }; confirmHeld = false
        case .cancelHolds: menuHeld = false; confirmHeld = false
        default: break
        }
        if let waiter { self.waiter = nil; waiter.resume(returning:event) }
        else if case .stick = event, case .stick? = queue.last { queue[queue.count - 1] = event }
        else if queue.count < 64 { queue.append(event) }
        else { queue = [.cancelHolds]; stopped = true }
    } }
    func finish() { lock.withLock { stopped = true; queue = [.cancelHolds]; if let waiter { self.waiter = nil; queue.removeAll(); waiter.resume(returning:.cancelHolds) } } }
}

@MainActor protocol ManagementPadWindow: AnyObject {
    var padFocusSince: TimeInterval? { get }
    func handlePad(_ key: NASLoginPanel.PadKey)
}

final class WorkspaceGamepad: MTTextInputPresenting {
    let stream: AsyncStream<CinemaShellInput>, alerts: AsyncStream<MTAlert>
    private let source: GamepadInputSource, mailbox: ShellMailbox
    private let finishSideChannels: @Sendable () -> Void
    @MainActor private var keyboard: ScreenKeyboardPresenter?
    /// 屏幕键盘打开/关闭回调（由 main.swift 接上手机状态广播）。
    @MainActor var onKeyboardVisibilityChange: (@MainActor (Bool) -> Void)?
    private enum OverlayEvent: Sendable { case action(M09InputAction), shoulder(M09Shoulder, UInt64), cancel }
    private let onSystemVolumeStep: @MainActor @Sendable (Int, ContinuousClock.Instant) async -> Void
    @MainActor private weak var focusedOwner: NSWindow?
    @MainActor private var boundary = ProcessInfo.processInfo.systemUptime
    @MainActor init(backend: any GamepadBackend, mapping: GamepadMapping,
                    onSystemVolumeStep: @escaping @MainActor @Sendable (Int, ContinuousClock.Instant) async -> Void = { _,_ in }) {
        self.onSystemVolumeStep = onSystemVolumeStep
        let m = ShellMailbox(); mailbox = m; stream = AsyncStream(unfolding: { await m.next() })
        let a = AsyncStream<MTAlert>.makeStream(bufferingPolicy: .bufferingNewest(8)); alerts = a.stream
        let aux = AsyncStream<(OverlayEvent, TimeInterval)>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let source = GamepadInputSource(backend:backend,mapping:mapping); self.source = source
        let statuses = source.statuses()
        let statusTask = Task {
            for await status in statuses {
                if case .disconnected = status {
                    a.continuation.yield(MTAlert(id: UUID().uuidString, severity: .warn, code: "MT-09-001", title: "手柄已断开", detail: "可用键盘方向键与回车继续操作。", surface: .toast, dedupeKey: "MT-09-001", ttlSec: 5))
                }
            }
        }
        // Weak capture is set only after all stored properties have been initialized.
        finishSideChannels = { aux.continuation.finish(); statusTask.cancel(); a.continuation.finish() }
        Task { @MainActor [weak self] in
            for await (event, timestamp) in aux.stream {
                guard !Task.isCancelled, let self else { return }
                switch event {
                case .action(let action): routeOverlay(action, at: timestamp)
                case .shoulder(let side, let ticket): await routeShoulder(side, at: timestamp, ticket:ticket)
                case .cancel: boundary = max(boundary,timestamp)
                }
            }
        }
        if source.installShellHandler({ e, t in
            switch e {
            case .action(let action): m.send(.event(Self.semantic(action)),at:t); aux.continuation.yield((.action(action),t))
            case .leftStickClick: m.send(.browserKeyboard, at: t)
            case .rightStickClick: m.send(.browserFullscreen, at: t)
            case .stick(let x, let y): m.send(.stick(x: x, y: y), at: t)
            case .stickMove(let action):
                m.send(.stickMove(Self.semantic(action)), at: t); aux.continuation.yield((.action(action), t))
            case .trigger(let side, let mapped):
                m.send(.trigger(side == .left ? .up : .down, fallback: mapped.map(Self.semantic)), at:t)
                if let mapped { aux.continuation.yield((.action(mapped),t)) }
            case .shoulder(let side): if let ticket = m.shoulderTicket() { aux.continuation.yield((.shoulder(side,ticket),t)) }
            case .confirm(let down): m.send(down ? .confirmDown : .confirmUp,at:t); if down { aux.continuation.yield((.action(.confirm),t)) }
            case .menu(let down): m.send(down ? .menuDown : .menuUp,at:t)
            case .cancel: m.revokeShoulders(); m.send(.cancelHolds,at:t); aux.continuation.yield((.cancel,t))
            }
        }) { source.start() } else { m.finish() }
    }
    @MainActor private var lastShoulderTime:TimeInterval = -.infinity
    @MainActor private func routeShoulder(_ side:M09Shoulder, at t:TimeInterval, ticket:UInt64) async {
        let now = ContinuousClock.now, age = ProcessInfo.processInfo.systemUptime - t
        guard t > lastShoulderTime, age >= 0, age <= 0.400 else { return }; lastShoulderTime = t
        guard mailbox.validShoulder(ticket), t >= boundary, let app = NSApp, app.isActive, let owner = app.keyWindow,
              owner.isKeyWindow, owner.isVisible, !owner.isMiniaturized else { return }
        if let keyboard, keyboard.isPresenting {
            // The focused keyboard child may edit text, but it does not take the app's volume shortcut.
            guard keyboard.ownsKeyWindow(owner, since: t), let parent = owner.parent,
                  parent.isVisible, parent.attachedSheet == nil,
                  app.modalWindow == nil || app.modalWindow === parent else { return }
        } else if let nas = owner.delegate as? NASLoginPanel {
            guard app.modalWindow == nil || app.modalWindow === owner,
                  owner.attachedSheet == nil, let since = nas.padFocusSince, t >= since else { return }
        } else {
            guard app.modalWindow == nil || app.modalWindow === owner,
                  focusedOwner === owner, owner.attachedSheet == nil, mailbox.accepts(t) else { return }
        }
        guard mailbox.validShoulder(ticket) else { return }
        await onSystemVolumeStep(side == .left ? -1 : 1, now - .seconds(age))
    }
    @MainActor private func routeOverlay(_ action: M09InputAction, at timestamp: TimeInterval) {
        guard let app = NSApp, app.isActive else { return }
        if let keyboard, keyboard.isPresenting {
            if keyboard.handle(action, at: timestamp) { source.pulse(action == .confirm ? .confirm : .selection) }
            return
        }
        let management = app.keyWindow?.delegate as? any ManagementPadWindow
        let panel = app.keyWindow?.delegate as? NASLoginPanel
        guard let since = management?.padFocusSince ?? panel?.padFocusSince, timestamp >= since else { return }
        let key: NASLoginPanel.PadKey
        switch action {
        case .move(.up): key = .previous
        case .move(.down): key = .next
        case .move(.left): key = .left
        case .move(.right): key = .right
        case .confirm: key = .confirm
        case .back: key = .back
        default: return
        }
        if let management { management.handlePad(key); return }
        panel?.handlePad(key) { [weak self] initial, prompt, secure in
            await self?.present(initial:initial, prompt:prompt, secure:secure)
        }
    }
    @MainActor func presentCanvas(prompt: String, onOcclusion: @escaping @MainActor (CGRect?) -> Void,
                                  onBackspace: @escaping @MainActor () -> Void) async -> String? {
        guard let app = NSApp, app.isActive, app.keyWindow != nil else { return nil }
        guard let keyboard = ensureKeyboard(), !keyboard.isPresenting else { return nil }
        boundary = ProcessInfo.processInfo.systemUptime
        defer { boundary = ProcessInfo.processInfo.systemUptime }
        return await keyboard.presentCanvas(prompt: prompt, onOcclusion: onOcclusion, onBackspace: onBackspace)
    }
    @MainActor func presentBrowser(initial: String, prompt: String, mode: MTTextInputMode, secure: Bool = false,
                                   onOcclusion: @escaping @MainActor (CGRect?) -> Void) async -> String? {
        guard let app = NSApp, app.isActive, app.keyWindow != nil else { return nil }
        guard let keyboard = ensureKeyboard(), !keyboard.isPresenting else { return nil }
        boundary = ProcessInfo.processInfo.systemUptime
        defer { boundary = ProcessInfo.processInfo.systemUptime }
        let keyboardMode: M09TextMode = secure ? .secure : (mode == .number ? .number : .text)
        return await keyboard.presentBrowser(initial:secure ? "" : initial, prompt:prompt, mode:keyboardMode,
                                              onOcclusion:onOcclusion)
    }
    @MainActor func present(initial: String, prompt: String, mode: MTTextInputMode) async -> String? {
        await edit(initial, prompt, mode == .number ? .number : .text)
    }
    @MainActor func present(initial: String, prompt: String, secure: Bool = false) async -> String? {
        await edit(secure ? "" : initial, prompt, secure ? .secure : .literal)
    }
    @MainActor private func edit(_ initial: String, _ prompt: String, _ mode: M09TextMode) async -> String? {
        guard let app = NSApp, app.isActive, app.keyWindow != nil else { return nil }
        guard let keyboard = ensureKeyboard(), !keyboard.isPresenting else { return nil }
        boundary = ProcessInfo.processInfo.systemUptime
        defer { boundary = ProcessInfo.processInfo.systemUptime }
        return await keyboard.present(initial:initial, prompt:prompt, mode:mode)
    }
    @MainActor func focus(_ active:Bool) { focusedOwner = active ? NSApp?.keyWindow : nil; mailbox.focus(active) }

    // MARK: - 屏幕键盘远程桥（手机输入 → 当前键盘会话）

    /// 屏幕键盘当前是否正在呈现（供 `RemoteKeyboardBridge.isPresenting` 查询）。
    @MainActor var isScreenKeyboardPresenting: Bool { keyboard?.isPresenting ?? false }

    /// 把手机来源的键盘意图映射为 `ScreenKeyboardAction` 并交给当前键盘会话。
    ///
    /// - Parameter intent: `RemoteKeyboardInput` 映射后的键盘意图。
    /// - Returns: `true` 表示键盘打开并已投递；`false` 表示键盘未打开。
    /// - Note: 映射与物理手柄 `KeyboardInputMapping` 对齐：move→navigate、confirm→confirm、
    ///   submit→`press("submit")`（提交当前缓冲并关闭）、cancel→cancel、pagePrev/pageNext→候选翻页、
    ///   delete→`press("delete")`；`edit` 先做 `0...128` 次退格，文本非空时用 `.insertLiteral` 字面插入
    ///   （不走拼音组合）并 `.press("submit")` 提交键盘，文本为空只退格不提交。
    ///   不改动物理手柄 `routeOverlay` 的既有路径。
    @MainActor @discardableResult
    func performRemoteKeyboard(_ intent: RemoteKeyboardIntent) -> Bool {
        guard let keyboard, keyboard.isPresenting else { return false }
        switch intent {
        case .move(let direction):
            return keyboard.perform(.navigate(Self.m09Direction(direction)))
        case .confirm:
            return keyboard.perform(.confirm)
        case .submit:
            return keyboard.perform(.press("submit"))
        case .cancel:
            return keyboard.perform(.cancel)
        case .pagePrev:
            return keyboard.perform(.pagePrev)
        case .pageNext:
            return keyboard.perform(.pageNext)
        case .delete:
            return keyboard.perform(.press("delete"))
        case .edit(let text, let backspaces):
            let count = min(max(backspaces, 0), RemoteKeyboardInput.maxBackspaces)
            var performed = true
            for _ in 0..<count where performed {
                performed = keyboard.perform(.press("delete"))
            }
            guard performed, !text.isEmpty else { return performed }
            // 手机「发送文字」：字面插入后提交当前缓冲，键盘关闭、文本回到输入目标；不进入拼音组合。
            performed = keyboard.perform(.insertLiteral(text))
            if performed { performed = keyboard.perform(.press("submit")) }
            return performed
        }
    }

    /// 懒创建屏幕键盘呈现器，并把打开/关闭回调接到 `onKeyboardVisibilityChange`。
    @MainActor private func ensureKeyboard() -> ScreenKeyboardPresenter? {
        if keyboard == nil {
            keyboard = try? ScreenKeyboardPresenter()
            keyboard?.onPresentationChange = { [weak self] presenting in
                self?.onKeyboardVisibilityChange?(presenting)
            }
        }
        return keyboard
    }

    private static func m09Direction(_ direction: MTDirection) -> M09Direction {
        switch direction {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        }
    }

    func close() { mailbox.finish(); source.close(); finishSideChannels() }
    deinit { close() }

    /// 1.5.1：AI 的 gamepad 工具入口。按名称找物理键，交给 M09 输入源走真实手柄同一路径
    /// （当前映射、shell 握手/按住、方向重复、音量/LT/RT 行为都一致）。
    @discardableResult
    func simulate(buttonName: String) -> Bool {
        guard let button = GamepadButton(rawValue: buttonName) else { return false }
        return source.simulatePress(button)
    }

    static func semantic(_ a: M09InputAction) -> MTInputEvent {
        switch a {
        case .move(let d): switch d { case .up: .move(.up); case .down: .move(.down); case .left: .move(.left); case .right: .move(.right) }
        case .confirm: .confirm; case .back: .back; case .menu: .menu; case .playPause: .playPause; case .stop: .stop
        case .seek(let ms): .seek(deltaMs:ms); case .subtitle: .subtitle; case .audioTrack: .audioTrack
        case .openSettings: .openSettings; case .volumeDelta(let delta): .volumeDelta(delta)
        }
    }
}
