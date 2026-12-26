// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import ContractKit
import CoreKit

/// The product supplies the browser lazily. M13 does not depend on WebKit or M08.
public typealias MTBrowserFactory = @MainActor (URL?, @escaping @MainActor () -> Void) throws -> MTBrowserPage

/// 快捷菜单「当前场景」二级菜单里的浏览器操作。
///
/// 1005 起浏览器不再有独立菜单：上一页/刷新/下一页/起始页/关闭网页/屏幕键盘都从
/// 设置键快捷菜单的「浏览器功能」进入，网站与收藏也在同一个二级菜单里管理。
public enum MTBrowserCommand: Sendable, Equatable {
    /// 后退一页网页历史。
    case back
    /// 前进一页网页历史。
    case forward
    /// 刷新当前网页。
    case reload
    /// 1004.1 遗留：只清当前网站缓存并重新载入。1005 根因修复后由 1005 快捷菜单移除；
    /// 保留枚举值只为让旧测试/旧调用方在迁移期编译，正式 UI 不再使用。
    case clearSiteCache
    /// 返回浏览器起始页，保留后退记录。
    case startPage
    /// 关闭当前网页并清空前进/后退记录，回到起始页。
    case closePage
    /// 呼出屏幕键盘，把输入作为按键/文本事件送给网页（Unity/画布等没有 DOM 输入框的页面）。
    case openAddress, summonKeyboard
    /// 切换本次浏览器会话的“禁用 B 键后退”（重新打开浏览器或再次切换后恢复）。
    case toggleBackButton
    /// 1004.1 遗留：打开独立网站管理面板。1005 由快捷菜单的网站与收藏二级菜单取代。
    case sitePanel
}

/// 快捷菜单「网站与收藏」里的一行。
public struct MTBrowserLink: Sendable, Equatable, Identifiable {
    public let url: URL
    public let title: String
    public var id: String { url.absoluteString }

    public init(url: URL, title: String) {
        self.url = url
        self.title = title
    }
}

/// 当前网页与收藏/固定状态的快照，用于渲染快捷菜单的网站与收藏二级菜单。
public struct MTBrowserSiteSnapshot: Sendable, Equatable {
    /// 当前 http(s) 网页；起始页、内建页或没有页面时为 `nil`。
    public let current: MTBrowserLink?
    public let isFavorite: Bool
    public let isPinned: Bool
    public let favorites: [MTBrowserLink]
    public let pinned: [MTBrowserLink]

    public init(current: MTBrowserLink?, isFavorite: Bool, isPinned: Bool,
                favorites: [MTBrowserLink], pinned: [MTBrowserLink]) {
        self.current = current
        self.isFavorite = isFavorite
        self.isPinned = isPinned
        self.favorites = favorites
        self.pinned = pinned
    }

    public static let empty = MTBrowserSiteSnapshot(current: nil, isFavorite: false, isPinned: false,
                                                    favorites: [], pinned: [])
}

/// 1.5.0.18：`get_browser_state` 的只读白名单快照。只含页面级元数据，绝不包含页面正文。
public struct MTBrowserPageState: Sendable, Equatable {
    public let url: String?
    public let title: String
    public let isLoading: Bool
    public let canGoBack: Bool
    public init(url: String?, title: String, isLoading: Bool, canGoBack: Bool) {
        self.url = url; self.title = title; self.isLoading = isLoading; self.canGoBack = canGoBack
    }
}

/// One browser route in the existing cinema window, with exactly one input consumer.
@MainActor public final class MTBrowserPage {
    let view: AnyView
    let handle: @MainActor (MTInputEvent) async -> Bool
    /// Phone text uses the browser's native keyboard/typeText path, never global CGEvent.
    let insertRemoteText: @MainActor (String, Int, Bool) async -> Bool
    /// 1.5.0.16：AI / 合成键盘在浏览器内的专用通道（keyCode + characters）。AI 的 press 必须
    /// 送到网页，不能 post 进 `KeyboardInputSource` 被当成外壳 `.back`（Escape 无历史时
    /// 会 `exitRequested`→`leaveBrowser` 退回主界面）。`CinemaBrowserRoute` 用真实 AppKit
    /// 按键送到 WKWebView；返回是否已送达网页。默认 no-op（旧夹具不提供此通道）。
    let pressWebKey: @MainActor (UInt16, String) async -> Bool
    /// 手机来源交互标记（1.3.8 缺陷一）：手机点按/确认/触摸板点击落到网页输入框或画布输入时，
    /// 只聚焦字段并抑制 Mac 屏幕键盘，随后由手机文本框经 `remoteText`/`pressEnter` 转发文字。
    /// 由 CinemaBrowserRoute 绑定到 `BrowserController.noteRemoteInteraction()`；默认 no-op。
    let markRemoteInteractionAction: @MainActor () -> Void
    /// 手机点按（tap）交给浏览器：`point` 是影院内容区的**左下原点逻辑点**（`RemoteGesture.point`
    /// 的结果，尺寸对应目标窗口 contentView bounds；不是 flipped contentView 的顶左坐标）。
    /// 由 CinemaBrowserRoute 注入：按 `contentView.isFlipped` 换算为网页视口点、把虚拟光标移到
    /// 该点并触发 A；未处理（如点在浏览器 chrome 上）返回 false，Router 不回落原生点击。
    let tap: @MainActor (CGPoint, NSWindow) async -> Bool
    /// 1.3.6 触摸板单指拖动（cursorMove）：dx/dy 为归一化位移（右/下为正），返回浏览器是否接受
    /// （shutdown/standby/DRM/文本输入/全屏限制等守卫与摇杆 `advanceCursor` 一致）。
    /// 由 CinemaBrowserRoute 绑定到 `BrowserController.advanceCursorNormalized(dx:dy:)`。
    let moveCursor: @MainActor (Double, Double) -> Bool
    /// 1.3.7 触摸板/滚动摇杆：按像素滚动当前网页（正=向下/内容向上）；由 CinemaBrowserRoute 绑定。
    let scrollBy: @MainActor (Double) async -> Bool
    /// 1.3.6 触摸板双指滚动落点：浏览器虚拟光标在目标窗口中的窗口坐标（左下原点）。
    /// 由 CinemaBrowserRoute 绑定到 `BrowserController.cursorWindowPoint(in:)`；
    /// 无光标位置/窗口不匹配时返回 nil，调用方回退 1.3.5 的裁剪中心/内容中心逻辑。
    let cursorWindowPoint: @MainActor (NSWindow) -> CGPoint?
    let page: @MainActor (MTDirection) async -> Void
    let stick: @MainActor (Double, Double) -> Void
    let isEditingText: @MainActor () -> Bool
    let toggleFullscreen: @MainActor () async -> Void
    let command: @MainActor (MTBrowserCommand) async -> Void
    let canGoBack: @MainActor () -> Bool
    let canGoForward: @MainActor () -> Bool
    /// 1.5.0.18：`get_browser_state` 的页面快照（URL/标题/加载中/可后退）；默认 nil。
    /// 由 `CinemaBrowserRoute` 从 `BrowserController.currentState()` 映射，仅白名单字段。
    let pageState: @MainActor () -> MTBrowserPageState?
    /// 1004.1 迁移期兼容：正式 UI 不再显示“清除本站缓存”。
    let canClearSiteCache: @MainActor () -> Bool
    /// 当前网页是否可以用屏幕键盘兜底输入（Unity/画布页面）。
    let canSummonKeyboard: @MainActor () -> Bool
    /// 本次浏览器会话是否已禁用 B 键后退；快捷菜单据此显示开关状态。
    let isBackButtonDisabled: @MainActor () -> Bool
    /// 当前网页、收藏与固定状态；每次打开「网站与收藏」时现取。
    let sites: @MainActor () -> MTBrowserSiteSnapshot
    let toggleFavorite: @MainActor () -> Void
    let togglePinned: @MainActor () -> Void
    let openLink: @MainActor (URL) -> Void
    /// 网页视频全屏状态变化的观察者，由外壳设置；全屏时外壳隐藏底部按键导航等浮层。
    /// 网页视图在窗口基坐标中的矩形。外壳用来把手机画面裁成这一页。
    @MainActor public var onPageFrame: (@MainActor (NSWindow, CGRect) -> Void)?
    @MainActor public var onVideoFullscreenChange: (@MainActor (Bool) -> Void)?
    public var onMediaPlaybackChange: (@MainActor (Bool) -> Void)?
    let setStandby: @MainActor (Bool) -> Void
    let stopMedia: @MainActor () -> Void
    private var stop: (@MainActor () -> Void)?
    private var keyboardShortcut: Task<Void, Never>?

    /// 标记一次手机来源交互（1.3.8 缺陷一）。
    ///
    /// 手机端在点按、A 确认、触摸板点击等路径调用；浏览器据此在约 2 秒窗口内抑制一次
    /// Mac 屏幕键盘请求，让字段保持聚焦并由手机文本框继续转发文字。物理手柄 A/L3、
    /// Mac 本机点击与显式「呼出屏幕键盘」不调用本方法，行为不变。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 主线程调用；页面关闭后为空操作。
    @MainActor public func markRemoteInteraction() {
        markRemoteInteractionAction()
    }

    /// Keep the input pump free while the dock is up and coalesce presses for this page.
    func requestKeyboardShortcut() {
        // isEditingText describes the web document's focused field, not an already
        // presented cinema dock. L3 must work precisely when that field is focused.
        guard stop != nil, keyboardShortcut == nil, canSummonKeyboard() else {
            MTLog.info("browser.keyboard.l3.ignored", ["reason": stop == nil ? "closed" : keyboardShortcut != nil ? "in_flight" : "unavailable"])
            return
        }
        keyboardShortcut = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.keyboardShortcut = nil }
            guard !Task.isCancelled, self.stop != nil, self.canSummonKeyboard() else { return }
            MTLog.info("browser.keyboard.l3.requested", [:])
            await self.command(.summonKeyboard)
        }
    }

    public init(view: AnyView, handle: @escaping @MainActor (MTInputEvent) async -> Bool,
                 insertRemoteText: @escaping @MainActor (String, Int, Bool) async -> Bool = { _, _, _ in false },
                 pressWebKey: @escaping @MainActor (UInt16, String) async -> Bool = { _, _ in false },
                 markRemoteInteraction: @escaping @MainActor () -> Void = {},
                 tap: @escaping @MainActor (CGPoint, NSWindow) async -> Bool = { _, _ in false },
                 moveCursor: @escaping @MainActor (Double, Double) -> Bool = { _, _ in false },
                 scrollBy: @escaping @MainActor (Double) async -> Bool = { _ in false },
                 cursorWindowPoint: @escaping @MainActor (NSWindow) -> CGPoint? = { _ in nil },
                page: @escaping @MainActor (MTDirection) async -> Void = { _ in },
                stick: @escaping @MainActor (Double, Double) -> Void = { _, _ in },
                isEditingText: @escaping @MainActor () -> Bool = { false },
                toggleFullscreen: @escaping @MainActor () async -> Void = {},
                command: @escaping @MainActor (MTBrowserCommand) async -> Void = { _ in },
                canGoBack: @escaping @MainActor () -> Bool = { false },
                canGoForward: @escaping @MainActor () -> Bool = { false },
                pageState: @escaping @MainActor () -> MTBrowserPageState? = { nil },
                canClearSiteCache: @escaping @MainActor () -> Bool = { false },
                canSummonKeyboard: @escaping @MainActor () -> Bool = { false },
                isBackButtonDisabled: @escaping @MainActor () -> Bool = { false },
                sites: @escaping @MainActor () -> MTBrowserSiteSnapshot = { .empty },
                toggleFavorite: @escaping @MainActor () -> Void = {},
                togglePinned: @escaping @MainActor () -> Void = {},
                openLink: @escaping @MainActor (URL) -> Void = { _ in },
                setStandby: @escaping @MainActor (Bool) -> Void = { _ in },
                stopMedia: @escaping @MainActor () -> Void = {},
                shutdown: @escaping @MainActor () -> Void) {
        self.view = view; self.handle = handle; self.insertRemoteText = insertRemoteText
        self.pressWebKey = pressWebKey
        self.markRemoteInteractionAction = markRemoteInteraction
        self.tap = tap
        self.moveCursor = moveCursor; self.scrollBy = scrollBy; self.cursorWindowPoint = cursorWindowPoint
        self.page = page; self.stick = stick
        self.isEditingText = isEditingText; self.toggleFullscreen = toggleFullscreen
        self.command = command; self.canGoBack = canGoBack; self.canGoForward = canGoForward
        self.pageState = pageState
        self.canClearSiteCache = canClearSiteCache
        self.canSummonKeyboard = canSummonKeyboard; self.isBackButtonDisabled = isBackButtonDisabled
        self.sites = sites
        self.toggleFavorite = toggleFavorite; self.togglePinned = togglePinned; self.openLink = openLink
        self.setStandby = setStandby; self.stopMedia = stopMedia; stop = shutdown
    }
    func shutdown() {
        keyboardShortcut?.cancel(); keyboardShortcut = nil
        let action = stop; stop = nil; action?()
    }
}
