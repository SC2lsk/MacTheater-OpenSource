// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: HomeReturnReceipt.swift
// 责任: 把「回家请求受理 / 首页路由发布 / 影院窗口可见可输入 / 媒体清理」拆成四个独立事实。
// 任一段都不能替代另一段：routePublished 不等于 homeVisible，homeVisible 不等于媒体已停。
import Foundation

public struct HomeReturnReceipt: Equatable, Sendable {
    /// 返回未完成的原因。多个原因可同时存在；不猜测、不关闭用户的系统弹窗或未保存表单。
    public enum Block: String, Equatable, Sendable, CaseIterable {
        case standby
        case sheet
        case modal
        case exitInProgress
        case closing
        case windowNotReady
        case windowNotVisible
        case windowNotKey
        case appInactive
        case homeNotShown
        case returning
        case noGame

        public var label: String {
            switch self {
            case .standby: "投影未连接或已待机"
            case .sheet: "窗口上还有待处理的弹窗"
            case .modal: "有模态窗口占用输入"
            case .exitInProgress: "正在处理退出流程"
            case .closing: "影院正在关闭"
            case .windowNotReady: "影院窗口尚未就绪"
            case .windowNotVisible: "影院窗口不可见（可能被最小化或遮挡）"
            case .windowNotKey: "影院窗口未取得键盘焦点（管理窗口或其它窗口仍在前面）"
            case .appInactive: "影院未在前台"
            case .homeNotShown: "首页尚未显示（仍有覆盖层或旧页面）"
            case .returning: "已有一个返回请求正在处理"
            case .noGame: "当前没有正在进行的游戏会话"
            }
        }

        /// 短暂状态：继续等待（不超过窗口等待时限）可能自行消失。其余需要用户先处理，不空等。
        public var isTransient: Bool {
            switch self {
            case .windowNotVisible, .windowNotKey, .appInactive, .homeNotShown: true
            default: false
            }
        }
    }

    /// 旧页媒体清理的独立结果。pending / timedOut 都**不是**「已停止」。
    public enum MediaCleanup: String, Equatable, Sendable {
        case none
        case pending
        case done
        case timedOut
    }

    public var requestAccepted: Bool
    public var routePublished: Bool
    public var homeVisible: Bool
    public var inputAvailable: Bool
    public var blockedBy: [Block]
    public var mediaCleanup: MediaCleanup

    public init(requestAccepted: Bool = false, routePublished: Bool = false,
                homeVisible: Bool = false, inputAvailable: Bool = false,
                blockedBy: [Block] = [], mediaCleanup: MediaCleanup = .none) {
        self.requestAccepted = requestAccepted
        self.routePublished = routePublished
        self.homeVisible = homeVisible
        self.inputAvailable = inputAvailable
        self.blockedBy = blockedBy
        self.mediaCleanup = mediaCleanup
    }

    /// 首页已可交互（不含媒体清理这一独立事实）。
    public var homeReady: Bool {
        requestAccepted && routePublished && homeVisible && inputAvailable && blockedBy.isEmpty
    }

    /// 媒体清理已经确认：`none` = 没有旧媒体要清理；`done` = 已确认清理完成。
    public var mediaConfirmed: Bool { mediaCleanup == .none || mediaCleanup == .done }

    /// 首页可交互且媒体清理已确认——两者都成立才可称全部收尾。
    public var fullySettled: Bool { homeReady && mediaConfirmed }

    public var blockedMessage: String? {
        guard !blockedBy.isEmpty else { return nil }
        return "返回待完成：" + blockedBy.map(\.label).joined(separator: "；") + "。"
    }

    /// 只有清理超时才是告警；pending 只是「未确认」，不写成已停。
    public var cleanupWarning: String? {
        mediaCleanup == .timedOut ? "媒体清理超时：旧页面尚未关闭，媒体可能仍在播放。" : nil
    }

    public var cleanupNote: String? {
        mediaCleanup == .pending ? "旧页媒体仍在清理中，尚未确认停止。" : nil
    }

    public var userMessage: String? { blockedMessage ?? cleanupWarning }

    public static func rejected(_ blocks: [Block], media: MediaCleanup = .none) -> HomeReturnReceipt {
        HomeReturnReceipt(requestAccepted: false, routePublished: false, homeVisible: false,
                          inputAvailable: false, blockedBy: blocks, mediaCleanup: media)
    }

    public static func rejected(_ block: Block, media: MediaCleanup = .none) -> HomeReturnReceipt {
        rejected([block], media: media)
    }

    public func with(media: MediaCleanup) -> HomeReturnReceipt {
        var copy = self
        copy.mediaCleanup = media
        return copy
    }
}

/// 窗口与挂载状态的一次只读采样。`HomeReturnGate.evaluate` 只依据它，不读 AppKit 单例，
/// 因而同一套判定可以在假时钟/假窗口测试里复用。
public struct HomeReturnObservation: Equatable, Sendable {
    public var hasWindow: Bool
    public var hasWorkspace: Bool
    public var windowVisible: Bool
    public var windowKey: Bool
    public var appActive: Bool
    public var sheetAttached: Bool
    public var modalPresented: Bool
    public var standby: Bool
    public var exitInProgress: Bool
    public var closing: Bool
    public var showingHome: Bool
    public var coversPage: Bool
    public var mediaCleanup: HomeReturnReceipt.MediaCleanup

    public init(hasWindow: Bool = true, hasWorkspace: Bool = true,
                windowVisible: Bool = true, windowKey: Bool = true, appActive: Bool = true,
                sheetAttached: Bool = false, modalPresented: Bool = false,
                standby: Bool = false, exitInProgress: Bool = false, closing: Bool = false,
                showingHome: Bool = true, coversPage: Bool = false,
                mediaCleanup: HomeReturnReceipt.MediaCleanup = .none) {
        self.hasWindow = hasWindow
        self.hasWorkspace = hasWorkspace
        self.windowVisible = windowVisible
        self.windowKey = windowKey
        self.appActive = appActive
        self.sheetAttached = sheetAttached
        self.modalPresented = modalPresented
        self.standby = standby
        self.exitInProgress = exitInProgress
        self.closing = closing
        self.showingHome = showingHome
        self.coversPage = coversPage
        self.mediaCleanup = mediaCleanup
    }
}

public enum HomeReturnGate {
    /// 由采样得到回执。请求是否受理取决于硬阻塞；路由/可见/可输入逐层成立，缺哪层写哪层原因。
    public static func evaluate(_ o: HomeReturnObservation) -> HomeReturnReceipt {
        var blocks: [HomeReturnReceipt.Block] = []
        if o.standby { blocks.append(.standby) }
        if o.sheetAttached { blocks.append(.sheet) }
        if o.modalPresented { blocks.append(.modal) }
        if o.exitInProgress { blocks.append(.exitInProgress) }
        if o.closing { blocks.append(.closing) }
        if !o.hasWindow || !o.hasWorkspace { blocks.append(.windowNotReady) }
        guard blocks.isEmpty else {
            return HomeReturnReceipt(requestAccepted: false, routePublished: false, homeVisible: false,
                                     inputAvailable: false, blockedBy: blocks, mediaCleanup: o.mediaCleanup)
        }
        let route = o.showingHome && !o.coversPage
        if !route { blocks.append(.homeNotShown) }
        let visible = route && o.windowVisible
        if route && !o.windowVisible { blocks.append(.windowNotVisible) }
        var input = false
        if visible {
            if !o.appActive { blocks.append(.appInactive) }
            else if !o.windowKey { blocks.append(.windowNotKey) }
            else { input = true }
        }
        return HomeReturnReceipt(requestAccepted: true, routePublished: route,
                                 homeVisible: visible, inputAvailable: input,
                                 blockedBy: blocks, mediaCleanup: o.mediaCleanup)
    }
}

/// 回家相关的可测试参数。默认值与 RFC 0004 的建议一致：热返回显示等待 2 秒、清理每项 5 秒、
/// 启动身份确认 15 秒。
public struct HomeReturnTiming: Equatable, Sendable {
    public var keyWindowTimeout: Duration
    public var cleanupTimeout: Duration
    public var pollInterval: Duration
    public var launchTimeout: Duration

    public init(keyWindowTimeout: Duration = .seconds(2), cleanupTimeout: Duration = .seconds(5),
                pollInterval: Duration = .milliseconds(25), launchTimeout: Duration = .seconds(15)) {
        self.keyWindowTimeout = keyWindowTimeout
        self.cleanupTimeout = cleanupTimeout
        self.pollInterval = pollInterval
        self.launchTimeout = launchTimeout
    }
}

/// 首页可交互的等待：假时钟可测的纯状态机。只有短暂阻塞才继续等；硬阻塞立刻返回原因。
public struct HomeReturnWait: Equatable, Sendable {
    public enum Result: Equatable, Sendable {
        case ready(HomeReturnReceipt)
        case waiting(HomeReturnReceipt)
        case blocked(HomeReturnReceipt)
        case expired(HomeReturnReceipt)
    }

    public let startedAt: ContinuousClock.Instant
    public let timeout: Duration

    public init(startedAt: ContinuousClock.Instant, timeout: Duration) {
        self.startedAt = startedAt
        self.timeout = timeout
    }

    public var deadline: ContinuousClock.Instant { startedAt + timeout }

    public func poll(_ observation: HomeReturnObservation, now: ContinuousClock.Instant) -> Result {
        let receipt = HomeReturnGate.evaluate(observation)
        if receipt.homeReady { return .ready(receipt) }
        if receipt.blockedBy.contains(where: { !$0.isTransient }) { return .blocked(receipt) }
        return now >= deadline ? .expired(receipt) : .waiting(receipt)
    }
}

/// 一次游戏返回的结果：`homeReady` 只说首页可交互；`mediaConfirmed` 单说媒体清理。
/// 两个都成立才是 `fullySettled`。不存在一个把两者混在一起的裸 Bool「成功」。
public enum GameReturnGameState: String, Equatable, Sendable {
    case noGame
    case detached
    case stillAttached
}

public struct GameReturnOutcome: Equatable, Sendable {
    public let receipt: HomeReturnReceipt
    public let game: GameReturnGameState

    public init(receipt: HomeReturnReceipt, game: GameReturnGameState) {
        self.receipt = receipt
        self.game = game
    }

    public var homeReady: Bool { receipt.homeReady }
    public var mediaConfirmed: Bool { receipt.mediaConfirmed }
    public var fullySettled: Bool { receipt.fullySettled }
    public var feedback: String? { receipt.userMessage }
}

/// ShellApp 注入给管理窗口/游戏协调者的回家入口：带参数、返回完整回执。
public typealias HomeReturnHandler = @MainActor (HomeReturnTiming) async -> HomeReturnReceipt

/// 旧页媒体清理的句柄：同步有 `mediaCleanup` 回执字段，异步可查询/等待。
/// 超时只说明「未确认」；清理任务仍会继续，迟到完成会再翻成 `.done`。
@MainActor public final class HomeMediaCleanup {
    public private(set) var state: HomeReturnReceipt.MediaCleanup = .pending
    public var onChange: (@MainActor (HomeReturnReceipt.MediaCleanup) -> Void)?

    private var timeoutHandler: (@MainActor () -> Void)?
    private var timeoutFired = false
    private var closeTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(timeout: Duration, timeoutHandler: (@MainActor () -> Void)? = nil,
                close: @escaping @MainActor () async -> Void) {
        self.timeoutHandler = timeoutHandler
        closeTask = Task { @MainActor [weak self] in
            await close()
            self?.complete()
        }
        watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.expire()
        }
    }

    private func complete() {
        guard state != .done else { return }
        state = .done
        watchdog?.cancel(); watchdog = nil
        onChange?(state)
        resumeWaiters()
    }

    private func expire() {
        guard state == .pending else { return }
        state = .timedOut
        onChange?(state)
        if !timeoutFired { timeoutFired = true; timeoutHandler?() }
        resumeWaiters()
    }

    /// 第一个终态：`.done`（已确认清理完成）或 `.timedOut`（到时限仍未确认；之后可能迟到完成）。
    public func settled() async -> HomeReturnReceipt.MediaCleanup {
        if state == .pending {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiters.append(continuation)
            }
        }
        return state
    }

    /// 等到旧资源真正关闭（可能晚于超时）。这不是「按时收尾成功」的证据。
    public func completion() async {
        await closeTask?.value
    }

    private func resumeWaiters() {
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}
