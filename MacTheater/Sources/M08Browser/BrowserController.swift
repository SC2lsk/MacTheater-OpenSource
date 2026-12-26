// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserController.swift · 责任: 冻结协议实现与外壳集成入口

import AppKit
import ContractKit
import CoreKit
import Foundation
import WebKit

/// 浏览器控制器：外壳只依赖本类型与 ``MTBrowserControlling``。
///
/// - Note: 除冻结协议外，所有交互入口都标注 `@MainActor`；网页引擎在内部创建，
/// 外壳不接触 WKWebView。释放前必须调用 ``shutdown()``，否则网页进程可能滞后回收。
public final class BrowserController: MTBrowserControlling, @unchecked Sendable {
    /// 默认最近访问文件：`~/Library/Application Support/MacTheater/browser/recents.json`。
    ///
    /// - Note: 数据文件，不属于系统设置；不需要 M14 状态引擎登记。
    static var defaultRecentsURL: URL {
        MTConfigPath.fileURL.deletingLastPathComponent()
            .appendingPathComponent("browser", isDirectory: true)
            .appendingPathComponent("recents.json", isDirectory: false)
    }

    private let core: BrowserCore
    private let stateHub: BrowserStateHub
    private let eventHub: BrowserEventHub
    private var fullscreenTask: Task<Void, Never>?
    private var reportedVideoFullscreen = false

    /// 网页视频进入/退出全屏的回调；外壳据此在全屏时隐藏自己的浮层（例如底部按键导航条）。
    ///
    /// - Note: 设置时立即用当前值回调一次，便于外壳与既有状态对齐；`shutdown()` 后不再回调。
    @MainActor public var onVideoFullscreenChanged: (@MainActor (Bool) -> Void)? {
        didSet { onVideoFullscreenChanged?(core.presentation.isVideoFullscreen) }
    }

    @MainActor public var hasTorrentDecision: Bool { core.hasTorrentDecision }
    @MainActor public func setTorrentImporter(_ importer: BrowserTorrentImporter?) { core.importTorrent = importer }

    /// 创建真实 WKWebView 控制器；有合法初始地址时直接加载地址，否则加载浏览器起始页。
    ///
    /// - Parameters:
    ///   - config: M00 按 M08 身份注入的配置客户端；`nil` 时只使用默认值。
    ///   - recentsURL: 最近访问文件路径；`nil` 使用默认 Application Support 路径。
    ///   - initialURL: 从影院首页打开的 HTTP(S) 地址；不合法则加载正常浏览器起始页。
    /// - Returns: 就绪的控制器。
    /// - Throws: 无；配置损坏时逐键回退默认值。
    /// - Note: 必须在主线程创建。结束时调用 ``shutdown()`` 释放网页引擎。
    @MainActor
    public convenience init(config: (any ConfigClient)? = nil, recentsURL: URL? = nil, initialURL: URL? = nil) {
        self.init(engine: WKWebEngine(), config: config,
                  recentsURL: recentsURL ?? Self.defaultRecentsURL,
                  settings: MTBrowserSettings.load(from: config), initialURL: initialURL,
                  webLinks: .shared)
    }

    /// 测试/隔离构建入口：注入自定义引擎与设置。
    ///
    /// - Parameters:
    ///   - engine: 网页引擎实现。
    ///   - config: 配置客户端。
    ///   - recentsURL: 最近访问路径。
    ///   - settings: 已规整设置。
    /// - Returns: 就绪的控制器。
    /// - Throws: 无。
    /// - Note: 内部使用；正式集成请用便利初始化器。
    @MainActor
    init(engine: any MTBrowserEngine, config: (any ConfigClient)?, recentsURL: URL?,
         settings: MTBrowserSettings, initialURL: URL? = nil, webLinks: CinemaWebLinks? = nil) {
        stateHub = BrowserStateHub()
        eventHub = BrowserEventHub()
        core = BrowserCore(engine: engine, config: config, stateHub: stateHub,
                           eventHub: eventHub, recentsURL: recentsURL, settings: settings,
                           initialURL: initialURL, webLinks: webLinks ?? CinemaWebLinks(fileURL: nil))
        reportedVideoFullscreen = core.presentation.isVideoFullscreen
        fullscreenTask = nil
        // 先同步订阅（AsyncStream 在创建时登记订阅者），再异步消费，避免漏掉 init 之后立刻发生的事件。
        startFullscreenObservation(eventHub.subscribe())
    }

    /// 消费展示事件，只在「网页视频全屏」变化时通知外壳；不轮询、不打扰其他展示变化。
    ///
    /// - Parameter stream: 已在初始化时同步登记的事件流。
    /// - Returns: 无。
    /// - Note: `shutdown()` 取消任务；事件流随广播器结束而终止。
    private func startFullscreenObservation(_ stream: AsyncStream<MTBrowserEvent>) {
        fullscreenTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { return }
                guard case .presentationChanged(let presentation) = event else { continue }
                guard presentation.isVideoFullscreen != self.reportedVideoFullscreen else { continue }
                self.reportedVideoFullscreen = presentation.isVideoFullscreen
                self.onVideoFullscreenChanged?(presentation.isVideoFullscreen)
            }
        }
    }

    // MARK: - 冻结协议

    /// 打开网页地址；非法方案以状态错误拒绝并保留当前页。
    ///
    /// - Parameter url: 目标地址。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；失败信息经 ``updates()`` 推送。
    public func open(_ url: URL) async {
        await core.open(url)
    }

    /// 设置页面缩放百分比，自动钳制到 25…500。
    ///
    /// - Parameter percent: 目标百分比。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 使用 WKWebView 原生 `pageZoom`。
    public func zoom(_ percent: Int) async {
        await core.zoom(percent)
    }

    /// 返回：退出视频全屏、退页面历史；无历史时请求外壳退出，不隐藏光标。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 详细分级经内部事件流通知视图。
    public func goBack() async {
        _ = await core.goBack()
    }

    /// 重新加载当前页面；没有页面时回到首页。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等。
    public func reload() async {
        await core.reload()
    }

    /// 订阅浏览器状态；注册时先收到当前值，``shutdown()`` 后流结束。
    ///
    /// - Returns: 独立状态流。
    /// - Throws: 无。
    /// - Note: 非隔离方法，可在外壳任意上下文调用。
    public func updates() -> AsyncStream<MTBrowserState> {
        stateHub.subscribe()
    }

    // MARK: - 外壳集成入口

    /// 加载内建首页或配置首页。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 主线程调用；会清空 DRM 提示与最近错误。
    @MainActor
    public func openHome() {
        core.loadHome()
    }

    /// 处理外壳映射后的语义输入。
    ///
    /// - Parameter event: 输入事件。
    /// - Returns: 处理结果，供外壳决定是否继续消费该键。
    /// - Throws: 无。
    /// - Note: 主线程调用；内部网页脚本均异步执行，不阻塞 UI。
    /// 收藏与固定状态的存储；快捷菜单直接读列表并调用 setFavorite/setPinned。
    @MainActor public var webLinks: CinemaWebLinks { core.webLinks }
    @MainActor var onSurfaceChanged: (@MainActor (NSView?) -> Void)? {
        get { core.onSurfaceChanged }
        set { core.onSurfaceChanged = newValue }
    }
    /// 关闭当前网页并丢弃前后导航记录，回到浏览器起始页；不清除登录 Cookie / 最近访问。
    @MainActor public func closePage() { core.closePage() }

    @MainActor public var activeResourceModuleIDs: [String] { core.activeResourceModuleIDs }
    @MainActor public var pageHints: [String] { core.pageHints }
    @MainActor public func replaceResourceModules(_ modules: [MTBrowserResourceModule]) { core.replaceResourceModules(modules) }
    @MainActor var editDecision: (@MainActor (BrowserDecision) async -> Void)? {
        get { core.editDecision }
        set { core.editDecision = newValue }
    }
    @MainActor func resolveDecision(_ id: UUID, value: String?) { core.resolveDecision(id, value: value) }
    @MainActor public var onMediaPlaybackChanged: (@MainActor (Bool) -> Void)? {
        get { core.mediaChanged }
        set { core.mediaChanged = newValue }
    }
    @MainActor public func setStandby(_ standby: Bool) { core.setStandby(standby) }
    @MainActor public func stopMedia() { core.stopMedia() }
    /// 影院 LB/RB 与设置页调节的同一音量。进入浏览器和每次步进都会调用。
    @MainActor public func applyOutputGain(_ level: Double) { core.applyOutputGain(level) }
    @MainActor @discardableResult public func escapeFullscreen() -> Bool { core.escapeFullscreen() }

    /// 快捷菜单「后退」：只走网页历史，不像 B 键那样先收光标或请求退出浏览器。
    ///
    /// - Returns: 有上一页并已后退时为 `true`。
    @MainActor @discardableResult public func goBackInHistory() -> Bool { core.goBackInHistory() }

    /// 快捷菜单「清除本站缓存并重新载入」是否可用：只在 http/https 网页上可用。
    ///
    /// - Note: 1004.1 迁移期兼容入口。1005 起缓存一致性由 ``BrowserCacheMaintenance`` 自动维护，
    ///   用户界面不再出现该项；方法保留只为让旧调用方编译，lead 清理。
    @MainActor public var canClearSiteCache: Bool { core.canClearSiteCache }

    /// 只清当前网站的网页缓存（HTTP 磁盘/内存缓存），然后绕过缓存重新载入。
    /// 登录 Cookie、localStorage、IndexedDB、Service Worker 和其它网站都不受影响。
    ///
    /// - Returns: 当前是网页并已执行时为 `true`。
    /// - Note: 1004.1 迁移期兼容入口；正式 UI 不再提供“清除本站缓存”。
    @MainActor @discardableResult public func clearSiteCacheAndReload() async -> Bool {
        await core.clearSiteCacheAndReload()
    }

    /// 1004.1 迁移期兼容入口：旧版“打开或关闭网站管理面板”。
    ///
    /// - Note: 1005 起浏览器没有独立网站管理面板；该方法无副作用，只为旧调用方编译保留，
    ///   正式 UI 的网站与收藏走 ``MTBrowserPage.sites`` 快照/``webLinks``。
    @MainActor public func toggleSitePanel() async {}
    @MainActor func exitBrowser() { core.requestExit() }
    @MainActor func openLink(_ url: URL) { core.open(url) }

    // MARK: - 1005 快捷菜单入口：前进、网站收藏、Unity 页面键盘

    /// 当前是否可以后退一页网页历史。
    @MainActor public var canGoBack: Bool { !core.isShutdown && currentState().canGoBack }

    /// 本次浏览器会话是否已禁用 B 键后退。
    ///
    /// - Note: 只影响 B/返回键的页面后退与退出浏览器；重新打开浏览器后恢复可用。
    @MainActor public var isBackButtonDisabled: Bool { core.backButtonDisabled }

    /// 切换“禁用 B 键后退”（仅本次浏览器会话）。
    ///
    /// - Returns: 切换后的状态；`true` 表示已禁用。
    /// - Throws: 无。
    @MainActor @discardableResult public func toggleBackButtonDisabled() -> Bool {
        core.toggleBackButtonDisabled()
    }

    /// 当前是否可以前进一页网页历史。
    @MainActor public var canGoForward: Bool { core.canGoForward }

    /// 只前进网页历史，不像 B 键那样请求退出浏览器。
    ///
    /// - Returns: 有下一页并已前进时为 `true`。
    @MainActor @discardableResult public func goForwardInHistory() -> Bool { core.goForwardInHistory() }

    /// 当前 http(s) 网页的地址与标题；起始页/内建页为 `nil`。供快捷菜单的网站与收藏使用。
    @MainActor public var currentPageLink: (url: URL, title: String)? { core.currentLink }

    /// 当前网页是否可以用屏幕键盘兜底输入（Unity/画布页面）。
    @MainActor public var canSummonKeyboard: Bool { core.canSummonKeyboard }

    /// 屏幕键盘呈现器；由浏览器视图在挂窗后注入。
    @MainActor var onSummonKeyboard: (@MainActor () async -> Void)? {
        get { core.summonKeyboardHandler }
        set { core.summonKeyboardHandler = newValue }
    }

    /// 呼出屏幕键盘，把输入送入当前网页焦点元素或画布。
    @MainActor public func summonKeyboard() async { await core.summonKeyboard() }

    /// 把屏幕键盘提交的文本作为按键送入网页。
    @MainActor public func typeText(_ text: String) async -> Bool { await core.typeText(text) }

    // MARK: - 手机来源键盘抑制与画布输入目标（1.3.8 缺陷一）

    /// 记录一次手机来源交互（手机点按、A 确认、触摸板点击等）。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 外壳由 `MTBrowserPage.markRemoteInteraction()` 转发；约 2 秒窗口内下一次屏幕键盘
    ///   请求被抑制一次，同时清除旧的手机画布输入目标。不记录明文、不写配置。
    @MainActor public func noteRemoteInteraction() { core.noteRemoteInteraction() }

    /// 消费一次手机来源的屏幕键盘抑制（约 2 秒窗口内仅一次）。
    ///
    /// - Returns: `true` 表示本次屏幕键盘请求来自手机交互，应抑制呼出；`false` 表示按原行为处理。
    /// - Throws: 无。
    /// - Note: `BrowserView` 的 `onRequest`/`editField` 与 `onCanvasFocus` 调用；消费后标记清除。
    ///   显式 `summonKeyboard()` 不读取也不消费本标记。
    @MainActor public func consumeRemoteKeyboardSuppression() -> Bool { core.consumeRemoteKeyboardSuppression() }

    /// 记录当前页面为手机画布输入目标（Unity overlay / `mth-canvas-focus` 等无 DOM 输入框场景）。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 约 60 秒窗口；`noteRemoteInteraction()`、导航开始、关闭/待机/切换页面时清除。
    @MainActor public func noteRemoteCanvasTarget() { core.noteRemoteCanvasTarget() }

    /// 手机画布输入目标是否仍活跃（约 60 秒窗口）。
    ///
    /// - Note: 无 DOM 可编辑元素时，手机文字/回车/退格据此走与屏幕键盘相同的 `typeText` 通道；
    ///   OTP/cc/`readonly`/`number` 字段仍由焦点探测拒绝，不放宽（1.4.0 起 `password` 由 `remoteText` 直接写入）。
    @MainActor public var isRemoteCanvasTargetActive: Bool { core.isRemoteCanvasTargetActive }

    @MainActor
    public func handle(_ event: MTBrowserInputEvent) async -> MTBrowserInputOutcome {
        await core.handle(event)
    }

    /// 手机点按浏览器/光标界面：把虚拟光标移到点按处，再按一次 A（不移动系统鼠标）。
    ///
    /// - Parameters:
    ///   - point: 目标窗口内容区坐标（AppKit 左下原点；与 `RemoteGesture.point` 的约定一致）。
    ///   - window: 目标窗口；普通影院窗口或 `nativeBrowserKey` 原生全屏 WK 窗口。
    /// - Returns: 后续 A 的处理结果；点在浏览器顶栏/chrome、网页外或不可交互时为 `.ignored`。
    /// - Note: 由 `CinemaBrowserRoute` 的 `MTBrowserPage.tap` 闭包调用；坐标换算闭包由
    ///   `BrowserPageContent` 在挂窗时注册（`windowPointToViewport`）。换算失败时不改变光标、不点击。
    @MainActor
    public func tap(atWindowPoint point: CGPoint, in window: NSWindow) async -> MTBrowserInputOutcome {
        await core.tap(atWindowPoint: point, in: window)
    }

    /// 手机触摸板/滚动摇杆：按像素滚动当前网页（1.3.7）。
    ///
    /// - Parameter pixels: 像素增量；正数=向下滚动（内容向上），与手机画面手指上滑/滚轮向上一致。
    /// - Returns: 是否接受了滚动；BT 种子决策/无页面/引擎未就绪时返回 false。
    /// - Note: 由 `MTBrowserPage.scrollBy` 绑定；经 `window.scrollBy` 脚本执行，不移动系统鼠标、
    ///   不发合成滚轮事件（WKWebView 不接受 App 内合成滚轮）。
    @MainActor
    @discardableResult
    public func scrollByPixels(_ pixels: Double) async -> Bool {
        guard !hasTorrentDecision else { return false }
        return await core.scrollByPixels(pixels)
    }

    /// 触摸板单指拖动（1.3.6）：归一化位移（右/下为正）换算为虚拟光标位移并移动。
    ///
    /// - Parameters:
    ///   - dx: 横向归一化位移（右为正；换算 `dx × 视口宽 × 1.2` 点）。
    ///   - dy: 纵向归一化位移（下为正；换算 `dy × 视口高 × 1.2` 点）。
    /// - Returns: 是否被接受；shutdown/standby/DRM/文本输入/非控制器全屏或 torrent 决策期间为 false。
    /// - Note: 由 `CinemaBrowserRoute` 的 `MTBrowserPage.moveCursor` 闭包调用；不移动系统鼠标、
    ///   不触发点击/原生手势。移动后发布 presentation，覆盖层随下一次主线程事件刷新。
    @MainActor
    @discardableResult
    public func advanceCursorNormalized(dx: Double, dy: Double) -> Bool {
        // 与 `steerCursor` 一致：BT 种子决策期间摇杆位移被挡住，触摸板单指拖动同样不接受。
        if hasTorrentDecision { return false }
        return core.advanceCursorNormalized(dx: dx, dy: dy)
    }

    /// 触摸板双指滚动落点（1.3.6）：虚拟光标的窗口坐标（左下原点）。
    ///
    /// - Parameters:
    ///   - window: 目标窗口；须与网页视图所在窗口一致。
    /// - Returns: 无光标位置/窗口不匹配/当前不可交互时 `nil`，调用方回退 1.3.5 中心逻辑。
    /// - Note: 由 `CinemaBrowserRoute` 的 `MTBrowserPage.cursorWindowPoint` 闭包调用；用模型光标位置，
    ///   空闲隐藏期间仍返回最后一次真实位置。
    @MainActor
    public func cursorWindowPoint(in window: NSWindow) -> CGPoint? {
        core.cursorWindowPoint(in: window)
    }

    /// 网页视图，供 `BrowserView` 嵌入。
    ///
    /// - Returns: WKWebView；已释放时为 `nil`。
    /// - Throws: 无。
    /// - Note: 主线程调用；视图生命周期由嵌入方管理。
    @MainActor var fieldEditor: BrowserFieldEditor? { core.fieldEditor }

    /// True while WebKit reports an editable element focused; the shell then yields physical keys.
    @MainActor public var isEditingText: Bool { core.presentation.textFieldFocused }

    /// 当前展示状态，供网站收藏菜单读取标题/加载状态。
    @MainActor public var presentationState: MTBrowserState { core.state }

    /// 当前需要让用户看见的加载/恢复/失败提示；`nil` 表示正常。
    @MainActor public var currentNotice: MTBrowserNotice? { core.currentNotice }

    /// 运行遥测快照（错误率、恢复次数、平均加载耗时等）。
    @MainActor public var telemetry: MTBrowserTelemetry { core.telemetrySnapshot() }

    // MARK: - 专属网站优化操作接口（1005.7）

    /// 当前全部专属网站优化档案（内置 + 用户配置 + 已启用插件贡献）。
    @MainActor public var siteProfiles: [MTBrowserSiteProfile] { core.siteProfileList }

    /// 当前页面命中的站点优化档案；没有命中为 `nil`。
    @MainActor public var activeSiteProfile: MTBrowserSiteProfile? { core.activeSiteProfile }

    /// 新增/替换一份站点优化档案（同 id 覆盖），并立即对当前页生效。
    @MainActor public func setSiteProfile(_ profile: MTBrowserSiteProfile) async throws {
        try await core.setSiteProfile(profile)
    }

    /// 删除一份站点优化档案（内置档案改为禁用），并立即对当前页生效。
    @MainActor public func removeSiteProfile(id: String) async throws {
        try await core.removeSiteProfile(id: id)
    }

    /// 启用/禁用一份站点优化档案。
    @MainActor public func setSiteProfileEnabled(id: String, enabled: Bool) async throws {
        try await core.setSiteProfileEnabled(id: id, enabled: enabled)
    }

    /// 立即对当前页面重放站点优化（样式/脚本/缩放/阅读模式）。
    @MainActor public func applySiteOptimization() async {
        await core.applySiteOptimization()
    }

    // MARK: - Web 插件预留接口（1005.7）

    /// 插件注册表；宿主用 `register(_:enabled:)` 注册原生侧插件。
    ///
    /// - Note: 1005.7 只预留接口与能力边界：不动态加载外部代码、不做插件市场。
    ///   启用状态持久化在 `m08.browser.plugins.disabled`，插件本体仍需宿主运行时注册。
    @MainActor public var plugins: MTBrowserPluginRegistry { core.pluginRegistry }

    @MainActor var textInputActive: (@MainActor () -> Bool)? {
        get { core.textInputActive }
        set { core.textInputActive = newValue }
    }

    @MainActor var stickHandler: (@MainActor (Double, Double) -> Void)? {
        get { core.stickHandler }
        set { core.stickHandler = newValue }
    }

    /// Steer the visible browser with normalized GameController axes; (0, 0) stops immediately.
    @MainActor public func steerCursor(x: Double, y: Double) {
        if !hasTorrentDecision || (x == 0 && y == 0) { stickHandler?(x, y) }
    }

    @MainActor @discardableResult
    func advanceCursor(dx: CGFloat, dy: CGFloat) -> Bool { core.advanceCursor(dx: dx, dy: dy) }
    @MainActor func hover(at point: CGPoint?) { core.hover(at: point) }
    @MainActor func releaseControllerStrip() { core.releaseControllerStrip() }
    @MainActor func cursorSteeringStopped() { core.cursorSteeringStopped() }

    @MainActor var displayedCursorPoint: (@MainActor () -> CGPoint?)? {
        get { core.displayedCursorPoint }
        set { core.displayedCursorPoint = newValue }
    }
    @MainActor var settleCursor: (@MainActor () -> Void)? {
        get { core.settleCursor }
        set { core.settleCursor = newValue }
    }
    /// 网页视图所在窗口，以及它在窗口基坐标（左下原点）中的矩形。布局变化时由页面调用。
    @MainActor public var onPageFrame: ((NSWindow, CGRect) -> Void)?
    /// 目标窗口内容区坐标 → 网页视口点；由 `BrowserPageContent` 挂窗时注册、`stop()` 时清空。
    @MainActor var windowPointToViewport: (@MainActor (CGPoint, NSWindow) -> CGPoint?)? {
        get { core.windowPointToViewport }
        set { core.windowPointToViewport = newValue }
    }
    /// 网页视口点 → 目标窗口坐标（左下原点）；由 `BrowserPageContent` 挂窗时注册、`stop()` 时清空。
    @MainActor var viewportPointToWindow: (@MainActor (CGPoint, NSWindow) -> CGPoint?)? {
        get { core.viewportPointToWindow }
        set { core.viewportPointToWindow = newValue }
    }

    @MainActor
    func surfaceView() -> NSView? {
        core.surfaceView
    }

    /// 报告网页可视区域尺寸，用于光标钳制与翻页滚动。
    ///
    /// - Parameter size: 视图点尺寸。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 主线程调用；无效尺寸被忽略。
    @MainActor
    func setViewportSize(_ size: CGSize) {
        core.setViewportSize(size)
    }

    /// 当前展示状态。
    ///
    /// - Returns: 光标、缩放、阅读模式、全屏、DRM 提示与最近访问快照。
    /// - Throws: 无。
    /// - Note: 主线程调用；视图订阅事件后调用本方法取初值。
    @MainActor
    func presentation() -> MTBrowserPresentation {
        core.presentation
    }

    /// 界面事件流（展示状态变化、退出请求）。
    ///
    /// - Returns: 后续事件流；没有重放。
    /// - Throws: 无。
    /// - Note: 主线程创建流，任意上下文消费。
    @MainActor
    func events() -> AsyncStream<MTBrowserEvent> {
        eventHub.subscribe()
    }

    /// 当前状态快照。
    ///
    /// - Returns: 与 `updates()` 最新值一致的状态。
    /// - Throws: 无。
    /// - Note: 主线程调用。
    @MainActor
    public func currentState() -> MTBrowserState {
        core.state
    }

    /// 最近访问记录。
    ///
    /// - Returns: 最近的 http/https 页面，最多 50 条。
    /// - Throws: 无。
    /// - Note: 主线程调用；记录类型仅模块内使用。
    @MainActor
    func recentVisits() -> [MTBrowserVisit] {
        core.recentVisits
    }

    /// 模块自检项，供预检面板与门禁读取。
    ///
    /// - Returns: 自检项列表；引擎已释放时失败。
    /// - Throws: 无。
    /// - Note: 主线程调用；会执行只读脚本探测。
    @MainActor
    public func checks() async -> [MTCheck] {
        await core.diagnostics().checks
    }

    /// 模块自检全文（供隔离测试与诊断入口使用）。
    ///
    /// - Returns: 自检项与指标。
    /// - Throws: 无。
    /// - Note: 主线程调用；执行只读脚本探测。
    @MainActor
    func diagnostics() async -> MTBrowserDiagnostics {
        await core.diagnostics()
    }

    /// 释放网页引擎与广播流。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 幂等；应先从视图树移除 `BrowserView` 再调用，以便 WebKit 回收网页进程。
    @MainActor
    public func shutdown() {
        fullscreenTask?.cancel()
        fullscreenTask = nil
        onVideoFullscreenChanged = nil
        core.shutdown()
    }

    #if DEBUG
    // MARK: - 测试台钩子（仅 DEBUG；release 构建不包含）

    /// 当前视口尺寸，供测试台校准光标坐标。
    @MainActor var debugViewport: CGSize { core.debugViewportSize }

    /// 当前引擎，供隔离测试执行同一套点击/求值链路。
    @MainActor var debugEngine: (any MTBrowserEngine)? { core.debugEngine }

    /// 直接把虚拟光标放到指定位置（绕过摇杆积分，保证测试可复现）。
    @MainActor func debugSetCursor(position: CGPoint, visible: Bool) {
        core.debugSetCursor(position, visible: visible)
    }

    /// 隔离测试钩子：覆盖普通网页光标空闲隐藏时长（秒），避免真实等待 13 秒。
    ///
    /// - Parameter seconds: 覆盖值；`nil` 恢复产品默认（普通页 13 秒）。视频全屏固定 2.5 秒，不受影响。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 仅 DEBUG 构建存在；不影响公开 API。
    @MainActor func debugSetCursorIdleSeconds(_ seconds: Double?) {
        core.debugCursorIdleSeconds = seconds
    }

    /// 当前光标状态快照。
    @MainActor var debugCursor: MTBrowserCursorState { core.debugCursor }

    /// 当前网页视图，供测试台执行 DOM 断言与进程终止注入。
    @MainActor var debugWebView: WKWebView? { (core.debugEngine as? WKWebEngine)?.debugWebView }
    #endif
}
