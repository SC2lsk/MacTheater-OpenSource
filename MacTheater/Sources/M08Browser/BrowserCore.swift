// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserCore.swift · 责任: 浏览器状态机（导航、光标、缩放、阅读模式、DRM、最近访问）

import AppKit
import ContractKit
import CoreKit
import Foundation

/// 触摸板单指拖动的归一化位移换算（1.3.6）。纯函数，便于独立验证。
enum RemoteCursorMotion {
    /// 灵敏度：归一化位移 → 浏览器视口位移（点）的放大倍数。
    static let gain: CGFloat = 1.2

    /// 归一化位移（右/下为正）→ 虚拟光标位移（点）：`dx × 视口宽 × gain`、`dy × 视口高 × gain`。
    ///
    /// - Parameters:
    ///   - dx: 横向归一化位移（右为正）。
    ///   - dy: 纵向归一化位移（下为正）。
    ///   - viewport: 网页视口尺寸（视图点）。
    /// - Returns: 视口点位移；参数非有限、视口无效或换算溢出时 `nil`。
    static func delta(dx: Double, dy: Double, viewport: CGSize) -> CGVector? {
        guard dx.isFinite, dy.isFinite, viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 1, viewport.height > 1 else { return nil }
        let dxPoints = CGFloat(dx) * viewport.width * gain
        let dyPoints = CGFloat(dy) * viewport.height * gain
        guard dxPoints.isFinite, dyPoints.isFinite else { return nil }
        return CGVector(dx: dxPoints, dy: dyPoints)
    }
}

/// 浏览器状态机。全部可变状态在主线程，对外经 Hub 广播。
///
/// - Note: 不轮询、不直写系统设置；配置写入只经注入的 `ConfigClient`，且只写 `m08.*` 键。
@MainActor
final class BrowserCore {
    private var engine: (any MTBrowserEngine)?
    private let config: (any ConfigClient)?
    private let stateHub: BrowserStateHub
    private let eventHub: BrowserEventHub
    private let settings: MTBrowserSettings
    private var recents: BrowserRecentsStore
    let webLinks: CinemaWebLinks
    var onSurfaceChanged: (@MainActor (NSView?) -> Void)?
    var importTorrent: BrowserTorrentImporter? {
        didSet { (engine as? WKWebEngine)?.importTorrent = importTorrent }
    }
    var hasTorrentDecision: Bool { (engine as? WKWebEngine)?.decision?.isTorrentImport == true }

    private var inputGeneration = UUID()
    var mediaChanged: (@MainActor (Bool) -> Void)? { didSet { mediaChanged?(isPlaying) } }
    private var isPlaying = false { didSet { if oldValue != isPlaying { mediaChanged?(isPlaying) } } }
    private var mediaQueryGeneration = UUID()
    private var mediaQueryTask: Task<Void, Never>?
    private var isStandby = false
    private var standbyURL: URL?
    private(set) var mediaSuspended = false
    private var blockFullscreenUntilInactive = false
    private var shownLimitations = Set<String>()
    private var cursor = MTBrowserCursorState()
    private var hasCursorPosition = false
    private var cursorRevision = 0
    var displayedCursorPoint: (@MainActor () -> CGPoint?)?
    var settleCursor: (@MainActor () -> Void)?
    /// 目标窗口内容区坐标（AppKit 左下原点）→ 网页视口点（左上原点）；窗口不匹配/点不在网页内返回 nil。
    /// 由 `BrowserPageContent` 在挂窗时注册、`stop()` 时清空；仅在 `tap(atWindowPoint:in:)` 中使用。
    var windowPointToViewport: (@MainActor (CGPoint, NSWindow) -> CGPoint?)?
    /// 网页视口点（左上原点）→ 目标窗口坐标（左下原点）；窗口不匹配/网页未挂窗返回 nil。
    /// 由 `BrowserPageContent` 在挂窗时注册、`stop()` 时清空；仅在 `cursorWindowPoint(in:)` 中使用。
    var viewportPointToWindow: (@MainActor (CGPoint, NSWindow) -> CGPoint?)?
    var stickHandler: (@MainActor (Double, Double) -> Void)?
    var textInputActive: (@MainActor () -> Bool)?
    private var edgeScrollInFlight = false
    private var viewport = CGSize(width: 1920, height: 1080)
    private var zoomPercent: Int
    private var readingMode: Bool
    private var isVideoFullscreen = false
    private var isControllerFullscreen = false
    /// 系统全屏改页内全屏的任务还没写上 `isControllerFullscreen` 时，挡住第二次接管。
    private var adoptingControllerFullscreen = false
    /// 虚拟光标空闲隐藏任务：普通网页 13 秒、视频全屏沿用 2.5 秒。
    ///
    /// - Note: 用「最近活动时间 + 单个睡眠任务」实现防抖，而不是每次输入都重建
    ///   `Timer`/`Task`：左摇杆每帧都会刷新活动时间，60Hz 下创建任务会造成无谓抖动。
    private var cursorIdleHide: Task<Void, Never>?
    /// 最近一次光标相关用户活动的瞬时时间（`ContinuousClock`，不受系统时间调整影响）。
    private var cursorLastActivity: ContinuousClock.Instant?
    private var drmNotice: MTBrowserDRMNotice?
    /// 本次浏览器会话内禁用 B 键后退（重新打开浏览器或再次切换即恢复；不写配置、不跨会话）。
    private(set) var backButtonDisabled = false
    private var textFieldFocused = false
    private var textFieldLabel = ""
    /// 手机来源交互的最近时间（`systemUptime`）；约 2 秒窗口内抑制一次屏幕键盘请求（1.3.8 缺陷一）。
    private var remoteInteractionAt: TimeInterval?
    /// 手机来源交互抑制屏幕键盘的窗口（秒）。
    static let remoteKeyboardSuppressionWindow: TimeInterval = 2
    /// 手机画布输入目标的活跃截止时间（`systemUptime`）；约 60 秒窗口内，无 DOM 可编辑元素时
    /// 手机文字/回车/退格改走与屏幕键盘相同的 `typeText` 按键通道（1.3.8 缺陷一）。
    private var remoteCanvasTargetUntil: TimeInterval?
    /// 手机画布输入目标的活跃窗口（秒）。
    static let remoteCanvasTargetWindow: TimeInterval = 60
    private var lastError: MTError?
    private var started = false
    private var didShutdown = false
    private var processRecoveryAttempts = 0
    private var stallRecoveryAttempts = 0
    private var didRecoverInThisNavigation = false
    private var showingHomePage = true
    /// 加载状态提示（加载慢/自动恢复/导航失败），由视图渲染成横幅。
    private var notices = BrowserNoticeQueue()
    private var notice: MTBrowserNotice? {
        get { notices.current(in: navigationEpoch) }
        set { notices.set(newValue, in: navigationEpoch) }
    }
    /// 主框架是否已 commit（进度判断）。
    private var committedNavigation = false
    /// 当前导航代际：用于判断看门狗结果是否仍属于同一次导航，避免恢复重载互相干扰。
    private var navigationEpoch = UUID()
    /// 当前代际是否已收到 finished/failed（静默挂起判定）。
    private var navigationSettled = true
    /// 当前代际是否收到过任何引擎事件（started 之后）。
    private var navigationEventsSeen = 0
    /// 加载看门狗：慢提示/挂起恢复。
    private var loadWatchdog: Task<Void, Never>?
    private var loadWatchdogToken = UUID()
    private var silentCheckToken = UUID()
    private var transientNoticeToken = UUID()
    private var navigationStartedAt: Double?
    /// 最近一次请求导航的目标地址（挂起恢复用）。
    private var lastNavigationURL: URL?
    /// 正在做挂起恢复的导航代际；该代际的迟到 finished/failed 事件要忽略，避免误判恢复成功。
    private var recoveringEpoch: UUID?
    /// 运行遥测：错误率/恢复次数/平均加载耗时。
    private(set) var telemetry = MTBrowserTelemetry()
    /// 专属网站优化档案（用户配置 + 内置）。
    let siteProfileStore: BrowserSiteProfileStore
    /// 未来 web 插件注册表（预留接口；当前由宿主代码注册）。
    let pluginRegistry: MTBrowserPluginRegistry
    /// 当前页面命中的站点优化档案。
    private(set) var activeSiteProfile: MTBrowserSiteProfile?
    /// 最近一次对当前页应用站点优化的 URL（SPA 站内跳转时重新应用）。
    private var resourceDocumentURL: URL?
    private var resourceModules: [MTBrowserResourceModule] = []
    private var lastOptimizedURL: URL?
    /// 当前缩放/阅读模式是否由站点档案自动应用（取消命中时恢复全局偏好）。
    private var profileZoomApplied = false
    private var profileReadingApplied = false

    /// 创建状态机并立即加载首页。
    ///
    /// - Parameters:
    ///   - engine: 网页引擎。
    ///   - config: M00 注入的配置客户端；`nil` 时只读默认值。
    ///   - stateHub: 状态广播器。
    ///   - eventHub: 界面事件广播器。
    ///   - recentsURL: 最近访问文件路径。
    ///   - settings: 已规整设置。
    /// - Returns: 就绪状态机。
    /// - Throws: 无。
    /// - Note: 构造时同步安装脚本并加载首页，之后完全由事件驱动。
    init(engine: any MTBrowserEngine, config: (any ConfigClient)?, stateHub: BrowserStateHub,
         eventHub: BrowserEventHub, recentsURL: URL?, settings: MTBrowserSettings,
         initialURL: URL?, webLinks: CinemaWebLinks) {
        self.engine = engine
        self.config = config
        self.stateHub = stateHub
        self.eventHub = eventHub
        self.settings = settings
        zoomPercent = settings.zoomPercent
        readingMode = settings.readingMode
        recents = BrowserRecentsStore(fileURL: recentsURL)
        self.webLinks = webLinks
        siteProfileStore = BrowserSiteProfileStore(config: config)
        pluginRegistry = MTBrowserPluginRegistry(config: config)
        start(initialURL: initialURL)
    }

    /// 当前对外状态。
    var state: MTBrowserState {
        MTBrowserState(url: showingHomePage ? nil : engine?.currentURL,
                       title: engine?.currentTitle ?? "",
                       canGoBack: engine?.canGoBack ?? false,
                       isLoading: engine?.isLoading ?? false,
                       lastError: lastError)
    }

    /// 当前展示状态。
    var presentation: MTBrowserPresentation {
        MTBrowserPresentation(cursor: cursor, zoomPercent: zoomPercent, readingMode: readingMode,
                              isVideoFullscreen: isVideoFullscreen, drmNotice: drmNotice,
                              recents: recents.visits, textFieldFocused: textFieldFocused,
                              textFieldLabel: textFieldLabel, notice: notice,
                              decision: (engine as? WKWebEngine)?.decision, hasCommitted: committedNavigation)
    }

    /// 已完成的访问记录。
    var recentVisits: [MTBrowserVisit] { recents.visits }

    /// 是否已释放。
    var isShutdown: Bool { didShutdown }

    /// 是否加载过首页。
    var hasStarted: Bool { started }

    /// 网页视图；释放后为 `nil`。
    var fieldEditor: BrowserFieldEditor? { (engine as? WKWebEngine)?.fieldEditor }
    var surfaceView: NSView? { engine?.view }

    /// 屏幕键盘兜底输入入口；由 `BrowserView` 在网页视图挂窗后设置。
    var editDecision: (@MainActor (BrowserDecision) async -> Void)?
    var summonKeyboardHandler: (@MainActor () async -> Void)?

    /// 当前 http(s) 网页（起始页、内建页或没有页面时为 `nil`）。
    var currentLink: (url: URL, title: String)? {
        guard !didShutdown, !showingHomePage, let url = engine?.currentURL,
              CinemaWebLinks.isSupported(url) else { return nil }
        return (url, engine?.currentTitle ?? "")
    }

    /// 当前网页能否用屏幕键盘兜底输入（Unity/画布页面）。
    ///
    /// - Note: 任意 http(s) 网页可用，不要求页面有可编辑 DOM 元素（Unity WebGL 只有画布）；
    ///   视频全屏与 DRM 提示期间不可用。屏幕键盘是输入通道，不依赖网页输入框。
    var canSummonKeyboard: Bool { currentLink != nil && !isVideoFullscreen && drmNotice == nil }

    /// 呼出屏幕键盘。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 先把 first responder 交给网页视图，再交给视图注入的屏幕键盘呈现器；
    ///   提交的文本经 ``typeText(_:)`` 走 WKWebView 真实按键通道送入页面。
    func summonKeyboard() async {
        guard !didShutdown, canSummonKeyboard else { return }
        engine?.focusForKeyboard()
        await summonKeyboardHandler?()
    }

    /// 把文本作为按键送给网页焦点元素/画布。
    func typeText(_ text: String) async -> Bool {
        guard !didShutdown, !text.isEmpty, let engine else { return false }
        return await engine.typeText(text)
    }

    // MARK: - 手机来源交互（1.3.8 缺陷一）

    /// 记录一次手机来源交互：手机点按、A 确认、触摸板点击等。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 只记录时间（`systemUptime`）并清除旧的手机画布输入目标，不记录页面内容或明文。
    ///   约 2 秒窗口内下一次屏幕键盘请求（网页输入框 `onRequest` 或画布 `onCanvasFocus`）被抑制一次；
    ///   物理手柄 A/L3、Mac 本机点击与显式 `summonKeyboard()` 不调用本方法，行为不变。
    func noteRemoteInteraction() {
        guard !didShutdown else { return }
        remoteInteractionAt = ProcessInfo.processInfo.systemUptime
        remoteCanvasTargetUntil = nil
        MTLog.debug("browser.remote.interaction", [:])
    }

    /// 消费一次手机来源的屏幕键盘抑制（约 2 秒窗口内仅抑制一次）。
    ///
    /// - Returns: `true` 表示本次屏幕键盘请求来自手机交互，应抑制呼出；`false` 表示按原行为处理。
    /// - Throws: 无。
    /// - Note: 消费后标记即清除，窗口内后续请求不再抑制，避免误伤物理手柄/Mac 本机点击；
    ///   显式 `summonKeyboard()` 不读取也不消费本标记。
    func consumeRemoteKeyboardSuppression() -> Bool {
        guard !didShutdown, let at = remoteInteractionAt else { return false }
        remoteInteractionAt = nil
        guard ProcessInfo.processInfo.systemUptime - at <= Self.remoteKeyboardSuppressionWindow else { return false }
        return true
    }

    /// 记录当前页面是手机画布输入目标（Unity overlay / `mth-canvas-focus` 等无 DOM 输入框场景）。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 约 60 秒窗口；`noteRemoteInteraction()`、导航开始、关闭/待机/切换页面时清除。
    func noteRemoteCanvasTarget() {
        guard !didShutdown else { return }
        remoteCanvasTargetUntil = ProcessInfo.processInfo.systemUptime + Self.remoteCanvasTargetWindow
        MTLog.info("browser.remote.canvasTarget", [:])
    }

    /// 手机画布输入目标是否仍活跃（约 60 秒窗口）。
    ///
    /// - Note: 只表示最近一次手机点按落在画布/无 DOM 输入框的页面；实际走 `typeText` 兜底前
    ///   还会探测当前 `activeElement` 不是可编辑表单元素，OTP/cc/readonly/number 不放宽。
    ///   1.4.0：`password` 已由 `remoteText` 直接写入，不会走到画布兜底。
    var isRemoteCanvasTargetActive: Bool {
        guard !didShutdown, let until = remoteCanvasTargetUntil else { return false }
        return ProcessInfo.processInfo.systemUptime < until
    }

    /// 清除手机画布输入目标；导航开始、关闭/待机/切换页面时调用。
    private func clearRemoteCanvasTarget() {
        remoteCanvasTargetUntil = nil
    }

    /// 手机文字/回车兜底到键盘通道前，确认当前焦点元素不是可编辑表单元素。
    ///
    /// - Returns: 手机画布输入目标活跃且 `activeElement`（含同源 iframe / shadow DOM）不是
    ///   `input`/`textarea`/`contenteditable` 时为 `true`；探测失败或遇到不可读取的 iframe 时保守返回 `false`。
    /// - Throws: 无。
    /// - Note: 只在 `remoteText`/`pressEnter` 明确判定不可编辑后调用；OTP/cc/readonly/number 等
    ///   表单控件（以及已由 `remoteText` 处理的 password）会让探测返回 `"form"`，不会绕过 `remoteText` 的拒绝。
    private func canvasTextFallbackAllowed() async -> Bool {
        guard isRemoteCanvasTargetActive, let engine else { return false }
        let focus = try? await engine.evaluate(BrowserScripts.canvasTextFallbackProbe)
        return focus == "none"
    }

    // MARK: - 生命周期

    /// 安装脚本、挂接事件并加载首页。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 只执行一次；再次调用被忽略。
    private func start(initialURL: URL?) {
        guard !started else { return }
        started = true
        pluginRegistry.onContributionsChanged = { [weak self] in self?.siteContributionsChanged() }
        guard let engine else { return }
        configure(engine)
        if let initialURL, CinemaWebLinks.isSupported(initialURL) { open(initialURL) }
        else { loadHome() }
        MTLog.info("browser.started", ["zoom": "\(zoomPercent)", "readingMode": readingMode ? "1" : "0"])
    }

    private func configure(_ engine: any MTBrowserEngine) {
        (engine as? WKWebEngine)?.importTorrent = importTorrent
        engine.eventHandler = { [weak self] event in self?.receive(event) }
        engine.addMessageHandler(BrowserScripts.bridgeName) { [weak self] body in self?.handleBridge(body) }
        installScripts()
        engine.applyZoom(CGFloat(zoomPercent) / 100)
    }

    /// 释放网页引擎并结束广播。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；先落盘最近访问再释放引擎。
    func shutdown() {
        guard !didShutdown else { return }
        stopMedia()
        didShutdown = true
        remoteInteractionAt = nil
        clearRemoteCanvasTarget()
        cancelCursorIdleHide()
        loadWatchdog?.cancel()
        loadWatchdog = nil
        pluginRegistry.deactivateAll()
        logTelemetry()
        recents.save()
        engine?.tearDown()
        engine = nil
        stateHub.finish()
        eventHub.finish()
        MTLog.info("browser.shutdown", [:])
    }

    // MARK: - 导航

    /// 打开网页地址。
    ///
    /// - Parameter url: 目标地址。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 非法方案或非 http(s) 主机写入 `lastError`，保留当前页。
    func open(_ url: URL) {
        guard !didShutdown else { return }
        guard MTBrowserLocation.isAllowed(url) else {
            lastError = MTError(code: .badRequest, message: BrowserStrings.Error.badURL,
                               detail: BrowserStrings.Error.badURLDetail)
            publishState()
            MTLog.warn("browser.open.rejected", ["reason": "scheme"])
            return
        }
        lastError = nil
        resetForUserNavigation()
        lastNavigationURL = url
        showingHomePage = false
        // 1006.5：不按域名预判版权。WKWebView 的媒体能力随系统/站点而变化，
        // 先把页面交给网页自己初始化和播放，不提前用覆盖层替网站做决定。
        drmNotice = nil
        engine?.load(url)
        publishState()
        publishPresentation()
    }

    /// 按用户输入搜索或打开地址。
    ///
    /// - Parameter query: 搜索词或地址。
    /// - Returns: 解析后的地址与处理结果。
    /// - Throws: 无。
    /// - Note: 空输入返回 `.ignored`；解析规则见 `MTBrowserLocation`。
    func search(_ query: String) -> (URL?, MTBrowserInputOutcome) {
        guard let url = MTBrowserLocation.resolve(query, searchTemplate: settings.searchTemplate) else {
            return (nil, .ignored)
        }
        open(url)
        return (url, .opened(url))
    }

    /// 加载内建首页或配置首页。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: `about:blank` 与空配置使用内建大字号首页。
    func loadHome() {
        guard !didShutdown else { return }
        lastError = nil
        resetForUserNavigation()
        drmNotice = nil
        lastNavigationURL = nil
        let home = MTBrowserHome.configuredURL(settings)
        showingHomePage = home == nil
        if let home {
            engine?.load(home)
        } else {
            let html = BrowserStartPage.html(recents: recents.visits, searchTemplate: settings.searchTemplate)
            engine?.loadHTML(html, baseURL: nil)
        }
        publishState()
        publishPresentation()
    }

    /// Close the single web page and discard its back/forward list without signing out of sites.
    func closePage() {
        guard !didShutdown, let current = engine as? WKWebEngine else { return }
        stopMedia()
        mediaSuspended = false
        current.eventHandler = nil
        current.tearDown()
        let replacement = WKWebEngine()
        engine = replacement
        configure(replacement)
        onSurfaceChanged?(replacement.view)
        resetForUserNavigation()
        isControllerFullscreen = false
        isVideoFullscreen = false
        textFieldFocused = false
        textFieldLabel = ""
        restartCursorIdleWatch(resetActivity: false)
        loadHome()
    }

    /// 当前是否停在可清缓存的网页上（起始页、about 页、无页面时为 `false`）。
    var canClearSiteCache: Bool {
        guard !didShutdown, let url = engine?.currentURL else { return false }
        return MTBrowserLocation.isRecordable(url)
    }

    /// 清当前网站的网页缓存并绕过缓存重新载入。
    func clearSiteCacheAndReload() async -> Bool {
        guard canClearSiteCache, let host = engine?.currentURL?.host, let web = engine as? WKWebEngine else { return false }
        lastError = nil
        let removed = await web.clearSiteCacheAndReload(host: host)
        publishState()
        MTLog.info("browser.siteCacheCleared", ["records": "\(removed)"]) // 不记网址
        return true
    }

    /// 只后退网页历史；视频全屏或 DRM 提示时不动作，由 B 键的分级返回处理。
    func goBackInHistory() -> Bool {
        guard !didShutdown, drmNotice == nil, !isVideoFullscreen, engine?.canGoBack == true else { return false }
        resetForUserNavigation()
        engine?.goBack()
        return true
    }

    /// 只前进网页历史；视频全屏或 DRM 提示时不动作。
    func goForwardInHistory() -> Bool {
        guard !didShutdown, drmNotice == nil, !isVideoFullscreen, engine?.canGoForward == true else { return false }
        resetForUserNavigation()
        engine?.goForward()
        return true
    }

    /// 当前是否可以前进一页网页历史。
    var canGoForward: Bool { !didShutdown && engine?.canGoForward == true }

    func requestExit() {
        guard !didShutdown else { return }
        eventHub.publish(.exitRequested)
    }

    /// 重新加载当前页面；没有页面时返回首页。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 清空最近错误，不清空 DRM 提示（提示由新导航决定）。
    func reload() {
        guard !didShutdown else { return }
        lastError = nil
        resetForUserNavigation()
        if showingHomePage || engine?.currentURL == nil {
            loadHome()
            return
        }
        engine?.reload()
        publishState()
    }

    /// 返回。
    ///
    /// - Returns: 本次返回停在哪一级。
    /// - Throws: 无。
    /// - Note: 顺序为「提示 → 视频全屏 → 页面历史 → 请求外壳退出」；返回绝不改变光标可见性。
    func goBack() async -> MTBrowserInputOutcome {
        guard !didShutdown else { return .ignored }
        inputGeneration = UUID()
        if escapeFullscreen() { return .fullscreenExited }
        if let decision = (engine as? WKWebEngine)?.decision { resolveDecision(decision.id, value: nil); return .noticeDismissed }
        if drmNotice != nil {
            drmNotice = nil
            publishPresentation()
            return .noticeDismissed
        }
        // 会话内“禁用 B 键后退”：提示与视频全屏仍可按 B 安全退出，但不前进/后退网页，
        // 也不触发浏览器退出；重新打开浏览器或再次切换后恢复。
        if backButtonDisabled { return .ignored }
        if engine?.canGoBack == true {
            engine?.goBack()
            return .wentBackPage
        }
        eventHub.publish(.exitRequested)
        return .exitRequested
    }

    /// 切换本次浏览器会话的“禁用 B 键后退”开关。
    ///
    /// - Returns: 切换后的状态（`true` 表示已禁用）。
    /// - Throws: 无。
    /// - Note: 只影响 B/返回键的“页面后退与退出浏览器”；快捷菜单的上一页/下一页、
    ///   提示确认、视频全屏退出照旧。状态不写配置，重建浏览器会话即恢复默认（可用）。
    @discardableResult func toggleBackButtonDisabled() -> Bool {
        guard !didShutdown else { return backButtonDisabled }
        backButtonDisabled.toggle()
        MTLog.info("browser.back.lock", ["disabled": backButtonDisabled ? "1" : "0"])
        return backButtonDisabled
    }

    /// 网页媒体跟随影院音量。硬件设备为 1（不再叠加网页自身音量），软件设备为同一百分比，0 为静音。
    func applyOutputGain(_ level: Double) {
        guard !didShutdown, level.isFinite else { return }
        engine?.applyOutputGain(min(1, max(0, level)))
    }

    /// Native media suspension covers all frames, WebAudio and presentation modes. No IPC wait on escape.
    func stopMedia() {
        guard !didShutdown else { return }
        inputGeneration = UUID()
        _ = escapeFullscreen()
        cancelLoadWatchdog()
        navigationEpoch = UUID()
        navigationSettled = true
        mediaSuspended = true
        mediaQueryGeneration = UUID(); mediaQueryTask?.cancel(); mediaQueryTask = nil
        engine?.suspendMedia()
        isPlaying = false
        engine?.stopLoading()
        MTLog.info("media.stop", ["phase": "requested"])
    }

    /// Untrusted page timers cannot be frozen through a public WKWebView API.
    /// Discard the document and keep only the URL; never restore a live media session.
    func setStandby(_ standby: Bool) {
        guard !didShutdown, isStandby != standby else { return }
        isStandby = standby
        if standby {
            cancelCursorIdleHide()
            remoteInteractionAt = nil
            clearRemoteCanvasTarget()
            standbyURL = currentLink?.url ?? lastNavigationURL
            stopMedia(); stickHandler?(0,0)
            engine?.tearDown(); engine = nil; onSurfaceChanged?(nil)
            publishState()
        } else {
            let replacement = WKWebEngine(); engine = replacement
            configure(replacement); replacement.suspendMedia(); mediaSuspended = true
            onSurfaceChanged?(replacement.view)
            if let url = standbyURL { open(url) } else { loadHome() }
            standbyURL = nil
            // 待机恢复即“切回页面”：若光标仍可见，从新的 13 秒窗口重新计时。
            restartCursorIdleWatch(resetActivity: true)
        }
    }

    @discardableResult func escapeFullscreen() -> Bool {
        inputGeneration = UUID()
        guard isVideoFullscreen else { return false }
        let controlled = isControllerFullscreen
        isControllerFullscreen = false
        isVideoFullscreen = false
        blockFullscreenUntilInactive = !controlled
        // 回到普通页面后按 13 秒时长重新计时；B/返回本身不改变光标可见性。
        restartCursorIdleWatch(resetActivity: false)
        publishPresentation()
        // Leaving fullscreen only restores presentation. Actual navigation/standby/exit
        // still suspend media via stopMedia(), independent of the fullscreen state.
        if !controlled { engine?.closePresentations() }
        if let engine {
            Task { @MainActor in _ = try? await engine.evaluate(controlled ? BrowserScripts.exitControllerFullscreen : BrowserScripts.exitFullscreen) }
        }
        return true
    }

    // MARK: - 缩放与阅读模式

    /// 设置缩放百分比。
    ///
    /// - Parameter percent: 目标百分比，钳制到 25…500。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 使用原生 `pageZoom`；写配置失败只记 warn，不阻塞操作。
    func zoom(_ percent: Int) async {
        await setZoom(percent, persist: true)
    }

    /// 应用缩放；站点优化档案自动应用时不写用户偏好。
    private func setZoom(_ percent: Int, persist: Bool) async {
        guard !didShutdown else { return }
        let range = MTBrowserSettings.zoomRange
        let clamped = min(max(percent, range.lowerBound), range.upperBound)
        if zoomPercent != clamped { cursorRevision &+= 1 }
        zoomPercent = clamped
        engine?.applyZoom(CGFloat(clamped) / 100)
        publishPresentation()
        if persist, let config {
            do { try await config.set("m08.browser.zoomPct", clamped) }
            catch { MTLog.warn("browser.zoom.persistFailed", ["reason": "config"]) }
        }
        MTLog.info("browser.zoom", ["percent": "\(clamped)", "site": persist ? "0" : "1"])
    }

    /// 切换阅读模式。
    ///
    /// - Returns: 新的阅读模式开关。
    /// - Throws: 无。
    /// - Note: 重新注册文档级脚本以便新页面自动生效，同时对当前页立即注入/移除样式。
    func toggleReadingMode() async -> Bool {
        await setReadingMode(!readingMode, persist: true)
        return readingMode
    }

    /// 设置阅读模式；站点优化档案自动应用时不写用户偏好。
    private func setReadingMode(_ enabled: Bool, persist: Bool) async {
        guard !didShutdown else { return }
        guard readingMode != enabled else { return }
        readingMode = enabled
        installScripts()
        _ = try? await engine?.evaluate(BrowserScripts.readingMode(readingMode))
        publishPresentation()
        if persist, let config {
            do { try await config.set("m08.browser.readingMode", readingMode) }
            catch { MTLog.warn("browser.readingMode.persistFailed", ["reason": "config"]) }
        }
        MTLog.info("browser.readingMode", ["enabled": readingMode ? "1" : "0"])
    }

    /// 重新安装用户脚本：事件监听始终安装，阅读模式脚本按开关安装。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: `WKUserContentController` 只支持整体移除，因此统一重建。
    private func installScripts() {
        guard let engine else { return }
        engine.removeAllUserScripts()
        // 监听脚本注入所有子框架：跨域 iframe 里的视频全屏/焦点/媒体错误也要回报。
        engine.addUserScriptToAllFrames(BrowserScripts.listener, atDocumentStart: true)
        engine.addPageScriptToAllFrames(BrowserScripts.outputGain, atDocumentStart: true)
        // B站 requestFullscreen 在这个 WebKit 里会打开一块黑屏的系统全屏。文档一开始就改成页内展开。
        engine.addPageScriptToAllFrames(BrowserScripts.bilibiliFullscreenGuard, atDocumentStart: true)
        if readingMode {
            engine.addUserScript(BrowserScripts.readingMode(true), atDocumentStart: false)
        }
        (engine as? WKWebEngine)?.installResources(resourceModules)
        let rules = siteRules()
        if !rules.isEmpty {
            engine.addUserScript(BrowserScripts.siteOptimization(rules), atDocumentStart: true)
        }
    }

    // MARK: - 光标与输入

    /// 设置网页视图尺寸。
    ///
    /// - Parameter size: 视图点尺寸。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 尺寸无效时忽略；光标位置会重新钳制。
    func setViewportSize(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 1, size.height > 1, size != viewport else { return }
        viewport = size
        cursorRevision &+= 1
        if hasCursorPosition {
            cursor.position = MTBrowserGeometry.clampCursor(cursor.position, viewport: viewport)
        }
        publishPresentation()
    }

    private var cursorOrigin: CGPoint { CGPoint(x: viewport.width / 2, y: viewport.height / 2) }

    // MARK: 光标空闲隐藏

    /// 普通网页虚拟光标空闲隐藏时长（秒）。
    ///
    /// - Note: 用户要求「鼠标不活跃时自动隐藏」，普通网页给 13 秒余量（1006.29 在 5 秒基础上
    ///   按用户要求加 8 秒，仅浏览器生效）；视频全屏保留 1006.16 的 2.5 秒快隐藏，避免遮挡观看。
    static let cursorIdleSeconds: Double = 13
    /// 视频全屏虚拟光标空闲隐藏时长（秒），保持现有行为。
    static let fullscreenCursorIdleSeconds: Double = 2.5

    /// 当前模式下光标空闲隐藏时长；普通页可被测试钩子缩短，视频全屏固定 2.5 秒。
    private var cursorIdleTimeout: Duration {
        var seconds = isVideoFullscreen ? Self.fullscreenCursorIdleSeconds : Self.cursorIdleSeconds
        #if DEBUG
        if !isVideoFullscreen, let override = debugCursorIdleSeconds, override.isFinite, override > 0 {
            seconds = override
        }
        #endif
        // 防御 NaN/无穷（测试注入错误值时不崩溃），并保证正时长。
        if !seconds.isFinite || seconds <= 0 { seconds = Self.cursorIdleSeconds }
        return .milliseconds(max(1, Int(seconds * 1000)))
    }

    /// 记录一次与光标相关的用户活动，并刷新空闲隐藏倒计时。
    ///
    /// - Note: 只从真实输入路径（左摇杆/方向键/A/焦点跳转等）调用；
    ///   页面加载、状态广播、视图尺寸变化都不算用户活动，不得调用，否则光标会被误判为活跃。
    ///   本方法不发布展示状态，需要重绘的调用方自行 `publishPresentation()`。
    private func noteCursorActivity() {
        guard !didShutdown, !isStandby else { return }
        cursorLastActivity = ContinuousClock.now
        ensureCursorIdleWatch()
    }

    /// 确保有且只有一个空闲隐藏观察任务；光标隐藏或页面不可用时不需要任务。
    ///
    /// - Note: 任务内每次睡眠前释放 `self` 强引用，控制器释放后不会因等待倒计时而滞留。
    private func ensureCursorIdleWatch() {
        guard cursorIdleHide == nil, cursor.isVisible, !didShutdown, !isStandby else { return }
        cursorIdleHide = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // 只在这一小段同步作用域内持有 self，睡眠期间不延长控制器生命周期。
                let remaining: Duration = {
                    guard let self else { return .zero }
                    let timeout = self.cursorIdleTimeout
                    let elapsed = self.cursorLastActivity.map { $0.duration(to: .now) } ?? timeout
                    return timeout - elapsed
                }()
                if remaining > .zero {
                    do { try await Task.sleep(for: remaining) } catch { return }
                    continue
                }
                guard let self, !Task.isCancelled else { return }
                self.cursorIdleHide = nil
                guard self.cursor.isVisible, !self.didShutdown, !self.isStandby else { return }
                // 屏幕键盘/网页输入框会话期间不自动隐藏，避免用户正在输入时圆环消失。
                if self.textInputActive?() == true || self.textFieldFocused { return }
                self.hideCursorForIdle()
                return
            }
        }
    }

    /// 取消空闲隐藏任务（关闭、待机、光标手动隐藏、文本输入开始时调用）。
    private func cancelCursorIdleHide() {
        cursorIdleHide?.cancel()
        cursorIdleHide = nil
    }

    /// 按当前模式重新计时：进入视频全屏时从 2.5 秒起算，退出全屏后回到普通页 13 秒。
    ///
    /// - Parameter resetActivity: `true` 表示把当前时刻当作一次活动（进入全屏）；
    ///   `false` 表示沿用最近一次真实活动时间（退出全屏/页面恢复），避免把 B 键当作活动。
    private func restartCursorIdleWatch(resetActivity: Bool) {
        cancelCursorIdleHide()
        if resetActivity { cursorLastActivity = ContinuousClock.now }
        ensureCursorIdleWatch()
    }

    /// 闲置到点：隐藏虚拟光标并广播展示状态，BrowserView 的覆盖层随之隐藏。
    private func hideCursorForIdle() {
        guard cursor.isVisible, !didShutdown else { return }
        cursor.isVisible = false
        cursor.continuous = false
        cursorRevision &+= 1
        publishPresentation()
        MTLog.debug("browser.cursor.idleHidden", ["fullscreen": isVideoFullscreen ? "1" : "0"])
    }

    private func showCursor() {
        if !hasCursorPosition { cursor.position = cursorOrigin }
        cursor.isVisible = true
        hasCursorPosition = true
        cursor.continuous = false
        cursorRevision &+= 1
        noteCursorActivity()
        publishPresentation()
    }

    /// 处理一条语义输入。
    ///
    /// - Parameter event: 外壳映射后的输入。
    /// - Returns: 处理结果。
    /// - Throws: 无。
    /// - Note: 隐藏光标时A 键显示光标并在同一次按下时点击；B 键只处理返回，不隐藏光标。
    func handle(_ event: MTBrowserInputEvent) async -> MTBrowserInputOutcome {
        // The dock owns all input until its submit/cancel has reached the original field.
        guard !didShutdown, !isStandby, textInputActive?() != true else { return .ignored }
        switch event {
        case .confirm, .back: break
        default: if hasTorrentDecision { return .ignored }
        }
        // Any gamepad input is real user activity: keep the virtual cursor visible for the
        // idle window that follows it, not only for stick/d-pad movement and A presses.
        if event != .toggleCursor { noteCursorActivity() }
        if hasTorrentDecision, let decision = (engine as? WKWebEngine)?.decision {
            resolveDecision(decision.id, value: event == .confirm ? "" : nil)
            return event == .confirm ? .clicked : .noticeDismissed
        }
        if mediaSuspended, event == .confirm || event == .toggleVideoPlayback || event == .toggleVideoFullscreen {
            mediaSuspended = false
            engine?.resumeMedia()
        }
        let generation = inputGeneration
        switch event {
        case .move(let direction):
            return moveCursor(direction)
        case .focus(let direction):
            return await focusJump(direction)
        case .confirm:
            if let decision = (engine as? WKWebEngine)?.decision {
                if decision.initial == nil { resolveDecision(decision.id, value: "") }
                else { await editDecision?(decision) }; return .clicked
            }
            if notice?.kind == .navigationFailed || notice?.kind == .processFailed {
                if let target = lastNavigationURL { open(target) } else { reload() }
                return .clicked
            }
            return await clickAtCursor()
        case .toggleVideoPlayback:
            return await toggleVideoPlayback()
        case .back:
            stickHandler?(0, 0)
            return await goBack()
        case .toggleCursor:
            guard cursor.isVisible else { showCursor(); return .cursorShown }
            stickHandler?(0, 0)
            cursor.isVisible = false
            cursorRevision &+= 1
            cancelCursorIdleHide()
            publishPresentation()
            return .cursorHidden
        case .zoomIn:
            await zoom(MTBrowserSettings.steppedZoom(from: zoomPercent, increasing: true))
            return .zoomed(zoomPercent)
        case .zoomOut:
            await zoom(MTBrowserSettings.steppedZoom(from: zoomPercent, increasing: false))
            return .zoomed(zoomPercent)
        case .scroll(let direction), .triggerPage(let direction):
            let zoom = MTBrowserGeometry.validZoom(engine?.zoomFactor ?? 1)
            let cssViewport = CGSize(width: viewport.width / zoom, height: viewport.height / zoom)
            let page = BrowserScripts.scroll(direction, viewport: cssViewport)
            let script: String
            if case .triggerPage = event, direction == .up || direction == .down,
               BiliDynamicPaging.supports(engine?.currentURL) {
                script = BiliDynamicPaging.script(down: direction == .down, fallback: page)
            } else { script = page }
            _ = try? await engine?.evaluate(script)
            return .scrolled
        case .text(let text):
            guard !text.isEmpty else { return .ignored }
            let result = try? await engine?.evaluate(BrowserScripts.insertText(text))
            return ["input", "textarea", "editable"].contains(result ?? "") ? .textInserted : .ignored
        case .remoteText(let text, let backspaces):
            guard !text.isEmpty || backspaces > 0 else { return .ignored }
            let count = min(backspaces, 128)
            let result = try? await engine?.evaluate(BrowserScripts.remoteText(text, backspaces: count))
            if ["input", "textarea", "editable"].contains(result ?? "") { return .textInserted }
            // 1.3.8 缺陷一：手机点按画布/无 DOM 输入框页面后，手机文字/退格改走与屏幕键盘相同的按键通道。
            // 仅在手机画布输入目标活跃且当前焦点不是可编辑表单元素时启用；OTP/cc/readonly/number
            // 仍被上面的 remoteText 与 canvasTextFallbackAllowed() 拒绝，不放宽（1.4.0 起 password 由 remoteText 直接写入）。
            guard await canvasTextFallbackAllowed() else { return .ignored }
            if count > 0 {
                let editor = fieldEditor
                for _ in 0..<count { editor?.canvasBackspace() }
            }
            if !text.isEmpty { return await typeText(text) ? .textInserted : .ignored }
            return count > 0 ? .textInserted : .ignored
        case .pressEnter:
            let result = try? await engine?.evaluate(BrowserScripts.pressEnter)
            if result == "enter" { return .textInserted }
            // 1.3.8 缺陷一：无 DOM 可编辑元素的手机画布输入目标，回车走屏幕键盘同款真实按键通道
            // （WKWebEngine.typeText 对 "\r" 按 Return 虚拟键码 36 发送 keydown/keypress/keyup）。
            guard await canvasTextFallbackAllowed() else { return .ignored }
            return await typeText("\r") ? .textInserted : .ignored
        case .search(let query):
            return search(query).1
        case .toggleVideoFullscreen:
            guard drmNotice == nil, !textFieldFocused else { return .ignored }
            if isVideoFullscreen { return await goBack() }
            guard let web = engine as? WKWebEngine else { return .ignored }
            if await web.takeBilibiliFullscreen(), generation == inputGeneration { return enterControllerFullscreen() }
            // 非 B 站：对页面里最大的可见视频做控制器级全屏（不依赖站点自己的全屏按钮）。
            if let result = try? await engine?.evaluate(BrowserScripts.genericVideoFullscreen),
               result == "fullscreen", generation == inputGeneration {
                return enterControllerFullscreen()
            }
            return .ignored
        case .toggleSitePanel:
            // Sites/favorites now belong to the shell quick menu; this legacy action is a no-op.
            return .ignored
        case .toggleReadingMode:
            let enabled = await toggleReadingMode()
            return .readingMode(enabled)
        }
    }

    /// 左摇杆停止：从最后一帧活动起重新计时空闲隐藏。
    func cursorSteeringStopped() { noteCursorActivity() }

    /// 移动虚拟光标（摇杆与触摸板共用）。`dx`/`dy` 为视口点位移（y 向下为正）。
    ///
    /// - Parameters:
    ///   - dx: 横向位移（点）。
    ///   - dy: 纵向位移（点）。
    /// - Returns: 是否被接受；shutdown/standby/DRM/非控制器全屏/文本输入/非有限或零位移时为 false。
    /// - Note: 摇杆 60Hz 路径刻意不发布 presentation（`BrowserView` 的 display link 直接重绘）；
    ///   一次性调用方（触摸板 `advanceCursorNormalized`）移动后需自行 `publishPresentation()`。
    @discardableResult
    func advanceCursor(dx: CGFloat, dy: CGFloat) -> Bool {
        guard !didShutdown, !isStandby, drmNotice == nil, (!isVideoFullscreen || isControllerFullscreen),
              textInputActive?() != true, dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return false }
        // 1006.29: 空闲隐藏只停下绘制，位置仍然有效；再次推杆从隐藏位置继续，而不是跳回视口中心。
        if !hasCursorPosition { cursor.position = cursorOrigin }
        cursor.isVisible = true
        hasCursorPosition = true
        cursor.continuous = true
        let target = CGPoint(x: cursor.position.x + dx, y: cursor.position.y + dy)
        // The display-link owner renders continuous positions directly from this state.
        cursor.position = MTBrowserGeometry.clampCursor(target, viewport: viewport)
        cursorRevision &+= 1
        // 摇杆每帧都是真实输入：只刷新倒计时，不发布（视图按显示链路直接渲染）。
        noteCursorActivity()
        return true
    }

    /// 触摸板单指拖动（1.3.6）：归一化位移 × 视口尺寸 × 灵敏度 1.2 → 现有 `advanceCursor`。
    ///
    /// - Parameters:
    ///   - dx: 横向归一化位移（右为正；换算为 `dx × 视口宽 × 1.2` 点）。
    ///   - dy: 纵向归一化位移（下为正；换算为 `dy × 视口高 × 1.2` 点）。
    /// - Returns: 是否被接受；守卫与 `advanceCursor` 一致（shutdown/standby/DRM/文本输入/全屏限制）。
    /// - Note: 触摸板是一次性调用、没有摇杆的 display link，移动后必须发布 presentation，
    ///   否则 `BrowserView` 的覆盖层不会重绘；`advanceCursor` 本身为 60Hz 摇杆路径保持不发布。
    @discardableResult
    func advanceCursorNormalized(dx: Double, dy: Double) -> Bool {
        guard let delta = RemoteCursorMotion.delta(dx: dx, dy: dy, viewport: viewport) else { return false }
        let accepted = advanceCursor(dx: delta.dx, dy: delta.dy)
        if accepted { publishPresentation() }
        return accepted
    }

    /// 手机触摸板/滚动摇杆：按像素滚动当前网页（1.3.7）。
    ///
    /// - Parameter pixels: 像素增量；正数=向下滚动（内容向上）。
    /// - Returns: 是否接受滚动请求；未就绪/无引擎/非有限值/小于半像素返回 false；`evaluate` 抛错仍返回 true。
    /// - Note: WKWebView 不响应 App 内合成的滚动事件（实测 NSApp.postEvent / scrollWheel 均无效），
    ///   因此改用 `window.scrollBy` 脚本，与既有页面翻页/边缘滚动同一条可靠通路。
    /// - Known limitations（O-137-17，1.3.7 已知限制，行为按约定保持）：
    ///   1) `evaluate` 抛错时 `try?` 吞掉错误仍返回 true（不回退原生滚轮、不向手机报失败）；
    ///      滚动是连续/尽力而为输入，WS 连续档也不逐条回 ack。
    ///   2) `window.scrollBy` 只滚动文档（`document.scrollingElement`），页面内独立滚动容器
    ///      （部分站点评论区/信息流）不会跟随；1.3.6 合成滚轮在本机 WKWebView 同样无效，故非回归。
    @discardableResult
    func scrollByPixels(_ pixels: Double) async -> Bool {
        guard !didShutdown, let engine, pixels.isFinite, abs(pixels) >= 0.5 else { return false }
        // 失败也返回 true：尝试过投递即视为已接受（不回落原生投递，也不回 ack false）；见 O-137-17。
        _ = try? await engine.evaluate(BrowserScripts.scrollByPixels(CGFloat(pixels)))
        return true
    }

    /// 虚拟光标当前在目标窗口中的窗口坐标（左下原点），供手机双指滚动落在光标处。
    ///
    /// - Parameters:
    ///   - window: 目标窗口；须与网页视图所在窗口一致。
    /// - Returns: 无光标位置、窗口不匹配、映射闭包未注入或当前不可交互时 `nil`
    ///   （调用方回退 1.3.5 的裁剪中心/内容中心逻辑）。
    /// - Note: 用模型位置 `cursor.position`（视口点，左上原点），不是展示环的动画位置；空闲隐藏不改变
    ///   光标位置，因此隐藏期间滚动仍落在最后一次真实光标处。
    func cursorWindowPoint(in window: NSWindow) -> CGPoint? {
        guard !didShutdown, !isStandby, drmNotice == nil, hasCursorPosition,
              let map = viewportPointToWindow else { return nil }
        return map(cursor.position, window)
    }

    private func moveCursor(_ direction: MTBrowserDirection) -> MTBrowserInputOutcome {
        let previous = cursor
        // 只有从未获得过位置时才从视口中心出现；空闲隐藏/手动隐藏后从隐藏位置继续移动。
        if !hasCursorPosition { cursor.position = cursorOrigin }
        cursor.isVisible = true
        hasCursorPosition = true
        cursor.continuous = false
        noteCursorActivity()
        let delta = MTBrowserGeometry.delta(direction, step: settings.cursorStepPoints)
        let target = CGPoint(x: cursor.position.x + delta.dx, y: cursor.position.y + delta.dy)
        cursor.position = MTBrowserGeometry.clampCursor(target, viewport: viewport)
        if previous != cursor { cursorRevision &+= 1; publishPresentation() }
        // Only scroll when pushing against the matching edge. Do not stall the
        // shell input reader on WebContent IPC or stack up scroll requests.
        guard previous.isVisible, previous.position == cursor.position, !edgeScrollInFlight,
              let engine else { return .cursorMoved }
        edgeScrollInFlight = true
        Task { @MainActor [weak self] in
            guard let self, !self.didShutdown, self.textInputActive?() != true else {
                self?.edgeScrollInFlight = false; return
            }
            defer { self.edgeScrollInFlight = false }
            _ = try? await engine.evaluate(BrowserScripts.edgeScroll(direction))
        }
        return .cursorMoved
    }

    /// 在光标位置点击；光标隐藏时先显示光标。
    ///
    /// - Returns: 处理结果。
    /// - Throws: 无。
    /// - Note: CSS 坐标已按 `pageZoom` 换算，避免缩放后点偏。
    func hover(at point: CGPoint?) {
        guard !didShutdown, let web = engine as? WKWebEngine else { return }
        // Native fullscreen hides Bilibili's own UI; only controller fullscreen keeps the hover path.
        // The forced-visible Bilibili strip belongs to the virtual cursor ring only. A real
        // mouse hover must not set data-mt-controller-hover or the page's auto-hide/preview
        // timeout is overridden and the control bar stays forever.
        web.hover(at: drmNotice == nil && (!isVideoFullscreen || isControllerFullscreen) ? point : nil,
                  forceControllerStrip: cursor.isVisible)
    }

    /// Release the forced Bilibili control strip without sending hover/leave events.
    ///
    /// The ring auto-hides while the page keeps its hover target, so the strip would otherwise
    /// keep overriding B站's own auto-hide and leave its elapsed time on screen.
    func releaseControllerStrip() {
        guard !didShutdown, let web = engine as? WKWebEngine else { return }
        web.releaseControllerStrip()
    }

    /// B站进入系统全屏时改走页内控制器全屏，并关掉系统全屏窗口。
    /// 系统全屏会画出「轻点以退出全屏」，并清掉影院的隐藏菜单栏/Dock（锁定前台）。
    /// - Returns: 已接管时为 `true`（调用方不要再把这次当成系统全屏）。
    @discardableResult
    private func adoptControllerFullscreenReplacingSystem() -> Bool {
        guard !didShutdown, !isControllerFullscreen, !adoptingControllerFullscreen,
              BiliCardNavigation.isDesktop(engine?.currentURL),
              let web = engine as? WKWebEngine else { return false }
        adoptingControllerFullscreen = true
        Task { @MainActor [weak self, weak web] in
            guard let self, let web, !self.didShutdown, !self.isControllerFullscreen else {
                self?.adoptingControllerFullscreen = false
                return
            }
            // closeAllMediaPresentations 会走到页面的 exitFullscreen。页内全屏用 __mtFsEl 假装
            // 处于全屏，这段时间里忽略退出，避免刚展开的画面被系统全屏收尾清掉后只剩黑底。
            _ = try? await web.evaluate("window.__mtFsIgnoreExit = true; '1'")
            web.closePresentations()
            if await web.takeBilibiliFullscreen(), !self.didShutdown {
                _ = self.enterControllerFullscreen()
            }
            self.adoptingControllerFullscreen = false
            Task { @MainActor [weak web] in
                try? await Task.sleep(for: .milliseconds(800))
                _ = try? await web?.evaluate("window.__mtFsIgnoreExit = false; '0'")
            }
        }
        return true
    }

    private func enterControllerFullscreen() -> MTBrowserInputOutcome {
        isControllerFullscreen = true
        isVideoFullscreen = true
        restartCursorIdleWatch(resetActivity: true)
        publishPresentation()
        return .fullscreenEntered
    }

    private func clickAtCursor() async -> MTBrowserInputOutcome {
        let generation = inputGeneration
        guard drmNotice == nil, let engine else { return .ignored }
        let web = engine as? WKWebEngine
        guard web?.acceptsNativeClick != false else { return .ignored }
        if !cursor.isVisible { showCursor() }
        noteCursorActivity()
        stickHandler?(0, 0)
        settleCursor?()
        // Do not let an earlier directional probe move the ring after this A.
        if web != nil { cursorRevision &+= 1 }
        let clickRevision = cursorRevision
        let zoomFactor = engine.zoomFactor
        func stillCurrent() -> Bool {
            !Task.isCancelled && !didShutdown && !isStandby && generation == inputGeneration &&
                cursorRevision == clickRevision && engine.zoomFactor == zoomFactor &&
                drmNotice == nil && textInputActive?() != true && web?.decision == nil && web?.acceptsNativeClick != false
        }
        guard stillCurrent(), !isVideoFullscreen || isControllerFullscreen else { return .ignored }
        let visiblePoint = MTBrowserGeometry.clampCursor(displayedCursorPoint?() ?? cursor.position, viewport: viewport)
        let point = MTBrowserGeometry.cssPoint(viewPoint: visiblePoint, zoomFactor: zoomFactor)
        if let web {
            // A trusted click on B站's fullscreen control calls requestFullscreen().
            // WebKit then opens a system fullscreen space, which draws 「轻点以退出全屏」
            // and drops the cinema presentation lock (hidden menu bar / dock).
            // Use the in-page controller fullscreen instead, and never deliver that click.
            let hit = try? await engine.evaluate(BrowserScripts.fullscreenControl(at: point))
            guard stillCurrent() else { return .ignored }
            if hit == "native" {
                if isControllerFullscreen { return await goBack() }
                if await web.takeBilibiliFullscreen(at: point), generation == inputGeneration {
                    return enterControllerFullscreen()
                }
                if let result = try? await engine.evaluate(BrowserScripts.genericVideoFullscreen),
                   result == "fullscreen", generation == inputGeneration {
                    return enterControllerFullscreen()
                }
                return .ignored
            }
            guard web.nativeClick(at: visiblePoint, allowCardPopup: true, editField: true) else { return .ignored }
        } else {
            let hit = try? await engine.evaluate(BrowserScripts.fullscreenControl(at: point))
            guard stillCurrent() else { return .ignored }
            if hit == "native" {
                if isControllerFullscreen { return await goBack() }
                if let result = try? await engine.evaluate(BrowserScripts.genericVideoFullscreen),
                   result == "fullscreen", generation == inputGeneration {
                    return enterControllerFullscreen()
                }
                return .ignored
            }
            guard let clicked = try? await engine.evaluate(BrowserScripts.click(at: point, zoomFactor: zoomFactor)),
                  clicked != "miss" else { return .ignored }
        }
        telemetry.clicks += 1
        MTLog.info("browser.click", ["zoom": "\(zoomPercent)"])
        return .clicked
    }

    /// 手机点按浏览器/光标界面：把虚拟光标移到点按处，再按一次 A。
    ///
    /// - Parameters:
    ///   - point: 目标窗口内容区坐标（AppKit 左下原点；与 `RemoteGesture.point` 的约定一致）。
    ///   - window: 目标窗口；普通影院窗口或 `nativeBrowserKey` 原生全屏 WK 窗口。
    /// - Returns: 后续 A 的处理结果；点不在网页内（浏览器顶栏/chrome）、越界或不可交互时 `.ignored`。
    /// - Note: 先发布并 settle 光标，等展示环上的 `displayedCursorPoint` 落到点按处后再走
    ///   `handle(.confirm)`，让全屏控件特殊处理、页面/种子 decision、失败重试与原生点击都沿用 A 的语义。
    ///   不移动系统鼠标；换算失败时不改变光标位置、不点击。
    func tap(atWindowPoint point: CGPoint, in window: NSWindow) async -> MTBrowserInputOutcome {
        guard !didShutdown, !isStandby, drmNotice == nil, textInputActive?() != true,
              point.x.isFinite, point.y.isFinite,
              let mapped = windowPointToViewport?(point, window) else { return .ignored }
        let target = MTBrowserGeometry.clampCursor(mapped, viewport: viewport)
        // A point tap is explicit: stop any held-stick motion so the ring cannot drift away
        // from the tapped location before A fires.
        stickHandler?(0, 0)
        cursor.position = target
        cursor.isVisible = true
        hasCursorPosition = true
        cursor.continuous = false
        cursorRevision &+= 1
        noteCursorActivity()
        publishPresentation()
        settleCursor?()
        // clickAtCursor() clicks at displayedCursorPoint (the ring), never the model position.
        // The display owner may apply the published presentation a run-loop turn later, so wait
        // briefly until the ring actually sits on the tap point instead of pressing A on the old
        // position. No overlay (displayedCursorPoint == nil) falls back to cursor.position.
        var aligned = false
        for _ in 0..<3 {
            guard let displayed = displayedCursorPoint?() else { aligned = true; break }
            if abs(displayed.x - cursor.position.x) <= 1, abs(displayed.y - cursor.position.y) <= 1 {
                aligned = true
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
            settleCursor?()
        }
        if !aligned {
            // Still on the old ring after the short wait: never press A at the wrong place.
            guard let displayed = displayedCursorPoint?(),
                  abs(displayed.x - cursor.position.x) <= 1,
                  abs(displayed.y - cursor.position.y) <= 1 else { return .ignored }
        }
        guard !Task.isCancelled, !didShutdown else { return .ignored }
        return await handle(.confirm)
    }

    // MARK: - 引擎事件与网页桥

    /// 处理引擎事件。
    ///
    /// - Parameter event: 引擎事件。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 事件处理不得阻塞；异步探测放到独立任务。
    private func receive(_ event: MTBrowserEngineEvent) {
        switch event {
        case .started(let startedURL):
            inputGeneration = UUID()
            // 1.3.8 缺陷一：导航开始即清除手机画布输入目标，避免手机文字/回车落到新页面。
            clearRemoteCanvasTarget()
            blockFullscreenUntilInactive = false
            drmNotice = nil
            lastError = nil
            if let startedURL { lastNavigationURL = startedURL }
            recoveringEpoch = nil
            navigationStartedAt = ProcessInfo.processInfo.systemUptime
            telemetry.navigations += 1
            navigationEpoch = UUID()
            navigationSettled = false
            navigationEventsSeen = 1
            committedNavigation = false
            // 自动恢复产生的内部重载保留“正在恢复”提示与恢复计数；用户主动导航已在入口重置。
            if stallRecoveryAttempts == 0 { notice = nil }
            if isControllerFullscreen {
                isControllerFullscreen = false
                isVideoFullscreen = false
                restartCursorIdleWatch(resetActivity: false)
            }
            if textFieldFocused {
                textFieldFocused = false; textFieldLabel = ""
            }
            applySiteProfileForCurrentURL()
            beginLoadWatchdog()
            publishPresentation()
        case .committed(let url):
            resourceDocumentURL = url
            navigationEventsSeen += 1
            committedNavigation = true
            // A rendered page is usable even when an iframe, video or analytics request keeps
            // WebKit loading. Never replace it with an automatic reload while the user reads it.
            cancelLoadWatchdog()
            Task { @MainActor [weak self] in await self?.injectSiteOptimizationIfNeeded() }
            publishPresentation()
        case .finished(let url, let title):
            if let recovering = recoveringEpoch, recovering == navigationEpoch {
                // 挂起恢复期间旧导航的迟到完成事件：忽略，等新导航 started。
                MTLog.debug("browser.load.staleFinishedIgnored", [:])
                return
            }
            if let url { lastNavigationURL = url }
            if notice?.kind == .navigationFailed || notice?.kind == .processFailed {
                notice = nil; MTLog.info("alert.falsePositive", ["reason": "loadFinished"])
            }
            lastError = nil
            navigationSettled = true
            navigationEventsSeen += 1
            cancelLoadWatchdog()
            refreshMediaState()
            recordLoad(durationMs: navigationDurationMs(), failed: false)
            processRecoveryAttempts = 0
            if didRecoverInThisNavigation {
                telemetry.recoveredStalls += 1
                didRecoverInThisNavigation = false
                notice = nil
                MTLog.info("alert.falsePositive", ["reason": "loadRecovered"])
            }
            showingHomePage = url.map { !MTBrowserLocation.isRecordable($0) } ?? true
            if let url, recents.record(url, title: title) {
                recents.save()
            }
        case .failed(let failedURL, let error):
            if let recovering = recoveringEpoch, recovering == navigationEpoch {
                MTLog.debug("browser.load.staleFailedIgnored", [:])
                return
            }
            lastNavigationURL = failedURL ?? lastNavigationURL
            let duration = navigationDurationMs()
            lastError = error
            navigationSettled = true
            navigationEventsSeen += 1
            cancelLoadWatchdog()
            recordLoad(durationMs: duration, failed: true)
            notice = MTBrowserNotice(kind: .navigationFailed, title: error.message,
                                     detail: "按 A 重试，按 B 返回。" + userDetail(for: error))
            MTLog.warn("browser.load.failed", ["code": "\(error.code)", "ms": "\(Int(duration))"])
        case .navigationCancelled:
            navigationSettled = true
            navigationStartedAt = nil
            recoveringEpoch = nil
            didRecoverInThisNavigation = false
            cancelLoadWatchdog()
        case .titleChanged:
            navigationEventsSeen += 1
        case .urlChanged(let url):
            navigationEventsSeen += 1
            // SPA 站内跳转（history.pushState）不会触发完整导航；命中不同站点档案时立即重放。
            if navigationSettled, let url, !resourceModules.isEmpty, let previous = resourceDocumentURL, previous != url {
                // pushState/BFCache can change the allowed path without a new document.
                // Discard prior document side effects rather than reusing them outside the grant.
                let applies: (MTBrowserResourceModule, URL) -> Bool = { m, u in m.patterns.contains { $0.matches(u) } }
                resourceDocumentURL = url
                if resourceModules.contains(where: { applies($0, previous) && !applies($0, url) }), let web = engine as? WKWebEngine {
                    replaceWebDocument(web, url: url); return
                }
                (engine as? WKWebEngine)?.applyResources(resourceModules)
            }
            if navigationSettled, let url, url != lastOptimizedURL {
                applySiteProfileForCurrentURL()
                Task { @MainActor [weak self] in await self?.injectSiteOptimizationIfNeeded(force: true) }
            }
        case .loadingChanged(let loading, _):
            navigationEventsSeen += 1
            // 静默取消：loading 变 false 却没有 finished/failed。延迟 1.5s 判定为静默挂起，
            // 避免把“finished 稍后才到”的正常页面误报。
            if !loading, !committedNavigation, !navigationSettled, navigationEventsSeen > 1 {
                scheduleSilentStallCheck()
            }
        case .fullscreenChanged(let active):
            if active, adoptControllerFullscreenReplacingSystem() { break }
            guard !isControllerFullscreen else { break }
            if !active { blockFullscreenUntilInactive = false }
            guard !active || (!mediaSuspended && !blockFullscreenUntilInactive) else { break }
            isVideoFullscreen = active
            restartCursorIdleWatch(resetActivity: active)
            publishPresentation()
        case .message(let name, let body):
            guard name == BrowserScripts.bridgeName else { return }
            handleBridge(body)
        case .processTerminated:
            mediaSuspended = true
            isPlaying = false
            telemetry.processTerminations += 1
            navigationSettled = true
            navigationEventsSeen += 1
            cancelLoadWatchdog()
            MTLog.warn("browser.processTerminated", ["attempt": "\(processRecoveryAttempts)"])
            if processRecoveryAttempts < 2 {
                processRecoveryAttempts += 1
                telemetry.processRecoveries += 1
                // Recovery is silent unless it fails or the replacement load stalls.
                publishPresentation()
                MTLog.info("browser.recovery.process", ["attempt": "\(processRecoveryAttempts)"])
                scheduleProcessRecovery(epoch: navigationEpoch)
            } else {
                lastError = MTError(code: .internalError,
                                    message: BrowserStrings.Error.processTerminated)
                notice = MTBrowserNotice(kind: .processFailed,
                                         title: BrowserStrings.Notice.processFailedTitle,
                                         detail: BrowserStrings.Notice.processFailedDetail)
                MTLog.warn("browser.recovery.process.giveUp", [:])
            }
        case .decisionsChanged:
            if hasTorrentDecision {
                inputGeneration = UUID()
                stickHandler?(0, 0)
            }
        case .downloadStatus(let title, let detail):
            if notice?.kind != .navigationFailed, notice?.kind != .processFailed {
                showTransientNotice(.init(kind: .pageDialog, title: title, detail: detail), seconds: 5)
            }
        case .unsupported(let explanation):
            showLimitation(explanation)
        case .popupBlocked:
            telemetry.popupsBlocked += 1
            MTLog.info("browser.popup.blocked", [:])
        case .blockedLink:
            showLimitation("此链接需要在外部应用中打开，当前网页不受影响。")
            MTLog.info("browser.link.blocked", ["reason": "scheme"])
        case .dialog(let kind, _):
            telemetry.dialogsSuppressed += 1
            MTLog.info("browser.dialog", ["kind": kind])
        }
        publishState()
        publishPresentation()
    }

    // MARK: - 加载监控与自动恢复

    /// 用户主动导航（打开/刷新/回首页/关页/前进后退）时复位自动恢复计数与提示。
    ///
    /// - Note: 自动恢复产生的内部重载**不得**调用本方法，否则会重置“只恢复一次”的计数，
    ///   形成无限重载循环（见 1005.7 代码审查 P0-2）。
    private func resetForUserNavigation() {
        inputGeneration = UUID()
        navigationEpoch = UUID()
        navigationSettled = true
        // 1.3.8：换页/关闭网页后旧的手机画布输入目标失效，避免手机文字落到新页面。
        clearRemoteCanvasTarget()
        processRecoveryAttempts = 0
        stallRecoveryAttempts = 0
        didRecoverInThisNavigation = false
        notice = nil
        cancelLoadWatchdog()
    }

    /// 清除导航级提示（不重置恢复计数）。
    private func resetLoadNotice() {
        notice = nil
    }

    /// 面向用户的错误详情：不把底层错误码直接塞给用户。
    private func userDetail(for error: MTError) -> String {
        switch error.knownCode {
        case .timeout: return BrowserStrings.Error.timeoutDetail
        case .dependencyUnavailable: return BrowserStrings.Error.networkDetail
        case .badRequest: return BrowserStrings.Error.badURLDetail
        default: return BrowserStrings.Notice.slowDetail
        }
    }

    /// 导航耗时（毫秒）；没有进行中的导航时为 0。
    private func navigationDurationMs() -> Double {
        guard let startedAt = navigationStartedAt else { return 0 }
        return max(0, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
    }

    /// 记录一次加载耗时。
    private func recordLoad(durationMs: Double, failed: Bool) {
        navigationStartedAt = nil
        telemetry.lastLoadMs = durationMs
        telemetry.totalLoadMs += durationMs
        telemetry.loadSamples += 1
        if !failed { telemetry.finished += 1 } else { telemetry.failed += 1 }
        MTLog.info(failed ? "browser.load.failed.end" : "browser.load.finished",
                   ["ms": "\(Int(durationMs))", "committed": committedNavigation ? "1" : "0"])
    }

    /// 启动加载看门狗：记录提交前慢加载，真正挂起时静默恢复一次。
    private func beginLoadWatchdog() {
        loadWatchdog?.cancel()
        loadWatchdogToken = UUID()
        let token = loadWatchdogToken
        let epoch = navigationEpoch
        let slow = settings.slowLoadSeconds
        let stall = settings.stallRecoverySeconds
        loadWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(slow * 1000)))
            guard let self, !Task.isCancelled, self.loadWatchdogToken == token, !self.didShutdown,
                  self.navigationEpoch == epoch, !self.navigationSettled else { return }
            self.markLoadSlow()
            let remaining = max(0.5, stall - slow)
            try? await Task.sleep(for: .milliseconds(Int(remaining * 1000)))
            guard !Task.isCancelled, self.loadWatchdogToken == token, !self.didShutdown,
                  self.navigationEpoch == epoch, !self.committedNavigation, !self.navigationSettled else { return }
            self.recoverFromStalledLoad(reason: "noCommit")
        }
    }

    private func cancelLoadWatchdog() {
        loadWatchdog?.cancel()
        loadWatchdog = nil
    }

    /// 慢阈值仍未完成：给出“加载较慢”的可见提示（不打断加载）。
    private func markLoadSlow() {
        guard notice == nil, !didShutdown else { return }
        telemetry.slowLoads += 1
        MTLog.warn("browser.load.slow", ["committed": committedNavigation ? "1" : "0"])
        // The toolbar spinner already communicates progress; do not cover the page.
    }

    /// 静默挂起检测：loading 结束但没有任何 finished/failed 事件。
    private func scheduleSilentStallCheck() {
        let epoch = navigationEpoch
        let token = UUID()
        silentCheckToken = token
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !self.didShutdown, self.silentCheckToken == token,
                  self.navigationEpoch == epoch, !self.committedNavigation, !self.navigationSettled,
                  self.engine?.isLoading == false else { return }
            self.recoverFromStalledLoad(reason: "silentCancel")
        }
    }

    /// 挂起恢复：第一次自动忽略缓存重载；第二次给出明确失败提示（不无限重载）。
    private func recoverFromStalledLoad(reason: String) {
        guard !didShutdown, !navigationSettled else { return }
        MTLog.warn("browser.load.stalled", ["attempt": "\(stallRecoveryAttempts)", "reason": reason,
                                            "committed": committedNavigation ? "1" : "0"])
        if stallRecoveryAttempts < 1, let target = lastNavigationURL {
            stallRecoveryAttempts += 1
            didRecoverInThisNavigation = true
            telemetry.stalled += 1
            // Do not announce an automatic retry as a user-visible incident.
            publishPresentation()
            MTLog.info("browser.recovery.stall", ["method": "stopAndReload", "reason": reason])
            // 先停掉卡住的请求（避免 WebKit 立即以错误页 didFinish），短延迟后发一条新导航；
            // 旧代际的 late finished/failed 事件在 receiving 阶段被忽略。
            recoveringEpoch = navigationEpoch
            engine?.stopLoading()
            let epoch = navigationEpoch
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !self.didShutdown, self.navigationEpoch == epoch,
                      self.recoveringEpoch == epoch, !self.navigationSettled else { return }
                self.engine?.recoverLoad(target)
                self.beginLoadWatchdog()
            }
            return
        }
        telemetry.stalled += 1
        telemetry.failed += 1
        navigationSettled = true
        engine?.stopLoading()
        lastError = MTError(code: .timeout, message: BrowserStrings.Error.timeout,
                           detail: BrowserStrings.Error.timeoutDetail)
        notice = MTBrowserNotice(kind: .navigationFailed, title: BrowserStrings.Notice.failedTitle,
                                 detail: "网页没有响应。按 A 重试，按 B 返回。")
        cancelLoadWatchdog()
        MTLog.warn("browser.load.stalled.giveUp", ["reason": reason])
        publishPresentation()
        publishState()
    }

    /// 进程崩溃后的自动恢复：短暂等待后重载当前页；只在没有新导航时代际不变时执行。
    private func scheduleProcessRecovery(epoch: UUID) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !self.didShutdown, !self.isStandby, self.navigationEpoch == epoch else { return }
            MTLog.info("browser.recovery.process.reload", [:])
            self.engine?.reload()
        }
    }

    func resolveDecision(_ id: UUID, value: String?) { (engine as? WKWebEngine)?.resolveDecision(id, value: value) }
    private func showLimitation(_ detail: String) {
        guard notice == nil, shownLimitations.insert(detail).inserted else { return }
        showTransientNotice(.init(kind: .pageDialog, title: "浏览器限制", detail: detail))
    }

    /// 短暂显示一条提示（几秒后自动消失）。
    private func showTransientNotice(_ value: MTBrowserNotice, seconds: Double = 3.5) {
        notice = value
        transientNoticeToken = UUID()
        let epoch = navigationEpoch
        let token = transientNoticeToken
        publishPresentation()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard let self, !self.didShutdown, self.transientNoticeToken == token, self.navigationEpoch == epoch,
                  self.notice == value else { return }
            self.notice = nil
            self.publishPresentation()
        }
    }

    /// 退出时把遥测写进日志（便于验收脚本汇总错误率/耗时）。
    private func logTelemetry() {
        MTLog.info("browser.telemetry", [
            "navigations": "\(telemetry.navigations)",
            "finished": "\(telemetry.finished)",
            "failed": "\(telemetry.failed)",
            "stalled": "\(telemetry.stalled)",
            "recoveredStalls": "\(telemetry.recoveredStalls)",
            "processTerminations": "\(telemetry.processTerminations)",
            "popupsBlocked": "\(telemetry.popupsBlocked)",
            "clicks": "\(telemetry.clicks)",
            "focusJumps": "\(telemetry.focusJumps)",
            "jsErrors": "\(telemetry.jsErrors)",
            "siteProfileApplies": "\(telemetry.siteProfileApplies)",
            "avgLoadMs": "\(Int(telemetry.averageLoadMs))",
        ])
    }

    /// 当前遥测快照（自检/验收用）。
    func telemetrySnapshot() -> MTBrowserTelemetry { telemetry }

    /// 当前状态提示（测试/自检用）。
    var currentNotice: MTBrowserNotice? { notice }

    // MARK: - 专属网站优化 / 插件接口

    var activeResourceModuleIDs: [String] { resourceModules.map(\.id) }
    var pageHints: [String] {
        guard let url = currentLink?.url else { return [] }
        return resourceModules.filter { $0.patterns.contains { $0.matches(url) } }.flatMap(\.hints)
    }

    func replaceResourceModules(_ next: [MTBrowserResourceModule]) {
        guard !didShutdown else { return }
        var seen = Set<String>()
        let candidates = next.filter { $0.isValid && seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
        guard resourceModules != candidates else { return }
        let old = resourceModules
        let previousHook = pluginRegistry.onContributionsChanged
        pluginRegistry.onContributionsChanged = nil
        for module in old { pluginRegistry.unregister(id: module.id) }
        resourceModules = candidates.filter { module in
            !pluginRegistry.statuses.contains { $0.manifest.id == module.id } &&
                (try? pluginRegistry.register(ResourceProfilePlugin(module))) == true
        }
        pluginRegistry.onContributionsChanged = previousHook
        // Arbitrary JS side effects cannot reliably be undone; destroy its document and BFCache.
        if !old.isEmpty, let web = engine as? WKWebEngine {
            replaceWebDocument(web, url: currentLink?.url)
        } else {
            siteContributionsChanged()
            (engine as? WKWebEngine)?.applyResources(resourceModules)
        }
    }

    private func replaceWebDocument(_ web: WKWebEngine, url: URL?) {
        resourceDocumentURL = nil
        stopMedia(); web.tearDown(); mediaSuspended = false
        let replacement = WKWebEngine(); engine = replacement
        configure(replacement); onSurfaceChanged?(replacement.view)
        if let url { open(url) } else { loadHome() }
    }

    /// 当前是否启用方向键焦点导航（站点档案可覆盖全局设置）。
    var focusNavigationEnabled: Bool {
        activeSiteProfile?.actions.focusNavigation ?? settings.focusNavigation
    }

    /// 合并用户站点档案 + 插件贡献后的文档级规则（用户在前，插件在后）。
    private func siteRules() -> [BrowserScripts.SiteRule] {
        var rules: [BrowserScripts.SiteRule] = []
        for profile in siteProfileStore.enabled {
            let hasCSS = !(profile.actions.injectCSS?.isEmpty ?? true)
            let hasJS = !(profile.actions.injectJS?.isEmpty ?? true)
            let hide = profile.actions.hideSelectors ?? []
            guard hasCSS || hasJS || !hide.isEmpty else { continue }
            rules.append(BrowserScripts.SiteRule(patterns: profile.patterns,
                                                 css: profile.actions.injectCSS,
                                                 js: profile.actions.injectJS,
                                                 hideSelectors: hide))
        }
        rules += pluginRegistry.siteRules()
        return rules
    }

    /// 当前地址命中的站点优化档案（用户档案优先于插件档案）。
    private func matchedSiteProfile(for url: URL?) -> MTBrowserSiteProfile? {
        if let profile = siteProfileStore.profile(for: url) { return profile }
        guard let url else { return nil }
        return pluginRegistry.siteProfiles().first { $0.matches(url) }
    }

    /// 导航开始时应用当前站点的缩放/阅读模式覆盖，并记录活动档案。
    private func applySiteProfileForCurrentURL() {
        guard !didShutdown else { return }
        let profile = matchedSiteProfile(for: engine?.currentURL)
        activeSiteProfile = profile
        guard let profile else {
            // 离开站点档案覆盖范围：恢复全局缩放/阅读模式偏好，避免“档案设置粘住”。
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.profileZoomApplied {
                    self.profileZoomApplied = false
                    await self.setZoom(self.settings.zoomPercent, persist: false)
                }
                if self.profileReadingApplied {
                    self.profileReadingApplied = false
                    await self.setReadingMode(self.settings.readingMode, persist: false)
                }
            }
            return
        }
        telemetry.siteProfileApplies += 1
        MTLog.info("browser.siteProfile.applied", ["id": profile.id])
        if profile.actions.zoomPercent != nil { profileZoomApplied = true }
        if profile.actions.readingMode != nil { profileReadingApplied = true }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let zoom = profile.actions.zoomPercent { await self.setZoom(zoom, persist: false) }
            if let reading = profile.actions.readingMode { await self.setReadingMode(reading, persist: false) }
        }
    }

    /// 对当前已加载页面重放站点优化（样式 + 脚本）。文档开始时已注入则跳过，force 强制重放。
    private func injectSiteOptimizationIfNeeded(force: Bool = false) async {
        guard !didShutdown, let engine, let url = engine.currentURL else { return }
        if !force, lastOptimizedURL == url { return }
        lastOptimizedURL = url
        let matched = siteRules().filter { rule in rule.patterns.contains { $0.matches(url) } }
        guard !matched.isEmpty else {
            if force {
                // 档案被禁用/删除：撤掉当前页已注入的站点样式，避免残留。
                _ = try? await engine.evaluate("document.getElementById('mt-site-optimization')?.remove(); 'ok'")
            }
            return
        }
        let css = matched.compactMap(\.css).joined(separator: "\n")
        let js = matched.compactMap(\.js).joined(separator: "\n")
        let hide = matched.flatMap { $0.hideSelectors ?? [] }
        let installed = (try? await engine.evaluate("!!window.__mtSiteOptimizationInstalled")) == "1"
        if installed && !force { return }
        _ = try? await engine.evaluate(BrowserScripts.applySiteOptimizationNow(css: css, js: js,
                                                                              hideSelectors: hide))
        MTLog.info("browser.siteProfile.reapplied", ["force": force ? "1" : "0"])
    }

    /// 站点档案/插件贡献变化：重装文档脚本并对当前页立即生效。
    private func siteContributionsChanged() {
        guard !didShutdown else { return }
        installScripts()
        lastOptimizedURL = nil
        applySiteProfileForCurrentURL()
        Task { @MainActor [weak self] in await self?.injectSiteOptimizationIfNeeded(force: true) }
        publishPresentation()
    }

    /// 对外：当前全部站点档案（含内置与插件注册的）。
    var siteProfileList: [MTBrowserSiteProfile] {
        siteProfileStore.all + pluginRegistry.siteProfiles()
    }

    /// 对外：新增/替换站点档案。
    func setSiteProfile(_ profile: MTBrowserSiteProfile) async throws {
        _ = try await siteProfileStore.upsert(profile)
        siteContributionsChanged()
    }

    /// 对外：删除/禁用站点档案。
    func removeSiteProfile(id: String) async throws {
        _ = try await siteProfileStore.remove(id: id)
        siteContributionsChanged()
    }

    /// 对外：启用/禁用站点档案。
    func setSiteProfileEnabled(id: String, enabled: Bool) async throws {
        _ = try await siteProfileStore.setEnabled(enabled, id: id)
        siteContributionsChanged()
    }

    /// 对外：立即对当前页重放站点优化。
    func applySiteOptimization() async {
        siteContributionsChanged()
        await injectSiteOptimizationIfNeeded(force: true)
    }

    // MARK: - 焦点导航 / 视频控制

    /// 方向键焦点导航：跳到方向上最近的可交互元素，并把光标同步到元素中心。
    ///
    /// - Parameter direction: 方向。
    /// - Returns: `.focusMoved`；没有可跳转元素时回退为普通光标移动。
    /// - Note: 只读 DOM + 注入高亮样式；不触发点击，A 键仍走现有点击链路。
    private func focusJump(_ direction: MTBrowserDirection) async -> MTBrowserInputOutcome {
        guard !didShutdown, drmNotice == nil, focusNavigationEnabled, let engine else {
            return moveCursor(direction)
        }
        let zoom = MTBrowserGeometry.validZoom(engine.zoomFactor)
        let generation = inputGeneration
        let revision = cursorRevision
        let reply = try? await engine.evaluate(BrowserScripts.focusJump(direction))
        guard !Task.isCancelled, !didShutdown, !isStandby, generation == inputGeneration,
              revision == cursorRevision, zoom == MTBrowserGeometry.validZoom(engine.zoomFactor),
              drmNotice == nil, textInputActive?() != true else { return .ignored }
        guard let raw = reply, let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["hit"] as? Bool) == true,
              let x = object["x"] as? NSNumber, let y = object["y"] as? NSNumber else {
            return moveCursor(direction)
        }
        let target = CGPoint(x: CGFloat(x.doubleValue) * zoom, y: CGFloat(y.doubleValue) * zoom)
        cursor.position = MTBrowserGeometry.clampCursor(target, viewport: viewport)
        cursor.isVisible = true
        hasCursorPosition = true
        cursor.continuous = false
        cursorRevision &+= 1
        telemetry.focusJumps += 1
        noteCursorActivity()
        publishPresentation()
        MTLog.debug("browser.focus.jump", ["dir": "\(direction)", "jumps": "\(telemetry.focusJumps)"])
        return .focusMoved
    }

    /// 切换页面当前可见视频的播放/暂停（Start 键在浏览器路由里的语义）。
    private func toggleVideoPlayback() async -> MTBrowserInputOutcome {
        guard !didShutdown, drmNotice == nil, !textFieldFocused else { return .ignored }
        let generation = inputGeneration
        guard let result = try? await engine?.callAsync(BrowserScripts.toggleVideoPlayback),
              !didShutdown, generation == inputGeneration, drmNotice == nil, !textFieldFocused else { return .ignored }
        if result == "pending" { return .ignored }
        guard result == "playing" || result == "paused" else {
            showLimitation("请使用嵌入播放器自带的播放按钮。")
            return .ignored
        }
        telemetry.videoPlaybackToggles += 1
        let playing = result == "playing"
        MTLog.info("browser.video.playback", ["state": result])
        return .playbackToggled(playing)
    }

    /// 处理网页桥上报。
    ///
    /// - Parameter body: 网页 `postMessage` 的 JSON 字符串。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 未知消息丢弃；不执行网页内容，不写日志明文。
    private func handleBridge(_ body: String) {
        switch MTBrowserBridgeMessage.parse(body) {
        case .drm:
            // 1006.5：encrypted 只说明站点尝试播放受保护内容，不等于播放失败。
            // 不覆盖页面，让站点自行完成 EME 授权、购买或显示它自己的错误界面。
            MTLog.debug("browser.media.encrypted", [:])
        case .nativeActivation:
            guard mediaSuspended, !isStandby, !didShutdown else { return }
            mediaSuspended = false; engine?.resumeMedia()
        case .mediaActivity: refreshMediaState()
        case .mediaError(let code):
            // NotSupportedError 也可能来自单一编码/源地址，不能据此断言“没有版权”。
            // 网页自己的播放器最了解上下文；这里只保留无内容的诊断计数。
            MTLog.debug("browser.media.error", ["code": code])
        case .fullscreen(let active):
            if active, adoptControllerFullscreenReplacingSystem() { break }
            guard !isControllerFullscreen else { break }
            if !active { blockFullscreenUntilInactive = false }
            guard !active || (!mediaSuspended && !blockFullscreenUntilInactive) else { break }
            isVideoFullscreen = active
            restartCursorIdleWatch(resetActivity: active)
            publishPresentation()
        case .textFocus(let active, let label):
            textFieldFocused = active
            textFieldLabel = active ? label : ""
            // 屏幕键盘/网页输入框会话接管输入时暂停空闲隐藏，避免正在输入圆环消失；
            // 会话结束后由下一次真实输入重新计时（页面 focus 事件不算用户活动）。
            if active { cancelCursorIdleHide() }
            publishPresentation()
        case .jsError:
            // 只统计次数；前 5 次与每 25 次记一条日志，避免吵闹页面刷日志。
            telemetry.jsErrors += 1
            let count = telemetry.jsErrors
            if count <= 5 || count % 25 == 0 {
                MTLog.warn("browser.js.error", ["count": "\(count)"])
            }
        case .unknown:
            break
        }
    }

    private func refreshMediaState() {
        guard !didShutdown, !mediaSuspended, mediaQueryTask == nil else { return }
        mediaQueryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            guard !Task.isCancelled, let self else { return }
            self.mediaQueryTask = nil
            let generation = UUID(), epoch = self.navigationEpoch
            self.mediaQueryGeneration = generation
            (self.engine as? WKWebEngine)?.queryMedia { [weak self] playing in
                guard let self, self.mediaQueryGeneration == generation, self.navigationEpoch == epoch,
                      !self.didShutdown, !self.mediaSuspended else { return }
                self.isPlaying = playing
            }
        }
    }

    // MARK: - 自检

    /// 生成模块自检项与指标。
    ///
    /// - Returns: 自检结果；页面未加载时 `browser.page` 失败。
    /// - Throws: 无。
    /// - Note: 会执行只读脚本探测，不导航、不写盘。
    func diagnostics() async -> MTBrowserDiagnostics {
        var result = MTBrowserDiagnostics()
        result.add("browser.engine", ok: engine != nil && !didShutdown,
                   detail: didShutdown ? BrowserStrings.Health.engineTornDown : nil)
        result.add("browser.page", ok: engine?.currentURL != nil,
                   detail: engine?.currentURL == nil ? BrowserStrings.Health.homeNotLoaded : nil)
        result.metrics["zoomPercent"] = Double(zoomPercent)
        result.metrics["recentCount"] = Double(recents.visits.count)
        result.metrics["cursorVisible"] = cursor.isVisible ? 1 : 0
        result.metrics["navigations"] = Double(telemetry.navigations)
        result.metrics["failed"] = Double(telemetry.failed)
        result.metrics["failureRate"] = telemetry.failureRate
        result.metrics["stalled"] = Double(telemetry.stalled)
        result.metrics["recoveredStalls"] = Double(telemetry.recoveredStalls)
        result.metrics["processTerminations"] = Double(telemetry.processTerminations)
        result.metrics["avgLoadMs"] = telemetry.averageLoadMs
        result.add("browser.loadNotice", ok: true, detail: notice?.title)
        let enabledProfiles = siteProfileStore.enabled.count
        result.metrics["siteProfiles"] = Double(siteProfileList.count)
        result.metrics["siteProfilesEnabled"] = Double(enabledProfiles)
        result.metrics["siteProfileApplies"] = Double(telemetry.siteProfileApplies)
        result.add("browser.siteProfiles", ok: true,
                   detail: "启用 \(enabledProfiles) / 共 \(siteProfileList.count)；当前 \(activeSiteProfile?.name ?? "无")")
        let pluginStatuses = pluginRegistry.statuses
        result.metrics["plugins"] = Double(pluginStatuses.count)
        result.metrics["pluginsEnabled"] = Double(pluginStatuses.filter(\.enabled).count)
        result.add("browser.plugins", ok: true,
                   detail: pluginStatuses.isEmpty ? "未注册插件"
                       : pluginStatuses.map { "\($0.manifest.id):\($0.enabled ? "on" : "off")" }.joined(separator: ","))
        if let engine, !didShutdown {
            if let json = try? await engine.callAsync(BrowserScripts.drmProbe) {
                let systems = BrowserDRMPolicy.supportedKeySystems(from: json)
                result.metrics["drmKeySystems"] = Double(systems.count)
                result.add("browser.drmProbe", ok: true, detail: systems.isEmpty ? nil : "可用密钥系统 \(systems.count) 个")
            }
            if let page = try? await engine.callAsync(BrowserScripts.pageProbe) {
                result.add("browser.document", ok: page != nil, detail: page)
            }
        }
        return result
    }

    // MARK: - 广播

    /// 发布当前状态。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 线程安全的 Hub 投递。
    private func publishState() {
        stateHub.publish(state)
    }

    /// 发布当前展示状态。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 每次展示变化都重新计算，视图因此可无状态渲染。
    private func publishPresentation() {
        eventHub.publish(.presentationChanged(presentation))
    }

    #if DEBUG
    // MARK: - 测试台钩子（仅 DEBUG；release 构建不包含）

    /// 当前视口尺寸，供测试台校准光标坐标。
    var debugViewportSize: CGSize { viewport }

    /// 引擎实例，供测试台执行 DOM 断言/进程终止注入。
    var debugEngine: (any MTBrowserEngine)? { engine }

    /// 隔离测试钩子：覆盖普通网页光标空闲隐藏时长（秒），避免真实等待 13 秒。
    ///
    /// - Note: 只影响普通网页计时；视频全屏固定 2.5 秒。不改变可见性语义。
    var debugCursorIdleSeconds: Double?

    /// 直接把虚拟光标放到指定位置（绕过摇杆积分，保证测试可复现）。
    ///
    /// - Note: 测试台摆放光标不是用户活动：不启动空闲隐藏计时，并取消已有计时，
    ///   保证“摆放 → 断言”之间状态稳定。
    func debugSetCursor(_ point: CGPoint, visible: Bool) {
        guard !didShutdown else { return }
        cancelCursorIdleHide()
        cursor.position = MTBrowserGeometry.clampCursor(point, viewport: viewport)
        cursor.isVisible = visible
        hasCursorPosition = true
        cursor.continuous = false
        cursorRevision &+= 1
        publishPresentation()
    }

    /// 当前光标状态快照。
    var debugCursor: MTBrowserCursorState { cursor }
    #endif
}
