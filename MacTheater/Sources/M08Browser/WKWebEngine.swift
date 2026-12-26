// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: WKWebEngine.swift · 责任: WKWebView 引擎实现（导航、脚本桥、缩放、全屏、错误）

import AppKit
import ContractKit
import CoreKit
import Foundation
import WebKit

/// 基于 WKWebView 的网页引擎。
///
/// - Note: 使用持久化网站数据（`WKWebsiteDataStore.default()`）：登录 Cookie 与 localStorage
/// 保留在 `~/Library/WebKit/<应用身份>/WebsiteData/`（打包版 `com.mactheater.cinema`、裸二进制
/// 安装版 `MacTheater`），重启后无需重新登录；HTTP 磁盘缓存由 ``BrowserCacheMaintenance`` 维护，
/// 只清 NetworkCache，不碰网站数据。本类不写系统设置、不安装扩展、不打开外部应用。
@MainActor
final class WKWebEngine: NSObject, MTBrowserEngine {
    static let bridgeName = BrowserScripts.bridgeName

    var eventHandler: (@MainActor (MTBrowserEngineEvent) -> Void)?
    let downloads: BrowserDownloads
    var importTorrent: BrowserTorrentImporter?

    let fieldEditor: BrowserFieldEditor
    private static let listenerWorld = WKContentWorld.world(name: "MacTheater.MediaObserver")
    private static let clickWorld = WKContentWorld.world(name: "MacTheater.ControllerClick")
    private let webView: WKWebView
    /// HTTP 缓存一致性维护；启动兜底清理落在创建 WKWebView 之前。
    private let cacheMaintenance: BrowserCacheMaintenance
    /// 测试注入的站内 HTTP 缓存清理入口；生产走 `WKWebsiteDataStore`。
    private let purgeSiteHTTPCacheHandler: (@MainActor (String) async -> Int)?
    private var activeNavigation: WKNavigation?
    private var mainFrameGET: URLRequest?
    private var resourceWorlds: [String: WKContentWorld] = [:]
    private var resourceFaults: [String: (start: TimeInterval, count: Int)] = [:]
    private var observations: [NSKeyValueObservation] = []
    private var messageHandlers: [String: @MainActor (String) -> Void] = [:]
    private var decisions: [(BrowserDecision, @MainActor (String?) -> Void)] = []
    private var torrentDecisions: [(BrowserDecision, URL)] = []
    var decision: BrowserDecision? { torrentDecisions.first?.0 ?? decisions.first?.0 }
    func resolveDecision(_ id: UUID, value: String?) {
        guard decision?.id == id else { return }
        if !torrentDecisions.isEmpty {
            let (_, url) = torrentDecisions.removeFirst()
            if value != nil, let importTorrent {
                Task { @MainActor [weak self] in
                    guard let self, !self.didTearDown else { return }
                    do {
                        try await importTorrent(url)
                        self.emit(.downloadStatus("已添加 BT 项目", url.lastPathComponent))
                    } catch {
                        self.emit(.downloadStatus("未能添加 BT 项目", "种子已保留，\(error.localizedDescription)"))
                    }
                }
            } else {
                emit(.downloadStatus("已保存种子，未添加 BT 项目", BrowserDownloads.seedDirectoryLabel + "/" + url.lastPathComponent))
            }
        } else {
            let pending = decisions.removeFirst()
            pending.1(value)
        }
        emit(.decisionsChanged)
    }

    private func savedDownload(_ saved: BrowserDownloads.Saved) {
        let name = saved.url.lastPathComponent
        if saved.isTorrent, importTorrent != nil, torrentDecisions.count < 12 {
            torrentDecisions.append((BrowserDecision(id: UUID(), message: "已保存到「\(BrowserDownloads.seedDirectoryLabel)」：\(name)。是否添加为 BT 下载项目？\n按 A 添加 · 按 B 保留种子、不添加", initial: nil, isTorrentImport: true), saved.url))
            emit(.decisionsChanged)
        } else {
            emit(.downloadStatus("下载完成", saved.displayPath))
        }
    }
    private func cancelDecisions() {
        let old = decisions; decisions.removeAll(); for (_, reply) in old { reply(nil) }
        if !old.isEmpty { emit(.decisionsChanged) }
    }
    private var suspended = false
    private var didTearDown = false
    /// 影院输出音量 0…1。nil 表示还没读到，先不要改网页自己的音量。
    private var outputGain: Double?
    #if DEBUG
    /// 测试台：累计 reload 次数（含崩溃恢复与挂起恢复触发的重载）。
    private(set) var debugReloadCount = 0
    #endif
    /// The most recent position is in view points, so it remains valid across page zoom.
    private var hoverPointInView: CGPoint?
    private var pendingHover: CGPoint??
    private var hoverRunning = false
    /// 只有虚拟光标的 ring 可见时才强制显示 B 站控制条。真实鼠标 hover 不能加
    /// `data-mt-controller-hover`：它会盖住 B 站自己的自动隐藏（进度条预览一直不消失）。
    private var hoverForceControllerStrip = true
    /// `systemUptime` of the most recent explicit confirm click. The cinema browser has no tab
    /// bar, so a page-requested new window that belongs to that click opens in place; anything
    /// else stays blocked. The window covers WebKit's asynchronous delivery of the request.
    private struct ClickToken {
        let url: URL?, source: URL, expiry: TimeInterval
        var sameOriginOnly = false
        var biliControllerLink = false
    }
    private var clickToken: ClickToken?
    private var pendingCardClick: (source: URL, expiry: TimeInterval)?
    private struct PendingPopup {
        let id = UUID()
        let source: URL
        let request: URLRequest
    }
    private var pendingPopup: PendingPopup?
    private var popupNavigation: (request: URLRequest, navigation: WKNavigation, biliControllerLink: Bool)?
    func prepareLinkToken(at point: CGPoint) async {
        guard !didTearDown else { return }
        clickToken = nil
        guard let source = currentURL else { return }
        let href = await Self.boundedCall(webView, body: "const el = document.elementFromPoint(x,y); return el && !el.matches('iframe,frame') ? (el.closest('a[href]')?.href || '') : null", arguments: ["x":point.x,"y":point.y], frame: nil, world: Self.clickWorld)
        guard !didTearDown, currentURL == source, let href else { return }
        let url = href.isEmpty ? nil : URL(string: href)
        clickToken = ClickToken(url: url, source: source, expiry: ProcessInfo.processInfo.systemUptime + Self.confirmPopupWindow)
    }
    private static let confirmPopupWindow: TimeInterval = 1.5

    /// 创建引擎并配置媒体与全屏能力。
    ///
    /// - Parameters:
    ///   - cacheMaintenance: HTTP 缓存一致性维护；测试可注入只操作临时目录的实例。
    ///   - purgeSiteHTTPCache: 站内缓存清理入口；测试可注入记录闭包，生产为 `nil`。
    /// - Returns: 可直接嵌入的引擎实例。
    /// - Throws: 无。
    /// - Note: 主动打开的新页面允许站点按自身策略播放；待机恢复由状态机显式保持暂停。创建 WKWebView 之前
    ///   先执行缓存一致性检查：上次异常退出时同步清理 WebKit NetworkCache（只清 HTTP 缓存）。
    init(cacheMaintenance: BrowserCacheMaintenance = .shared,
         purgeSiteHTTPCache: (@MainActor (String) async -> Int)? = nil,
         websiteDataStore: WKWebsiteDataStore? = nil, downloadDirectory: URL = BrowserDownloadLocation.defaultDirectory,
         seedDirectory: URL? = nil) {
        downloads = BrowserDownloads(directory: downloadDirectory, seedDirectory: seedDirectory)
        self.cacheMaintenance = cacheMaintenance
        purgeSiteHTTPCacheHandler = purgeSiteHTTPCache
        // 必须先于 WKWebView 创建：清掉上次中断留下的缓存记录，WebKit 才会重建干净的缓存目录。
        cacheMaintenance.prepareForFirstEngine()
        webView = Self.makeWebView(websiteDataStore)
        fieldEditor = BrowserFieldEditor(webView)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        downloads.onSaved = { [weak self] in self?.savedDownload($0) }
        downloads.onStatus = { [weak self] in self?.emit(.downloadStatus($0, $1)) }
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.underPageBackgroundColor = NSColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1)
        installObservations()
        // 应用在网页仍加载时被正常终止也属于“中断”：退出时让维护器跳过干净退出标记。
        cacheMaintenance.setLoadingProbe { [weak self] in self?.webView.isLoading ?? false }
    }

    /// 构建网页视图配置（持久化网站数据、允许新页面自动播放、关闭系统元素全屏）。
    ///
    /// - Returns: 交给引擎持有的 WKWebView。
    /// - Note: 只读配置，不读写系统设置。
    private static func makeWebView(_ store: WKWebsiteDataStore?) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 记住登录：Cookie/localStorage 落盘到应用数据目录，重启后保持 B 站等站点登录态。
        configuration.websiteDataStore = store ?? WKWebsiteDataStore.default()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // 系统元素全屏会把 WKWebView 挪进一块灰色全屏窗口，并画出「轻点以退出全屏」。
        // 影院改用页内展开，这里直接关掉这条系统路径。
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.suppressesIncrementalRendering = false
        configuration.applicationNameForUserAgent = Self.safariCompatibilitySuffix
        return WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), configuration: configuration)
    }

    /// Keep WebKit's native UA prefix. Advertise Safari compatibility only when the
    /// system Safari and the loaded system WebKit come from the same build.
    private static var safariCompatibilitySuffix: String? {
        let webKit = Bundle(for: WKWebView.self)
        guard let build = webKit.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        for path in ["/Applications/Safari.app", "/System/Applications/Safari.app"] {
            guard let safari = Bundle(path: path), safari.bundleIdentifier == "com.apple.Safari",
                  safari.object(forInfoDictionaryKey: "CFBundleVersion") as? String == build,
                  let version = safari.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let suffix = safariCompatibilitySuffix(version: version) else { continue }
            return suffix
        }
        return nil
    }

    nonisolated static func safariCompatibilitySuffix(version: String) -> String? {
        let components = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(components.count), components.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
        return "Version/\(version) Safari/605.1.15"
    }

    var view: NSView { webView }

    /// Deliver to this WebView only, never the system cursor or another application.
    /// Native mouse motion drives CSS :hover as well as DOM mouse/pointer listeners.
    func hover(at point: CGPoint?, forceControllerStrip: Bool = true) {
        guard !didTearDown else { return }
        hoverForceControllerStrip = forceControllerStrip
        if let point {
            guard let event = pointerEvent(.mouseMoved, at: point) else { return }
            #if DEBUG
            Self.debugObserveLocalPointerEvent?(event)
            #endif
            webView.mouseMoved(with: event)
        } else if let window = webView.window,
                  let event = NSEvent.enterExitEvent(with: .mouseExited, location: .zero,
                                                   modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil,
                                                   eventNumber: 0, trackingNumber: 0, userData: nil) {
            webView.mouseExited(with: event)
        }
        hoverPointInView = point
        // WebKit on this macOS build does not deliver `mouseMoved(with:)` to a WebContent
        // process (CSS :hover and DOM hover listeners never run). Dispatch the hover
        // boundaries through the isolated controller world instead, for every page.
        pendingHover = .some(point)
        drainHover()
    }

    /// Release the forced Bilibili control strip without sending any hover/leave event.
    ///
    /// Called when the virtual ring auto-hides: the page keeps its hover target (1006.27), but the
    /// strip must stop overriding B站's own auto-hide or its bottom bar (elapsed time) never hides.
    func releaseControllerStrip() {
        guard !didTearDown else { return }
        // A queued hover must not re-add the attribute after this release.
        pendingHover = nil
        webView.evaluateJavaScript(BrowserScripts.releaseControllerStrip, in: nil,
                                   in: Self.clickWorld, completionHandler: nil)
    }

    private func drainHover() {
        guard !hoverRunning, !didTearDown, let point = pendingHover else { return }
        pendingHover = nil
        let css = point.map { MTBrowserGeometry.cssPoint(viewPoint: $0, zoomFactor: zoomFactor) }
        hoverRunning = true
        webView.evaluateJavaScript(BrowserScripts.controllerHover(
            at: css, dispatchEvents: true, forceControllerStrip: hoverForceControllerStrip),
                                   in: nil, in: Self.clickWorld) { [weak self] _ in
            guard let self else { return }
            self.hoverRunning = false
            self.drainHover()
        }
    }

    func takeBilibiliFullscreen(at point: CGPoint? = nil) async -> Bool {
        guard !didTearDown, let window = webView.window, NSApp.isActive,
              NSApp.modalWindow == nil, window.attachedSheet == nil, !webView.isHiddenOrHasHiddenAncestor else { return false }
        // 影院窗口是 key 时直接展开。系统全屏窗口抢走 key 时也要能展开，
        // 否则无法从「轻点以退出全屏」切回页内全屏。管理窗口等其它 key 不接管。
        let systemFullscreen = webView.fullscreenState == .inFullscreen || webView.fullscreenState == .enteringFullscreen
        if !window.isKeyWindow && !systemFullscreen {
            guard NSApp.keyWindow?.styleMask.contains(.fullScreen) == true else { return false }
        }
        return await Self.boundedCall(webView, body: BrowserScripts.bilibiliFullscreen,
            arguments: ["shortcut": point == nil, "x": point?.x ?? 0, "y": point?.y ?? 0],
            frame: nil, world: Self.clickWorld) == "fullscreen"
    }

    #if DEBUG
    static var debugPermitInactiveNativeClick = false
    static var debugObserveLocalPointerEvent: ((NSEvent) -> Void)?
    var debugTrustedClickBridgeDelay: Duration?
    #endif

    var acceptsNativeClick: Bool { nativeInputWindow() != nil }

    private func nativeInputWindow() -> NSWindow? {
        guard !didTearDown, decision == nil, let window = webView.window, NSApp.modalWindow == nil,
              window.attachedSheet == nil, !webView.isHiddenOrHasHiddenAncestor else { return nil }
        #if DEBUG
        if Self.debugPermitInactiveNativeClick { return window }
        #endif
        return window.isKeyWindow && window.isVisible && NSApp.isActive ? window : nil
    }

    /// Deliver directly to this WebView; never post a global mouse click.
    func nativeClick(at point: CGPoint, allowCardPopup: Bool = false, editField: Bool = false) -> Bool {
        guard let down = pointerEvent(.leftMouseDown, at: point),
              let up = pointerEvent(.leftMouseUp, at: point) else { return false }
        pendingPopup = nil
        clickToken = nil
        if editField { fieldEditor.authorizeNativeTap(at: MTBrowserGeometry.cssPoint(viewPoint: point, zoomFactor: zoomFactor)) }
        pendingCardClick = allowCardPopup ? currentURL.map { ($0, ProcessInfo.processInfo.systemUptime + Self.confirmPopupWindow) } : nil
        if BiliCardNavigation.isDesktop(currentURL), let moved = pointerEvent(.mouseMoved, at: point) {
            // The ring can appear or settle without a final mouseMoved. Deliver hover before the single
            // down/up pair so WebKit and the desktop card agree on the hit target (no JS click replay).
            #if DEBUG
            Self.debugObserveLocalPointerEvent?(moved)
            #endif
            webView.mouseMoved(with: moved)
        }
        #if DEBUG
        Self.debugObserveLocalPointerEvent?(down)
        Self.debugObserveLocalPointerEvent?(up)
        #endif
        webView.mouseDown(with: down)
        webView.mouseUp(with: up)
        return true
    }

    private func pointerEvent(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent? {
        guard let window = nativeInputWindow() else { return nil }
        let local = MTBrowserGeometry.localPoint(point, in: webView)
        guard webView.visibleRect.contains(local) else { return nil }
        return NSEvent.mouseEvent(with: type, location: webView.convert(local, to: nil), modifierFlags: [],
                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                  context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                  pressure: type == .leftMouseDown ? 1 : 0)
    }
    var currentURL: URL? { webView.url }
    var currentTitle: String { webView.title ?? "" }
    var canGoBack: Bool { webView.canGoBack }
    var canGoForward: Bool { webView.canGoForward }
    var isLoading: Bool { webView.isLoading }
    var zoomFactor: CGFloat { webView.pageZoom }

    /// 是否允许网页元素进入 HTML5 全屏；供自检与隔离测试核对真实配置。
    var isElementFullscreenEnabled: Bool { webView.configuration.preferences.isElementFullscreenEnabled }

    /// 是否已放宽自动播放手势要求。
    var mediaAutoplayAllowed: Bool {
        webView.configuration.mediaTypesRequiringUserActionForPlayback.isEmpty
    }

    /// Cookie/网站数据是否为持久化存储（登录态跨启动保留）。
    var usesPersistentStore: Bool { webView.configuration.websiteDataStore.isPersistent }

    func load(_ url: URL) {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByNewLoad")
        webView.load(URLRequest(url: url))
    }

    /// 只清当前网站的 HTTP 磁盘/内存缓存，然后绕过缓存重新载入。
    ///
    /// - Parameter host: 当前网页的主机名。
    /// - Returns: 删除的网站记录数。
    /// - Note: Cookie、登录、localStorage、IndexedDB、Service Worker 与其它网站一律不动。
    ///   1004.1：雀魂在影院里因残留网页缓存卡在进度条前，清掉 maj-soul.com 的网页缓存即可恢复。
    ///   1005 起用户界面不再提供该项；缓存一致性由 ``BrowserCacheMaintenance`` 自动维护，
    ///   本方法只为迁移期旧调用方保留。
    func clearSiteCacheAndReload(host: String) async -> Int {
        guard !didTearDown else { return 0 }
        let removed = await purgeSiteCache(host: host)
        guard !didTearDown else { return removed }
        webView.reloadFromOrigin()
        return removed
    }

    /// 只清某个网站的 HTTP 磁盘/内存缓存，不重载页面。
    ///
    /// - Parameter host: 主机名；匹配可注册域名及其子域。
    /// - Returns: 删除的网站记录数。
    /// - Note: 测试可注入 ``purgeSiteHTTPCacheHandler``；生产走 WKWebsiteDataStore。
    private func purgeSiteCache(host: String) async -> Int {
        if let purgeSiteHTTPCacheHandler { return await purgeSiteHTTPCacheHandler(host) }
        return await Self.purgeSiteHTTPCache(host: host, store: webView.configuration.websiteDataStore)
    }

    /// 清某个网站的 HTTP 磁盘/内存缓存（静态入口，引擎已释放也能完成收尾）。
    ///
    /// - Parameters:
    ///   - host: 主机名。
    ///   - store: 网站数据仓库；`nil` 用持久化仓库。
    /// - Returns: 删除的网站记录数。
    /// - Note: 只删 DiskCache/MemoryCache 记录；Cookie/localStorage/IndexedDB/Service Worker 不动。
    static func purgeSiteHTTPCache(host: String, store: WKWebsiteDataStore? = nil) async -> Int {
        let dataStore = store ?? WKWebsiteDataStore.default()
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        let records = await dataStore.dataRecords(ofTypes: types)
        let matching = records.filter { cacheRecord($0.displayName, belongsTo: host) }
        if !matching.isEmpty { await dataStore.removeData(ofTypes: types, for: matching) }
        return matching.count
    }

    /// 记录一次“缓存可能不完整”的事件：本次会话标脏（下次启动整体清理兜底），并立即清掉
    /// 当前网站的 HTTP 缓存，避免坏条目继续影响同一会话内的重新打开。
    ///
    /// - Parameters:
    ///   - reason: 事件类别（固定文案，不含网址）。
    ///   - host: 当前网页主机名；未知时为 `nil`。
    /// - Returns: 无。
    /// - Note: 清理异步进行（不阻塞 tearDown/终止）；只记数量，不记网址。
    private func noteCacheMayBeIncomplete(reason: String, host: String?,
                                          severity: BrowserCacheMaintenance.IncompleteSeverity = .siteOnly) {
        cacheMaintenance.markCacheMayBeIncomplete(reason: reason, severity: severity)
        guard let host, !host.isEmpty else { return }
        let injected = purgeSiteHTTPCacheHandler
        let store = webView.configuration.websiteDataStore
        Task { @MainActor in
            let removed = if let injected { await injected(host) } else { await Self.purgeSiteHTTPCache(host: host, store: store) }
            MTLog.info("browser.cache.siteHTTPPurged", ["reason": reason, "records": "\(removed)"]) // 不记网址
        }
    }

    /// WebKit 的网站记录名是可注册域名（如 `maj-soul.com`）；主机等于它或是它的子域时匹配。
    nonisolated static func cacheRecord(_ recordName: String, belongsTo host: String) -> Bool {
        let record = recordName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
            host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !record.isEmpty, !host.isEmpty else { return false }
        return host == record || host.hasSuffix("." + record)
    }

    func loadHTML(_ html: String, baseURL: URL?) {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByLoadHTML")
        webView.loadHTMLString(html, baseURL: baseURL)
    }

    func reload() {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByReload")
        #if DEBUG
        debugReloadCount += 1
        #endif
        webView.reload()
    }

    /// 绕过 HTTP 缓存重新加载：用于加载挂起/疑似坏缓存的自愈路径。
    ///
    /// - Returns: 无。
    /// - Note: 与普通 reload 一样，会先按“中断”维护缓存一致性。
    func reloadIgnoringCache() {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByReloadIgnoringCache")
        #if DEBUG
        debugReloadCount += 1
        #endif
        webView.reloadFromOrigin()
    }

    /// 挂起恢复：先停掉卡住的请求，再用绕过本地缓存的新请求重新加载目标 URL。
    ///
    /// - Parameter url: 要恢复的目标地址。
    /// - Note: 直接 `reloadFromOrigin()` 在“provisional 挂起”时可能立刻以错误页 didFinish，
    ///   导致看门狗误判恢复成功；重新发起一条新导航更可靠。
    func recoverLoad(_ url: URL) {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByRecovery")
        #if DEBUG
        debugReloadCount += 1
        #endif
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 25
        webView.load(request)
    }

    func goBack() {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByGoBack")
        webView.goBack()
    }

    func goForward() {
        noteInterruptedNavigationIfLoading(reason: "navigationInterruptedByGoForward")
        webView.goForward()
    }

    /// 新的导航/重载打断仍在进行的加载时，缓存写入可能被中断。
    ///
    /// - Parameter reason: 固定事件类别（不含网址）。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 与 tearDown/进程崩溃/导航失败同属“缓存可能不完整”，会话标脏并清当前站点 HTTP 缓存；
    ///   多清一次 HTTP 缓存不影响登录，但能避免坏条目留到下次打开。
    private func noteInterruptedNavigationIfLoading(reason: String) {
        guard !didTearDown, webView.isLoading else { return }
        noteCacheMayBeIncomplete(reason: reason, host: webView.url?.host)
    }

    /// 把一段文本作为网页键盘输入送给当前页面（Unity/画布等没有可编辑 DOM 元素的页面兜底）。
    ///
    /// - Parameter text: 屏幕键盘提交的文本。
    /// - Returns: 是否至少送出了一个字符；引擎已释放、页面不在窗口或文本为空时为 `false`。
    /// - Note: 优先走 WKWebView 的真实按键通道（NSEvent → WebKit 生成页面 keydown/keypress/keyup，
    ///   Unity WebGL 的 `Input.inputString` 需要 keypress.charCode）；非 ASCII 字符再补一次页面内
    ///   KeyboardEvent 派发。输入前后保存/恢复原 first responder，不抢外壳焦点。
    ///   只发送输入，不读取或记录页面内容。
    func typeText(_ text: String) async -> Bool {
        guard !didTearDown, !text.isEmpty, let window = webView.window else { return false }
        let previousResponder = window.firstResponder
        if window.firstResponder !== webView { window.makeFirstResponder(webView) }
        defer {
            if let previousResponder, previousResponder !== webView,
               let previousView = previousResponder as? NSView, previousView.window === window {
                window.makeFirstResponder(previousResponder)
            }
        }
        // 真实按键只在 key window 上送进 WebContent；快捷菜单关闭后通常已经是 key，这里兜底。
        if !window.isKeyWindow, window.canBecomeKey { window.makeKey() }
        // 屏幕键盘是独立的子窗口；关闭后先把 key window/first responder 还回网页，再显式
        // 恢复页面焦点并等一个 run-loop 周期。否则第一个 NSEvent 会被窗口切换吞掉。
        focusForKeyboard()
        try? await Task.sleep(for: .milliseconds(80))
        guard !didTearDown, webView.window === window else { return false }
        if !window.isKeyWindow, window.canBecomeKey { window.makeKey() }
        var sent = false
        for character in text {
            let literal = String(character)
            let keyCode = Self.virtualKeyCode(for: character)
            guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil,
                                              characters: literal, charactersIgnoringModifiers: literal,
                                              isARepeat: false, keyCode: keyCode) else { continue }
            webView.keyDown(with: down)
            if let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil,
                                         characters: literal, charactersIgnoringModifiers: literal,
                                         isARepeat: false, keyCode: keyCode) {
                webView.keyUp(with: up)
            }
            sent = true
            // WebKit 的 NSEvent 通道只保证 ASCII/常见按键；中文等字符补页面内事件。
            if character.unicodeScalars.contains(where: { $0.value > 0x7e }) {
                _ = try? await evaluate(BrowserScripts.clickPrefix + BrowserScripts.typeText(literal))
            }
        }
        return sent
    }

    /// 常见键盘字符的 macOS 虚拟键码；其余返回 0，由 WebKit 按 characters 处理。
    ///
    /// - Parameter character: 单个字符。
    /// - Returns: 虚拟键码；未知字符为 0。
    /// - Note: 大写字母按键位与对应小写相同，字符本身仍按 `characters` 原样送入。
    private static func virtualKeyCode(for character: Character) -> UInt16 {
        let normalized: Character
        if character.isLetter, character.lowercased().count == 1, let lower = character.lowercased().first {
            normalized = lower
        } else {
            normalized = character
        }
        switch normalized {
        case "a": return 0; case "s": return 1; case "d": return 2; case "f": return 3
        case "h": return 4; case "g": return 5; case "z": return 6; case "x": return 7
        case "c": return 8; case "v": return 9; case "b": return 11; case "q": return 12
        case "w": return 13; case "e": return 14; case "r": return 15; case "y": return 16
        case "t": return 17; case "1": return 18; case "2": return 19; case "3": return 20
        case "4": return 21; case "6": return 22; case "5": return 23; case "9": return 25
        case "7": return 26; case "8": return 28; case "0": return 29; case "-": return 27
        case "=": return 24; case "[": return 33; case "]": return 30; case ";": return 41
        case "'": return 39; case ",": return 43; case ".": return 47; case "/": return 44
        case "\\": return 42; case " ": return 49; case "\n", "\r": return 36; case "\t": return 48
        default: return 0
        }
    }

    /// 屏幕键盘出现前把焦点交给网页视图，避免键盘窗口关闭后按键落到外壳。
    func focusForKeyboard() {
        guard !didTearDown, let window = webView.window else { return }
        window.makeFirstResponder(webView)
        webView.evaluateJavaScript("document.activeElement?.focus && document.activeElement.focus();", in: nil, in: Self.clickWorld) { _ in }
    }

    func queryMedia(_ reply: @escaping @MainActor (Bool) -> Void) {
        webView.requestMediaPlaybackState { reply($0 == .playing) }
    }
    func closePresentations() { webView.closeAllMediaPresentations(completionHandler: {}) }
    func suspendMedia() {
        guard !suspended else { return }; suspended = true
        webView.setAllMediaPlaybackSuspended(true, completionHandler: {})
        closePresentations()
    }
    func resumeMedia() {
        guard suspended, !didTearDown else { return }; suspended = false
        webView.setAllMediaPlaybackSuspended(false, completionHandler: {})
    }

    func stopLoading() {
        // 显式中途停止加载会中断尚未写完的缓存条目：标脏并清当前站点的 HTTP 缓存。
        if webView.isLoading { noteCacheMayBeIncomplete(reason: "stopLoadingWhileLoading", host: webView.url?.host) }
        webView.stopLoading()
    }

    func applyZoom(_ factor: CGFloat) {
        let range = MTBrowserSettings.zoomRange
        guard factor.isFinite else { return }
        let clamped = min(max(factor, CGFloat(range.lowerBound) / 100), CGFloat(range.upperBound) / 100)
        guard webView.pageZoom != clamped else { return }
        webView.pageZoom = clamped
        // AppKit's point did not move, but zoom changed the DOM under it. Queue the
        // same view point behind pageZoom; drainHover converts with the latest factor.
        if let hoverPointInView {
            hover(at: hoverPointInView, forceControllerStrip: hoverForceControllerStrip)
        }
    }

    /// 单次脚本求值超时：WebContent 假死时不能让手柄输入链路无限等 IPC。
    static let evaluateTimeout: TimeInterval = 1.2
    static let asyncEvaluateTimeout: TimeInterval = 3.0

    func evaluate(_ script: String) async throws -> String? {
        guard !didTearDown else { return nil }
        let world: WKContentWorld = script.hasPrefix(BrowserScripts.clickPrefix) ? Self.clickWorld : .page
        let once = ScriptContinuation()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            once.install(continuation)
            webView.evaluateJavaScript(script, in: nil, in: world) { result in
                switch result {
                case .success(let value): once.resume(returning: Self.describe(value))
                case .failure(let error): once.resume(throwing: MTBrowserErrorMapping.scriptError(error))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.evaluateTimeout) {
                once.timeout()
            }
        }
    }

    static func boundedCall(_ web: WKWebView, body: String, arguments: [String: Any], frame: WKFrameInfo?, world: WKContentWorld) async -> String? {
        let once = ScriptContinuation()
        return try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            once.install(continuation)
            web.callAsyncJavaScript(body, arguments: arguments, in: frame, in: world) { result in
                switch result {
                case .success(let value): once.resume(returning: describe(value))
                case .failure(let error): once.resume(throwing: error)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + evaluateTimeout) { once.timeout() }
        }
    }

    func callAsync(_ body: String) async throws -> String? {
        guard !didTearDown else { return nil }
        let once = ScriptContinuation()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            once.install(continuation)
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let value):
                    once.resume(returning: Self.describe(value))
                case .failure(let error):
                    once.resume(throwing: MTBrowserErrorMapping.scriptError(error))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.asyncEvaluateTimeout) {
                once.timeout()
            }
        }
    }

    /// 把 WebKit 脚本返回值转成字符串，避免非 Sendable 的 `Any` 跨隔离域。
    ///
    /// - Parameter value: WebKit 返回值。
    /// - Returns: 字符串或 `nil`。
    /// - Throws: 无。
    /// - Note: 纯转换。
    private static func describe(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    func addUserScript(_ source: String, atDocumentStart: Bool) {
        guard !didTearDown else { return }
        let script = WKUserScript(source: source,
                                  injectionTime: atDocumentStart ? .atDocumentStart : .atDocumentEnd,
                                  forMainFrameOnly: true)
        webView.configuration.userContentController.addUserScript(script)
    }

    /// 注入到主框架与所有子框架：跨域 iframe 里的视频全屏/焦点/媒体错误也要回报。
    func addUserScriptToAllFrames(_ source: String, atDocumentStart: Bool) {
        guard !didTearDown else { return }
        let script = WKUserScript(source: source,
                                  injectionTime: atDocumentStart ? .atDocumentStart : .atDocumentEnd,
                                  forMainFrameOnly: false, in: Self.listenerWorld)
        webView.configuration.userContentController.addUserScript(script)
    }

    func addPageScriptToAllFrames(_ source: String, atDocumentStart: Bool) {
        guard !didTearDown else { return }
        let script = WKUserScript(source: source,
                                  injectionTime: atDocumentStart ? .atDocumentStart : .atDocumentEnd,
                                  forMainFrameOnly: false)
        webView.configuration.userContentController.addUserScript(script)
    }

    func applyOutputGain(_ level: Double) {
        guard level.isFinite, !didTearDown else { return }
        outputGain = min(1, max(0, level))
        pushOutputGain()
    }

    /// 主框架应用音量，脚本再转发给 iframe。文档开始脚本安装前调用是空操作，导航提交后会再推一次。
    private func pushOutputGain() {
        guard !didTearDown, let outputGain else { return }
        let literal = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), outputGain)
        webView.evaluateJavaScript("window.__mtSetOutputGain && window.__mtSetOutputGain(\(literal));",
                                   in: nil, in: .page) { _ in }
    }

    func installResources(_ modules: [MTBrowserResourceModule]) {
        for module in modules {
            let world = WKContentWorld.world(name: "MacTheater.Resource." + module.id)
            if resourceWorlds[module.id] == nil {
                webView.configuration.userContentController.add(self, contentWorld: world, name: "mtModuleFault")
                resourceWorlds[module.id] = world
            }
            webView.configuration.userContentController.addUserScript(WKUserScript(source: module.source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        }
    }
    func applyResources(_ modules: [MTBrowserResourceModule]) {
        for module in modules {
            webView.evaluateJavaScript(module.source, in: nil, in: .world(name: "MacTheater.Resource." + module.id)) { _ in }
        }
    }

    private func removeResourceHandlers() {
        for world in resourceWorlds.values { webView.configuration.userContentController.removeScriptMessageHandler(forName: "mtModuleFault", contentWorld: world) }
        resourceWorlds.removeAll()
    }
    func removeAllUserScripts() {
        removeResourceHandlers()
        webView.configuration.userContentController.removeAllUserScripts()
        fieldEditor.installScript()
    }

    func addMessageHandler(_ name: String, handler: @escaping @MainActor (String) -> Void) {
        guard !didTearDown else { return }
        messageHandlers[name] = handler
        webView.configuration.userContentController.add(self, contentWorld: Self.listenerWorld, name: name)
    }

    func removeMessageHandler(_ name: String) {
        messageHandlers.removeValue(forKey: name)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: name, contentWorld: Self.listenerWorld)
    }

    func tearDown() {
        guard !didTearDown else { return }
        // 关闭页面/退出浏览器时仍在加载：缓存写入可能被中断（雀魂 1004.1 卡死的成因），
        // 先标脏并清当前站点 HTTP 缓存，避免坏条目留到下次打开。
        let wasLoading = webView.isLoading
        let interruptedHost = webView.url?.host
        suspendMedia()
        torrentDecisions.removeAll()
        downloads.cancelAll()
        cancelDecisions()
        fieldEditor.close()
        didTearDown = true
        eventHandler = nil
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        for name in messageHandlers.keys {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: name, contentWorld: Self.listenerWorld)
        }
        messageHandlers.removeAll()
        removeResourceHandlers()
        webView.configuration.userContentController.removeAllUserScripts()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        if wasLoading { noteCacheMayBeIncomplete(reason: "tearDownWhileLoading", host: interruptedHost) }
        MTLog.info("browser.engine.tornDown", [:])
    }

    /// 安装 KVO 观察；只发事件，不做轮询。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 观察令牌在 `tearDown()` 中失效。
    private func installObservations() {
        observations.append(webView.observe(\.title, options: [.new]) { [weak self] view, _ in
            let title = view.title ?? ""
            Task { @MainActor [weak self] in self?.emit(.titleChanged(title)) }
        })
        observations.append(webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            let url = view.url
            Task { @MainActor [weak self] in self?.emit(.urlChanged(url)) }
        })
        observations.append(webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
            let loading = view.isLoading
            let back = view.canGoBack
            Task { @MainActor [weak self] in self?.emit(.loadingChanged(loading, canGoBack: back)) }
        })
        observations.append(webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
            let loading = view.isLoading
            let back = view.canGoBack
            Task { @MainActor [weak self] in self?.emit(.loadingChanged(loading, canGoBack: back)) }
        })
        observations.append(webView.observe(\.fullscreenState, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let entering = self.webView.fullscreenState == .inFullscreen || self.webView.fullscreenState == .enteringFullscreen
                if entering { self.webView.closeAllMediaPresentations {} }
                self.emit(.fullscreenChanged(entering))
            }
        })
    }

    private func emit(_ event: MTBrowserEngineEvent) {
        eventHandler?(event)
    }
}

extension WKWebEngine: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        clickToken = nil
        pendingCardClick = nil
        pendingPopup = nil
        if let popupNavigation, popupNavigation.navigation !== navigation { self.popupNavigation = nil }
        fieldEditor.invalidateNativeTaps()
        activeNavigation = navigation
        cancelDecisions()
        emit(.started(webView.url))
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        guard let navigation, navigation === activeNavigation else { return }
        clickToken = nil
        pendingCardClick = nil
        pendingPopup = nil
        emit(.committed(webView.url))
        pushOutputGain()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        if let navigation, navigation === popupNavigation?.navigation { popupNavigation = nil }
        if let point = hoverPointInView {
            hover(at: point, forceControllerStrip: hoverForceControllerStrip)
        }
        guard let navigation, navigation === activeNavigation else { return }
        emit(.finished(url: webView.url, title: webView.title ?? ""))
        pushOutputGain()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        if let navigation, navigation === popupNavigation?.navigation { popupNavigation = nil }
        guard let navigation, navigation === activeNavigation else { return }
        guard let mapped = MTBrowserErrorMapping.navigationError(error) else { return }
        // 主框架导航失败（非用户取消）：本次加载的缓存写入可能不完整。
        let url = Self.failingURL(webView, error: error)
        noteCacheMayBeIncomplete(reason: "mainFrameNavigationFailed", host: url?.host)
        emit(.failed(url: url, error: mapped))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        if let navigation, navigation === popupNavigation?.navigation { popupNavigation = nil }
        guard let navigation, navigation === activeNavigation else { return }
        guard let mapped = MTBrowserErrorMapping.navigationError(error) else { return }
        let url = Self.failingURL(webView, error: error)
        noteCacheMayBeIncomplete(reason: "mainFrameProvisionalNavigationFailed", host: url?.host)
        emit(.failed(url: url, error: mapped))
    }

    /// 临时导航失败时 `webView.url` 可能还是上一页；重试和缓存维护应使用真正失败的地址。
    private static func failingURL(_ webView: WKWebView, error: Error) -> URL? {
        let info = (error as NSError).userInfo
        if let url = info[NSURLErrorFailingURLErrorKey] as? URL { return url }
        if let text = info[NSURLErrorFailingURLStringErrorKey] as? String,
           let url = URL(string: text) { return url }
        return webView.url
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MTLog.warn("browser.engine.processTerminated", [:])
        noteCacheMayBeIncomplete(reason: "webContentProcessTerminated", host: webView.url?.host,
                                 severity: .unclean)
        cancelDecisions()
        suspendMedia()
        emit(.processTerminated)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame else { decisionHandler(.allow); return }
        // Keep displayable 4xx/5xx pages (including site verification challenges).
        let urlResponse = response.response
        let successful = (urlResponse as? HTTPURLResponse).map { 200..<300 ~= $0.statusCode } ?? true
        let shouldDownload = !response.canShowMIMEType || BrowserDownloads.isAttachment(urlResponse)
            || BrowserDownloads.isTorrent(name: urlResponse.suggestedFilename ?? "", mime: urlResponse.mimeType, source: urlResponse.url)
        guard shouldDownload else { decisionHandler(.allow); return }
        if !successful, response.canShowMIMEType { decisionHandler(.allow); return }
        let supported = successful && BrowserDownloads.supports(urlResponse.url)
        // WebKit can silently drop an unrenderable torrent on response-to-download
        // conversion. For a same-URL GET, retry via the native explicit download API.
        let torrent = BrowserDownloads.isTorrent(name: urlResponse.suggestedFilename ?? "", mime: urlResponse.mimeType, source: urlResponse.url)
        let retry = supported && torrent && mainFrameGET?.url == urlResponse.url ? mainFrameGET : nil
        activeNavigation = nil
        mainFrameGET = nil
        decisionHandler(supported && retry == nil ? .download : .cancel)
        emit(.navigationCancelled)
        if let retry { startDownload(retry) }
        if !supported {
            emit(.downloadStatus("无法下载文件", "服务器未返回可下载的文件。"))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if navigationAction.shouldPerformDownload {
            let direct = navigationAction.navigationType == .linkActivated
            decisionHandler(direct && BrowserDownloads.supports(url) ? .download : .cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true,
           navigationAction.request.httpMethod == "GET", url.pathExtension.lowercased() == "torrent",
           MTBrowserLocation.isRecordable(url) {
            decisionHandler(.cancel)
            startDownload(navigationAction.request)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if isMainFrame, !MTBrowserLocation.isAllowed(url) {
            decisionHandler(.cancel)
            // Sites often attempt to launch their mobile app automatically. Do not interrupt
            // browsing unless the user followed an explicit link in the main document.
            if navigationAction.navigationType == .linkActivated, navigationAction.sourceFrame.isMainFrame {
                emit(.blockedLink(url))
            }
            return
        }
        if isMainFrame {
            if navigationAction.navigationType == .linkActivated, navigationAction.sourceFrame.isMainFrame,
               isDuplicatePopup(navigationAction.request) {
                decisionHandler(.cancel)
                return
            }
            mainFrameGET = navigationAction.request.httpMethod == "GET" ? navigationAction.request : nil
        }
        decisionHandler(.allow)
    }

    private func startDownload(_ request: URLRequest) {
        webView.startDownload(using: request) { [weak self] download in
            guard let self, !self.didTearDown else { download.cancel { _ in }; return }
            self.downloads.begin(download)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        if didTearDown { download.cancel { _ in } } else { downloads.begin(download) }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        if didTearDown { download.cancel { _ in } } else { downloads.begin(download) }
    }
}

extension WKWebEngine: WKUIDelegate {
    private func isDuplicatePopup(_ request: URLRequest) -> Bool {
        guard let popupNavigation, request.httpMethod == "GET", popupNavigation.request.httpMethod == "GET" else { return false }
        if request.url == popupNavigation.request.url { return true }
        guard popupNavigation.biliControllerLink, let old = popupNavigation.request.url, let new = request.url else { return false }
        return BiliCardNavigation.sameVideo(old, new) || BiliCardNavigation.sameTrustedDestination(old, new)
    }

    @discardableResult private func openPopupIfAuthorized(_ request: URLRequest, source: URL) -> Bool {
        guard let token = clickToken, token.source == source, webView.url == source,
              token.expiry >= ProcessInfo.processInfo.systemUptime else { return false }
        if let expected = token.url, expected != request.url {
            guard token.biliControllerLink, request.httpMethod == "GET", let actual = request.url,
                  BiliCardNavigation.sameVideo(expected, actual)
                    || BiliCardNavigation.sameTrustedDestination(expected, actual) else { return false }
        }
        if token.sameOriginOnly {
            guard let target = request.url, target.scheme == source.scheme,
                  target.host == source.host, target.port == source.port else { return false }
        }
        clickToken = nil
        pendingPopup = nil
        if isDuplicatePopup(request) {
            MTLog.debug("browser.engine.popupCoalesced", [:])
        } else if let navigation = webView.load(request) {
            popupNavigation = (request, navigation, token.biliControllerLink)
            MTLog.info("browser.engine.popupOpenedInPlace", ["rule": token.biliControllerLink ? "bili-controller-link" : "trusted-click"])
        }
        return true
    }

    private func authorizeTrustedPopup(href: String?, source: URL, canceledPlaceholder: Bool) {
        guard !didTearDown, webView.url == source else { return }
        let card = pendingCardClick
        pendingCardClick = nil
        clickToken = nil
        let now = ProcessInfo.processInfo.systemUptime
        if canceledPlaceholder, let card, card.source == source, card.expiry >= now {
            // A canceled literal "#" has no navigation target. Only a live controller
            // press may follow its script destination, once, on the same origin.
            clickToken = ClickToken(url: nil, source: source, expiry: card.expiry, sameOriginOnly: true)
        } else if let href, !href.isEmpty, let url = URL(string: href), MTBrowserLocation.isRecordable(url) {
            let fromBiliController = card?.source == source && (card?.expiry ?? 0) >= now && BiliCardNavigation.isDesktop(source)
            clickToken = ClickToken(url: url, source: source, expiry: fromBiliController ? (card?.expiry ?? now) : now + Self.confirmPopupWindow,
                                    biliControllerLink: fromBiliController)
        } else if href == "", let card, card.source == source, card.expiry >= now {
            clickToken = ClickToken(url: nil, source: source, expiry: card.expiry)
        }
        if let pendingPopup, pendingPopup.source == source {
            _ = openPopupIfAuthorized(pendingPopup.request, source: source)
        }
    }

    private func reportBlockedPopup(_ reason: String) {
        MTLog.info("browser.engine.popupBlocked", ["reason": reason])
        emit(.popupBlocked)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        let request = navigationAction.request
        guard [.linkActivated, .other].contains(navigationAction.navigationType), navigationAction.sourceFrame.isMainFrame,
              let source = webView.url, let url = request.url, MTBrowserLocation.isRecordable(url) else {
            reportBlockedPopup("frame-or-destination"); return nil
        }
        // A repeated request for this in-flight destination cannot create a second
        // navigation, regardless of when its click bridge arrives.
        if isDuplicatePopup(request) { return nil }
        if openPopupIfAuthorized(request, source: source) { return nil }
        // The trusted click message and WKUIDelegate callback can arrive in either order.
        // Keep at most one candidate and do not navigate until the trusted bridge authorizes it.
        guard pendingPopup == nil, let intent = pendingCardClick, intent.source == source,
              intent.expiry >= ProcessInfo.processInfo.systemUptime else {
            reportBlockedPopup(clickToken != nil ? "target-mismatch" : (pendingPopup != nil ? "candidate-exists" : "no-controller-intent")); return nil
        }
        let candidate = PendingPopup(source: source, request: request)
        pendingPopup = candidate
        // Use the same deadline for both callback orders. WebContent may deliver
        // the trusted bridge after 250 ms on a busy page; that is still this A.
        let remaining = max(0, intent.expiry - ProcessInfo.processInfo.systemUptime)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard let self, self.pendingPopup?.id == candidate.id else { return }
            self.pendingPopup = nil
            self.reportBlockedPopup(self.clickToken == nil ? "no-trusted-bridge" : "target-mismatch")
        }
        return nil
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
        if frame.isMainFrame { emit(.unsupported("影院浏览器不提供摄像头和麦克风。")) }
    }
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        completionHandler(nil)
        if frame.isMainFrame { emit(.unsupported("影院浏览器不支持上传文件。")) }
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {

        MTLog.info("browser.engine.alertSuppressed", ["length": "\(message.count)"])
        emit(.dialog(kind: "alert", message: ""))
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (Bool) -> Void) {
        decisions.append((BrowserDecision(id: UUID(), message: String(message.prefix(240)), initial: nil), { completionHandler($0 != nil) }))
        emit(.decisionsChanged)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        decisions.append((BrowserDecision(id: UUID(), message: String(prompt.prefix(240)), initial: String((defaultText ?? "").prefix(4096))), completionHandler))
        emit(.decisionsChanged)
    }
}

extension WKWebEngine: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "mtModuleFault" {
            guard message.webView === webView, let id = resourceWorlds.first(where: { $0.value === message.world })?.key else { return }
            let now = ProcessInfo.processInfo.systemUptime
            var entry = resourceFaults[id] ?? (now, 0)
            if now - entry.start >= 60 { entry = (now, 0) }; entry.count += 1; resourceFaults[id] = entry
            if entry.count <= 5 || [10,25,50].contains(entry.count) {
                MTLog.warn("browser.module.jsError", ["module":id,"count":"\(entry.count)"])
            }
            return
        }
        guard message.webView === webView, let body = message.body as? String, body.utf8.count <= 8192 else { return }
        if message.frameInfo.isMainFrame, let source = message.frameInfo.request.url, let current = webView.url,
           source.scheme != current.scheme || source.host != current.host || source.port != current.port { return }
        if message.world === Self.listenerWorld, message.frameInfo.isMainFrame, message.name == BrowserScripts.bridgeName,
           let data = body.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           json["type"] == "native-link", let hrefDocument = json["documentURL"],
           let source = webView.url, URL(string: hrefDocument) == source {
            messageHandlers[message.name]?("{\"type\":\"native-activation\"}")
            let canceledPlaceholder = json["canceledPlaceholder"] == "1"
            #if DEBUG
            if let delay = debugTrustedClickBridgeDelay {
                let href = json["href"]
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: delay)
                    self?.authorizeTrustedPopup(href: href, source: source, canceledPlaceholder: canceledPlaceholder)
                }
                return
            }
            #endif
            authorizeTrustedPopup(href: json["href"], source: source, canceledPlaceholder: canceledPlaceholder)
            return
        }
        guard let handler = messageHandlers[message.name] else { return }
        handler(body)
    }
}

#if DEBUG
extension WKWebEngine {
    // MARK: - 测试台钩子（仅 DEBUG；release 构建不包含）

    /// 真实网页视图，供测试台执行 DOM 断言。
    var debugWebView: WKWebView { webView }

    /// 当前已注册的文档级脚本源码（测试台诊断站点注入用）。
    var debugUserScripts: [String] {
        webView.configuration.userContentController.userScripts.map(\.source)
    }

    /// 主动触发一次 WebContent 进程终止（WebKit 私有测试入口），验证崩溃恢复链路。
    ///
    /// - Returns: 实际使用的手段（`kill-pid` / `selector:<name>` / `none`）。
    /// - Note: 仅测试使用；不得在正式路径调用。
    @discardableResult
    func debugTerminateWebContentProcess() -> String {
        // 优先直接杀掉该 WebView 对应的 WebContent 进程（最接近真实崩溃）。
        let pidKeys = ["_webProcessIdentifier", "webProcessIdentifier", "_webProcessPID"]
        for key in pidKeys {
            if let pid = webView.value(forKey: key) as? pid_t, pid > 0 {
                kill(pid, SIGKILL)
                return "kill-pid"
            }
        }
        for name in ["_killWebContentProcess", "_killWebContentProcessAndResetState"] {
            let selector = NSSelectorFromString(name)
            if webView.responds(to: selector) {
                webView.perform(selector)
                return "selector:\(name)"
            }
        }
        return "none"
    }
}
#endif


/// 只允许恢复一次的脚本求值续体；超时后 WebKit 回调再回来会被丢弃。
final class ScriptContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Error>?
    private var finished = false

    func install(_ value: CheckedContinuation<String?, Error>) {
        lock.withLock { continuation = value }
    }

    func resume(returning value: String?) {
        let target: CheckedContinuation<String?, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let current = continuation
            continuation = nil
            return current
        }
        target?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let target: CheckedContinuation<String?, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let current = continuation
            continuation = nil
            return current
        }
        target?.resume(throwing: error)
    }

    func timeout() {
        resume(throwing: MTError(code: .timeout, message: BrowserStrings.Error.timeout,
                                 detail: BrowserStrings.Error.timeoutDetail))
    }
}
