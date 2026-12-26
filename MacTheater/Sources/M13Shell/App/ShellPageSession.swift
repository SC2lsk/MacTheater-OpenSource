// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: ShellPageSession.swift · 责任: 在既有首页焦点与可选文件页之间分派同一条输入流
import ContractKit
import Combine
import CoreKit
import SwiftUI

@MainActor final class ShellPageSession: ObservableObject {
    let router: Router
    private(set) var workspace: CinemaWorkspace?
    var playbackOnScreen: Bool { browser != nil || files?.slice.presented != nil }
    @Published private(set) var browserMediaPlaying = false
    /// 回家回执里的媒体清理字段：只有确认关闭才是 `.done`；`.pending`/`.timedOut` 都不能说成已停止。
    @Published public private(set) var mediaCleanup: HomeReturnReceipt.MediaCleanup = .none
    /// 最近一次 `detachForHome` 的清理句柄（无旧媒体时为 nil），供 ShellApp 在首页确认后等待并回填。
    private(set) var latestCleanup: HomeMediaCleanup?
    /// 最近一次回家请求的完整回执（由 ShellApp 确认窗口后写入）。`/api/state` 只读暴露阻塞原因。
    private(set) var lastHomeReturn: HomeReturnReceipt?
    func noteHomeReturn(_ receipt: HomeReturnReceipt) { lastHomeReturn = receipt }
    func installWorkspace(_ value: CinemaWorkspace) {
        workspace = value
        value.attach(to: self)
    }
    func pauseForExit() async -> Bool {
        guard let slice = files?.slice, slice.presented != nil else { return true }
        guard !slice.isLeaving else { return false }
        switch slice.playback.phase {
        case .paused, .ended: return true
        case .playing, .buffering: slice.playback.pause(); await slice.playback.drain()
        default: return false
        }
        // A submitted pause is not a confirmed pause. Never advance on timeout or failed save.
        let until = ContinuousClock.now + .seconds(1)
        while slice.playback.phase != .paused && ContinuousClock.now < until && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return slice === files?.slice && slice.playback.phase == .paused && slice.playback.notice == nil
    }
    var makeBrowser: MTBrowserFactory?
    /// 网页视图位置变化。窗口是网页当前所在的窗口，矩形是窗口基坐标。
    var onBrowserPageFrame: (@MainActor (NSWindow, CGRect) -> Void)?
    /// 离开浏览器。手机回到整窗画面。
    var onBrowserPageCleared: (@MainActor () -> Void)?
    @Published private(set) var browser: MTBrowserPage? { didSet { onRouteChange?() } }
    /// 浏览器页的网页视频是否全屏。全屏时外壳隐藏底部按键导航条等自己的浮层。
    @Published private(set) var browserVideoFullscreen = false
    private var browserID: UUID?
    func openBrowser(_ initialURL: URL? = nil) {
        guard let makeBrowser else { homeNotice = "暂时无法打开浏览器。"; return }
        // 不允许新旧两个 WKWebView 重叠；旧页必须先同步关掉。
        if browser != nil { leaveBrowser() }
        let id = UUID(); browserID = id; browserVideoFullscreen = false
        do {
            let page = try makeBrowser(initialURL) { [weak self] in
                guard let self, self.browserID == id else { return }; self.leaveBrowser()
            }
            page.onMediaPlaybackChange = { [weak self] active in
                guard let self, browserID == id else { return }; browserMediaPlaying = active
            }
            page.onVideoFullscreenChange = { [weak self] active in
                guard let self, self.browserID == id else { return }
                self.browserVideoFullscreen = active
                // 进入/退出网页视频全屏时关键窗口会切到 WK 全屏窗口；必须立刻重算光标前台，
                // 否则首次全屏后闲置隐藏不会启动，系统鼠标一直显示。
                self.onRouteChange?()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let self, self.browserID == id else { return }
                    self.onRouteChange?()
                }
            }
            page.onPageFrame = { [weak self] window, rect in
                guard let self, browserID == id else { return }
                onBrowserPageFrame?(window, rect)
            }
            guard browserID == id else { page.shutdown(); return }; browser = page
        } catch { browserID = nil; homeNotice = "浏览器无法打开，请返回后重试。" }
    }
    private func leaveBrowser() {
        guard let outgoing = browser else { browserID = nil; return }
        outgoing.stopMedia(); browserID = nil; browserVideoFullscreen = false; browserMediaPlaying = false
        outgoing.onPageFrame = nil
        onBrowserPageCleared?()
        outgoing.shutdown(); browser = nil
    }
    private let makeFiles: (Int) throws -> MTFilePage?
    private let makeLocalFiles: MTLocalFilePageFactory
    private let makeDownloads: (@MainActor () -> CinemaDownloadsPage?)?
    private let makeRoot: (Int) -> MTServerRootPage?
    var onRouteChange: (() -> Void)?
    @Published private(set) var serverRoot: MTServerRootPage? { didSet { onRouteChange?() } }
    private var opening: Task<Void, Never>?
    private var attempt: UUID?
    @Published private(set) var files: MTFilePage? {
        didSet {
            onRouteChange?()
            // 文件页打开期间禁止媒体地图扫描切换 NAS 挂载，否则深层目录会突然读失败。
            MediaMapCenter.shared.setNASFilePageOpen(files != nil)
        }
    }
    /// 本机 BT 下载任务页；与文件页/浏览器互斥。
    @Published private(set) var downloads: CinemaDownloadsPage? { didSet { onRouteChange?() } }
    // MARK: 观看记录
    let watchHistory: CinemaWatchHistory
    @Published private(set) var history: CinemaHistoryPage? { didSet { onRouteChange?() } }
    /// 放映厅上的连接手机页。盖住当前页面，返回后回到原来的画面。
    @Published private(set) var phone: AnyView? { didSet { onRouteChange?() } }
    var makePhonePage: ((@escaping () -> Void) -> AnyView)?
    private var historyOpening: Task<Void, Never>?
    /// 观看记录要求先连接 NAS 时暂存；目录出现后自动继续打开这一条。
    private var pendingHistory: CinemaWatchEntry?
    private var historySubscription: AnyCancellable?
    /// 进入文件页（共享名可为空：配置的默认根目录）。播放视频时按文件夹写观看记录。
    private func showFiles(_ page: MTFilePage, share: String?, allowHistory: Bool = true) {
        let store = watchHistory
        page.slice.onVideoOpened = { entry, path in
            guard allowHistory else { return }
            store.record(share: share, chain: path.map { CinemaWatchFolder(id: $0.id, title: $0.title) },
                         fileID: entry.id, fileTitle: entry.title)
        }
        files = page
    }
    var openNAS: (() -> Void)?
    /// 首页「连接手机」卡片。打开管理窗口里的配对页；未接线时卡片给出说明，不自己创建服务。
    var openPhone: (() -> Void)?
    /// Production NAS entry is distinct from the explicit switch-device/setup form. Neither
    /// selecting/focusing this tile nor displaying the window may invoke credential restoration.
    var activateNAS: (() -> Void)?
    private var requestedNAS = false
    func authorizeNASNavigation() { requestedNAS = true }
    @Published private(set) var homeSelection = 0
    @Published private(set) var homePage = 0
    @Published private(set) var homeNotice: String?
    /// 首页麦克风按钮的展示状态。真正录音、本地转写和 AI 发送都在 MTApp 的
    /// CinemaVoiceController 里；这里只保留可 SwiftUI 渲染的值，不接触音频。
    @Published private(set) var homeVoice: CinemaHomeVoiceState?
    /// 由宿主接入（runMock 的参数）。update 回调用于把开始/转写/处理完成的状态发回本会话。
    var homeVoiceStart: ((@escaping @MainActor (CinemaHomeVoiceState?) -> Void) -> Void)?
    var homeVoiceStop: (() -> Void)?
    var homeVoiceCancel: (() -> Void)?
    let webLinks: CinemaWebLinks
    private var homeEntries: [CinemaHomeItem] {
        CinemaHomeItem.builtIns(history: watchHistory.enabled) + webLinks.pinnedSites.map(CinemaHomeItem.site)
    }
    private var games: CinemaGameShelf?
    func installGames(_ shelf: CinemaGameShelf) {
        games?.changed = nil
        games = shelf
        shelf.changed = { [weak self, weak shelf] previous in
            guard let self, let shelf else { return }
            self.objectWillChange.send()
            guard self.homePage >= self.standardPages, self.homeSelection >= 0 else { return }
            let old = (self.homePage - self.standardPages) * CinemaHomeLayout.capacity + self.homeSelection
            let index = previous.indices.contains(old)
                ? shelf.tiles.firstIndex(where: { $0.id == previous[old].id }) ?? 0 : shelf.tiles.count
            self.homePage = self.standardPages + index / CinemaHomeLayout.capacity
            self.homeSelection = index % CinemaHomeLayout.capacity
        }
        objectWillChange.send()
    }
    private var standardPages: Int { CinemaHomeLayout.pageCount(for: homeEntries.count) }
    private var storedPageCount: Int {
        standardPages + (games.map { CinemaHomeLayout.pageCount(for: $0.tiles.count + 1) } ?? 0)
    }
    var homeDisplayPage: Int { min(homePage, storedPageCount - 1) }
    var homeSlots: [CinemaHomeItem?] {
        guard let games, homeDisplayPage >= standardPages else {
            return CinemaHomeLayout.slots(for: homeEntries, page: homeDisplayPage)
        }
        let entries = games.tiles.map(CinemaHomeItem.game) + [.manageGames]
        let start = (homeDisplayPage - standardPages) * CinemaHomeLayout.capacity
        return (0..<CinemaHomeLayout.capacity).map { entries.indices.contains(start + $0) ? entries[start + $0] : nil }
    }
    var homePageCount: Int { storedPageCount }
    var resolvedHomeSelection: Int {
        if homeSelection == CinemaHomeLayout.settings || homeSelection == CinemaHomeLayout.voice { return homeSelection }
        let slots = homeSlots
        return slots.indices.contains(homeSelection) && slots[homeSelection] != nil ? homeSelection : (slots.firstIndex { $0 != nil } ?? 0)
    }
    var productionHome: Bool { openNAS != nil }
    /// 首页语音按钮：仅在真正的主页可见、没有弹层和正在进行的语音任务时开始。
    /// 没接语音控制器时明确提示，不假装已开始录音。
    func beginHomeVoice() {
        guard showingHome, homeNotice == nil, homeVoice == nil, !closing else { return }
        guard let homeVoiceStart else {
            homeNotice = "语音控制尚未就绪。"
            return
        }
        homeVoiceStart { [weak self] state in
            guard let self, !self.closing else { return }
            self.homeVoice = state
        }
    }
    func finishHomeVoice() {
        guard homeVoice?.phase == .listening else { return }
        homeVoiceStop?()
    }
    func cancelHomeVoice() {
        homeVoiceCancel?()
        homeVoice = nil
    }
    func dismissHomeVoice() {
        guard let homeVoice, homeVoice.isTerminal else { return }
        self.homeVoice = nil
    }
    /// 主按钮复用同一个入口：聆听时“说完了”，进行中“取消”，完成/失败时“关闭”。
    func primaryHomeVoiceAction() {
        guard let homeVoice else { return }
        switch homeVoice.phase {
        case .listening: finishHomeVoice()
        case .transcribing, .thinking: cancelHomeVoice()
        case .done, .failed: dismissHomeVoice()
        }
    }
    func focusHome(_ index: Int) {
        guard showingHome, homeNotice == nil, homeVoice == nil else { return }
        let slots = homeSlots
        guard index == CinemaHomeLayout.settings || index == CinemaHomeLayout.voice
                || (slots.indices.contains(index) && slots[index] != nil) else { return }
        homeSelection = index
    }
    func activateHome(_ index: Int) {
        guard showingHome, homeNotice == nil, homeVoice == nil, !closing else { return }
        if index == CinemaHomeLayout.voice {
            focusHome(index)
            beginHomeVoice()
            return
        }
        if index == CinemaHomeLayout.settings {
            focusHome(index)
            if let workspace { workspace.settings.openSettings() } else { homeNotice = "暂时无法打开设置。" }
            return
        }
        let slots = homeSlots
        guard slots.indices.contains(index), let item = slots[index] else { return }
        focusHome(index)
        switch item {
        case .nas:
            if let root = makeRoot(0) { requestedNAS = false; serverRoot = root; return }
            if let activateNAS { authorizeNASNavigation(); activateNAS(); return }
            do {
                if let page = try makeFiles(0) { showFiles(page, share: nil); page.activate() }
                else { openNAS?() }
            } catch { homeNotice = "无法打开影片，请返回后重试。" }
        case .localFiles:
            do {
                guard let page = try makeLocalFiles(nil) else {
                    homeNotice = "本地文件功能未启用。请先在管理窗口完成本地文件授权。"; return
                }
                showFiles(page, share: nil, allowHistory: false); page.activate()
            } catch let error as MTLocalFilePageError {
                homeNotice = error.errorDescription
            } catch { homeNotice = "无法打开本地文件，请返回后重试。" }
        case .downloads:
            guard let page = makeDownloads?() else {
                homeNotice = "BT 下载引擎未就绪。请打开管理窗口的「BT 下载」页检查。"; return
            }
            page.start(); downloads = page
        case .phone: showPhonePage()
        case .history: pendingHistory = nil; history = CinemaHistoryPage(store: watchHistory)
        case .browser, .add: openBrowser()
        case .site(let link): openBrowser(link.url)
        case .game(let tile): games?.select(tile.id)
        case .manageGames: games?.select(nil)
        }
    }
    private func moveHome(_ direction: FocusDirection) {
        focusHome(CinemaHomeLayout.move(resolvedHomeSelection, in: homeSlots, direction: direction))
    }
    @discardableResult func changeHomePage(_ amount: Int) -> Bool {
        guard productionHome, showingHome, homeNotice == nil, homeVoice == nil else { return false }
        let next = homeDisplayPage + amount
        guard (0..<homePageCount).contains(next) else { return false }
        homePage = next; homeSelection = homeSlots.firstIndex { $0 != nil } ?? 0
        return true
    }
    func showPhonePage() {
        guard let makePhonePage else {
            if let openPhone { openPhone(); return }
            homeNotice = "手机遥控未就绪。"; return
        }
        guard phone == nil else { return }
        let id = UUID(); phoneID = id
        phone = makePhonePage { [weak self] in
            guard self?.phoneID == id else { return }
            self?.closePhone()
        }
    }

    private var phoneID: UUID?
    func closePhone() { phoneID = nil; phone = nil }

    func pageFromTrigger(_ direction: MTDirection) -> Bool {
        if direction != .up && direction != .down { return false }
        if homeVoice != nil { return false }
        if phone != nil { return false }
        let delta = direction == .up ? -1 : 1
        if let files { return files.slice.page(by: delta) }
        if downloads != nil { return false }
        return changeHomePage(delta)
    }
    @discardableResult func previousHomePage() -> Bool { changeHomePage(-1) }
    func dismissHomeNotice() { homeNotice = nil }
    private var closing = false
    var showingHome: Bool { workspace?.coversPage != true && browser == nil && files == nil && downloads == nil && serverRoot == nil && history == nil && phone == nil && router.page == .home }

    init(router: Router = Router(), makeRoot: @escaping (Int) -> MTServerRootPage? = { _ in nil },
         webLinks: CinemaWebLinks = .shared, watchHistory: CinemaWatchHistory = CinemaWatchHistory(fileURL: nil),
         makeLocalFiles: @escaping MTLocalFilePageFactory = { _ in nil },
         makeDownloads: (@MainActor () -> CinemaDownloadsPage?)? = nil,
         makeFiles: @escaping (Int) throws -> MTFilePage?) {
        self.router = router; self.makeRoot = makeRoot; self.webLinks = webLinks; self.makeFiles = makeFiles
        self.makeLocalFiles = makeLocalFiles; self.makeDownloads = makeDownloads
        self.watchHistory = watchHistory
        // 开关观看记录会增减首页卡片；homeDisplayPage/resolvedHomeSelection 会把焦点收敛到有效卡片。
        historySubscription = watchHistory.$enabled.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    // MARK: - 观看记录页

    private func closeHistory() {
        historyOpening?.cancel(); historyOpening = nil; pendingHistory = nil; history = nil
    }

    /// 打开记录所在的文件夹并把焦点放到那一集上；只定位，不播放。
    func chooseHistory(_ index: Int) {
        guard !closing, files == nil, let page = history, historyOpening == nil, !page.loading,
              page.entries.indices.contains(index) else { return }
        page.select(index)
        openHistoryEntry(page.entries[index], from: page)
    }

    private func openHistoryEntry(_ entry: CinemaWatchEntry, from page: CinemaHistoryPage) {
        if let share = entry.share {
            guard let root = makeRoot(0) else {
                // 尚未连接 NAS：先用已保存的登录连接，目录出现后自动继续打开这一条。
                if let activateNAS {
                    pendingHistory = entry; page.message = "正在连接 NAS，连接后自动打开该文件夹…"
                    authorizeNASNavigation(); activateNAS()
                } else { page.message = "请先在首页进入 NAS 媒体库并登录，再打开这条记录。" }
                return
            }
            guard let grantedLabel = root.existingGrantLabel(share), root.shares.contains(where: { $0.utf8.elementsEqual(grantedLabel.utf8) }) else { page.message = "请先在 NAS 页面明确授权这条记录所在的目录，再重试。"; return }
            page.setLoading(true)
            historyOpening = Task { @MainActor [weak self] in
                do {
                    let files = try await root.openShare(grantedLabel)
                    guard let self, !Task.isCancelled, self.history === page, self.files == nil else { await files.slice.close(); return }
                    self.historyOpening = nil
                    self.finishHistoryOpen(files, entry: entry, share: share, page: page)
                } catch {
                    guard let self, self.history === page else { return }
                    self.historyOpening = nil; page.setLoading(false, message: "无法打开共享「\(share)」，请检查 NAS 连接后重试。")
                }
            }
            return
        }
        do {
            guard let files = try makeFiles(0) else { page.message = "默认媒体目录不可用。"; return }
            finishHistoryOpen(files, entry: entry, share: nil, page: page)
        } catch { page.message = "无法打开影片目录，请返回后重试。" }
    }

    private func finishHistoryOpen(_ files: MTFilePage, entry: CinemaWatchEntry, share: String?, page: CinemaHistoryPage) {
        let browser = files.slice.browser
        guard browser.directoryID == entry.rootID else {
            page.setLoading(false, message: "这条记录所在的媒体目录已变更，无法定位。")
            Task { await files.slice.close() }; return
        }
        let chain = entry.chain.dropFirst().map { (id: $0.id, title: $0.title) }
        if chain.isEmpty {
            // 视频就在共享根目录：只需让根目录载入后聚焦到它。
            _ = browser.restoreFocus(entry.fileID)
        } else { _ = browser.restore(chain: chain, focus: entry.fileID) }
        page.setLoading(false)
        history = nil; pendingHistory = nil
        showFiles(files, share: share); files.activate()
    }

    /// Start without blocking the serial keyboard event reader: Esc must still work while the host mounts a share.
    func chooseShare(_ index: Int) {
        guard !closing, files == nil, let root = serverRoot, opening == nil, root.shares.indices.contains(index) else { return }
        root.select(index); root.setLoading(true)
        let token = UUID(); attempt = token
        opening = Task { @MainActor [weak self] in
            do {
                let page = try await root.openShare(root.shares[index])
                guard let self, !self.closing, self.attempt == token, self.serverRoot === root, !Task.isCancelled else {
                    await page.slice.close(); return
                }
                self.opening = nil; self.attempt = nil; root.setLoading(false)
                let historyID = root.historyIdentifier(root.shares[index])
                self.showFiles(page, share: historyID, allowHistory: historyID != nil); page.activate()
            } catch {
                guard let self, self.attempt == token, self.serverRoot === root else { return }
                self.opening = nil; self.attempt = nil; root.setLoading(false, error: error)
            }
        }
    }

    var canConfigureNAS: Bool {
        guard !closing, browser == nil, files == nil, downloads == nil, workspace?.exit.isPresented != true else { return false }
        return showingHome || serverRoot != nil || history != nil || (workspace.map { $0.settings.page != .none } ?? false)
    }

    /// Successful login or remembered session: open/refresh the root, never interrupt an active file session.
    func showServerRoot() {
        guard !closing, files == nil, activateNAS == nil || requestedNAS else { return }
        if let workspace, workspace.coversPage { workspace.pendingRoot = true; return }
        guard canConfigureNAS, router.overlay == nil, let next = makeRoot(0) else { return }
        requestedNAS = false
        let selected: String? = serverRoot.flatMap { root in root.shares.indices.contains(root.selection) ? root.shares[root.selection] : nil }
        leaveRoot()
        if let selected, let i = next.shares.firstIndex(of: selected) { next.select(i) }
        homeNotice = nil; homePage = 0; homeSelection = 0
        if let entry = pendingHistory, let page = history {
            // 由观看记录触发的 NAS 连接：直接继续打开那条记录，不停在共享列表。
            pendingHistory = nil; page.message = nil
            openHistoryEntry(entry, from: page)
            if files != nil || historyOpening != nil { return }
        }
        history = nil
        serverRoot = next
    }

    private func leaveRoot() {
        attempt = nil; opening?.cancel(); opening = nil
        serverRoot?.setLoading(false); serverRoot = nil
    }

    /// false 仅由首页返回产生，交由窗口执行正常关闭。
    func handle(_ event: MTInputEvent) async -> Bool {
        guard !closing else { return true }
        // 阅读器打开时按键已由模块自己的监听消费；关闭后只对返回类事件做 0.35s 兜底，
        // 不吞 A/Menu/方向键/键盘等正常输入（避免形成操作死区）。
        // 1.3.7：手机遥控（remoteInput / seek 手势）在进入 inputs 前已由 ShellApp/RemoteGestureRouter
        // 经 ImageReaderRemoteInput 映射并消费；未映射的输入仍走这里保持原行为（menu 等在阅读器打开时
        // 不叠加快捷菜单，关闭后返回回声由下方 0.35s 窗口吞掉）。
        if let reader = files?.slice.imageReader {
            if reader.isOpen { return true }
            if reader.shouldSwallowCloseEcho() {
                switch event {
                case .back, .key(.escape), .key(.backspace):
                    return true
                case .confirm where workspace?.settings.swappedButtons == true:
                    // 交换确认/返回后，物理 B 的语义是 .confirm；关闭阅读器后的残留也要吞掉。
                    return true
                default:
                    break
                }
            }
        }
        if let workspace, await workspace.handle(event) { return true }
        if homeVoice != nil {
            switch event {
            case .back, .key(.escape), .key(.backspace): cancelHomeVoice()
            case .confirm, .key(.enter): primaryHomeVoiceAction()
            default: break
            }
            return true
        }
        if phone != nil {
            switch event {
            case .back, .key(.escape), .key(.backspace): closePhone()
            default: break
            }
            return true
        }
        if let browser { _ = await browser.handle(event); return true }
        if let files {
            if !(await files.slice.handle(event)) {
                await files.slice.close()
                if self.files === files { self.files = nil }
            }
            return true
        }
        if let page = downloads {
            if await page.handle(event) { return true }
            page.stop()
            if downloads === page { downloads = nil }
            onRouteChange?()
            return true
        }
        if let page = history {
            switch event {
            case .move(.up), .key(.up): page.select(page.selection - 1)
            case .move(.down), .key(.down): page.select(page.selection + 1)
            case .confirm, .key(.enter): chooseHistory(page.selection)
            case .back, .key(.escape), .key(.backspace): closeHistory()
            default: break
            }
            return true
        }
        if let root = serverRoot {
            switch event {
            case .move(.up), .key(.up): root.select(root.selection - 1)
            case .move(.down), .key(.down): root.select(root.selection + 1)
            case .confirm, .key(.enter): chooseShare(root.selection)
            case .back, .key(.escape), .key(.backspace): leaveRoot()
            default: break
            }
            return true
        }
        if showingHome, productionHome {
            if homeNotice != nil {
                switch event { case .confirm, .key(.enter), .back, .key(.escape), .key(.backspace): dismissHomeNotice(); default: break }
                return true
            }
            switch event {
            case .move(.up), .key(.up): moveHome(.up)
            case .move(.down), .key(.down): moveHome(.down)
            case .move(.left), .key(.left): moveHome(.left)
            case .move(.right), .key(.right): moveHome(.right)
            case .confirm, .key(.enter): activateHome(resolvedHomeSelection)
            case .menu: if homeDisplayPage == 0 && resolvedHomeSelection == 0 { openNAS?() }
            case .back, .key(.escape), .key(.backspace):
                _ = previousHomePage(); return true  // Home Back navigates only; never closes the cinema.
            default: break
            }
            return true
        }
        switch event {
        case .confirm, .key(.enter):
            if showingHome, router.overlay == nil, let i = router.focusedIndex {
                if let root = makeRoot(i) { serverRoot = root; return true }
                do {
                    if let page = try makeFiles(i) {
                        showFiles(page, share: nil)
                        page.activate()
                        return true
                    }
                } catch {
                    // A configured cinema surface failed to initialize: never fall through to mock playback.
                    _ = router.present(MTAlert(id: "cinema-surface", severity: .warn, code: "ui.cinema.unavailable",
                                               title: "无法打开影片，请返回后重试。", detail: "",
                                               surface: .overlay, dedupeKey: "ui.cinema.unavailable", ttlSec: 0))
                    return true
                }
            }
        default: break
        }
        return router.handle(event)
    }

    /// Publish Home before awaiting the old file page. Never resolve a cleanup
    /// through `self.files`: the user may already be playing something else.
    ///
    /// 返回的句柄可查询/等待旧页清理：`.pending` → `.done`（确认关闭）或 `.timedOut`
    /// （到时限仍未关闭，之后可能迟到 `.done`）。同步回执字段 `mediaCleanup` 与之保持一致。
    @discardableResult
    func detachForHome(timeout: Duration = .seconds(5),
                       onTimeout: (@MainActor () -> Void)? = nil,
                       closeFile: @escaping @MainActor (MTFilePage) async -> Void = { await $0.slice.close() }) -> HomeMediaCleanup? {
        guard !closing else { return nil }
        if browser != nil { MTLog.info("media.exit.input", ["monotonicNs":String(DispatchTime.now().uptimeNanoseconds)]) }
        requestedNAS = false
        workspace?.pendingRoot = false
        let outgoing = files, web = browser
        outgoing?.slice.onVideoOpened = nil
        outgoing?.slice.playback.exit()
        browserID = nil; browserVideoFullscreen = false; browserMediaPlaying = false
        web?.onPageFrame = nil; web?.onMediaPlaybackChange = nil; web?.onVideoFullscreenChange = nil
        if web != nil { onBrowserPageCleared?() }
        downloads?.stop(); downloads = nil
        leaveRoot()
        closeHistory()
        closePhone()
        homeNotice = nil
        files = nil; browser = nil
        onRouteChange?()
        web?.stopMedia()
        // 浏览器必须在首页发布后立刻拆掉。若拖到异步 cleanup，AI 马上再 open_url
        // 会先建新 WKWebView，旧引擎随后 tearDown，屏幕就会偶发灰白。
        web?.shutdown()
        guard outgoing != nil || web != nil else {
            latestCleanup = nil
            mediaCleanup = .none
            return nil
        }
        let cleanup = HomeMediaCleanup(
            timeout: timeout,
            timeoutHandler: { [weak self] in
                guard let self else { return }
                if let onTimeout { onTimeout(); return }
                self.mediaCleanupTimedOut()
            },
            close: {
                web?.shutdown()
                if let outgoing { await closeFile(outgoing) }
            })
        cleanup.onChange = { [weak self, weak cleanup] state in
            guard let self, let cleanup, self.latestCleanup === cleanup else { return }
            self.mediaCleanup = state
        }
        latestCleanup = cleanup
        mediaCleanup = .pending
        return cleanup
    }

    private func mediaCleanupTimedOut() {
        MTLog.warn("media.exit.cleanup.timeout", [:])
        guard !closing, let workspace else { return }
        workspace.settings.present(MTAlert(id: "media-cleanup", severity: .warn, code: "media.cleanup.timeout",
            title: "上个页面尚未关闭，媒体可能仍在播放。", detail: "返回已完成，但旧页媒体尚未确认停止。", surface: .toast,
            dedupeKey: "media.cleanup.timeout", ttlSec: 6), playing: playbackOnScreen)
    }

    /// 发布首页并返回会话层回执：requestAccepted / routePublished / mediaCleanup。
    /// 窗口可见与可输入只能由持有窗口的 ShellApp 用 `HomeReturnGate` 补齐；补齐前
    /// `homeVisible` / `inputAvailable` 必须保持 false——路由发布不是首页成功。
    @discardableResult
    func returnHome(timeout: Duration = .seconds(5)) async -> HomeReturnReceipt {
        guard !closing else {
            let receipt = HomeReturnReceipt.rejected(.closing)
            lastHomeReturn = receipt
            return receipt
        }
        let cleanup = detachForHome(timeout: timeout)
        let published = showingHome
        let receipt = HomeReturnReceipt(requestAccepted: true, routePublished: published,
                                        homeVisible: false, inputAvailable: false,
                                        blockedBy: published ? [] : [.homeNotShown],
                                        mediaCleanup: cleanup?.state ?? .none)
        lastHomeReturn = receipt
        return receipt
    }

    func finish() async {
        closing = true; workspace?.shutdown(); leaveBrowser(); leaveRoot(); closeHistory(); closePhone()
        downloads?.stop(); downloads = nil
        if let files { await files.slice.close(); self.files = nil }
    }

    // MARK: - 1.5.0.20 媒体地图本地优先播放（NAS / 已授权本地目录）

    /// 先回首页（管理窗口/设置/看片/浏览器等覆盖页都先正常离开），再以真实文件页打开目标。
    private func enterHomeForMediaPlayback() async throws {
        guard !closing else { throw MediaPlaybackError.busy }
        if showingHome { return }
        if let workspace {
            let receipt = await workspace.enterHomeFromManagement()
            guard receipt.requestAccepted else {
                throw MediaPlaybackError.openingFailed(
                    receipt.blockedMessage ?? "当前页面无法返回首页，请先关闭弹层或管理窗口后重试")
            }
        } else {
            _ = await returnHome()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !showingHome {
            if Task.isCancelled { throw CancellationError() }
            if ContinuousClock.now >= deadline { throw MediaPlaybackError.openingFailed("等待首页超时") }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    /// 失败时关闭半开的文件页，不留下已加载但没播放的空页。
    private func closeMediaPage(_ page: MTFilePage) async {
        page.slice.onVideoOpened = nil
        await page.slice.close()
        if files === page { files = nil }
    }

    /// 地图条目必须仍然在授权/连接中：通过 `existingGrantLabel`（不扩权）与 `openShare`
    /// 的现有授权校验，再校验目录根与地图 rootURI 一致。
    func playNASMedia(_ entry: MediaMap.Entry) async throws -> String {
        try Task.checkCancellation()
        guard entry.source == .nas else { throw MediaPlaybackError.sourceMismatch }
        guard !closing else { throw MediaPlaybackError.busy }
        try await enterHomeForMediaPlayback()
        guard let root = makeRoot(0) else {
            throw MediaPlaybackError.notConnected("尚未连接 NAS 或没有共享目录")
        }
        guard let label = root.existingGrantLabel(entry.grantLabel),
              root.shares.contains(where: { $0.utf8.elementsEqual(label.utf8) }) else {
            throw MediaPlaybackError.unauthorized("NAS 共享目录「\(entry.grantLabel)」未授权或已撤销")
        }
        let page: MTFilePage
        do { page = try await root.openShare(label) }
        catch {
            throw MediaPlaybackError.notConnected("无法打开共享「\(label)」：\(error.localizedDescription)")
        }
        return try await playMediaInPage(page, entry: entry, historyShare: entry.grantLabel, allowHistory: true)
    }

    /// 本地目录：用地图里的授权根路径打开真实的本地文件页（工厂会再次核对授权），
    /// 再按 chain 恢复到文件所在目录。授权被撤销时拒绝并关闭半开 page。
    func playLocalMedia(_ entry: MediaMap.Entry) async throws -> String {
        try Task.checkCancellation()
        guard entry.source == .local else { throw MediaPlaybackError.sourceMismatch }
        guard let rootPath = URL(string: entry.rootURI)?.path, entry.rootURI.hasPrefix("file://"),
              rootPath.hasPrefix("/") else {
            throw MediaPlaybackError.stale("本地地图条目的授权根 URI 无效")
        }
        guard !closing else { throw MediaPlaybackError.busy }
        try await enterHomeForMediaPlayback()
        let page: MTFilePage
        do {
            guard let made = try makeLocalFiles(rootPath) else {
                throw MediaPlaybackError.unauthorized("本地文件功能未启用或授权已失效")
            }
            page = made
        } catch let error as MediaPlaybackError { throw error }
        catch {
            throw MediaPlaybackError.unauthorized("本地目录授权已失效：\(error.localizedDescription)")
        }
        return try await playMediaInPage(page, entry: entry, historyShare: nil, allowHistory: false)
    }

    /// 共用播放链：校验 rootURI → restore(chain)/restoreFocus → showFiles → activate →
    /// 等 rows 加载 → choose(rowID: path) → 等 presented + 播放阶段 → 返回本机回读文本。
    private func playMediaInPage(_ page: MTFilePage, entry: MediaMap.Entry,
                                 historyShare: String?, allowHistory: Bool) async throws -> String {
        let slice = page.slice
        let browser = slice.browser
        do {
            guard browser.directoryID == entry.rootURI else {
                throw MediaPlaybackError.stale("媒体地图的授权根与当前目录不一致")
            }
            let chain = entry.chain.dropFirst().map { (id: $0.id, title: $0.title) }
            let restored = chain.isEmpty ? browser.restoreFocus(entry.path)
                                         : browser.restore(chain: chain, focus: entry.path)
            guard restored else { throw MediaPlaybackError.stale("无法恢复目录焦点") }
            showFiles(page, share: historyShare, allowHistory: allowHistory)
            page.activate()
            let deadline = ContinuousClock.now + .seconds(10)
            var permissionDeadline: ContinuousClock.Instant?
            while true {
                try Task.checkCancellation()
                if browser.loadFailed {
                    throw MediaPlaybackError.stale("文件页无法读取该目录（授权可能已撤销或 NAS 已断开）")
                }
                if browser.canBrowse {
                    if let row = browser.rows.first(where: { $0.id == entry.path }) {
                        if slice.canChoose(row) { break }
                        // NAS 的信任确认（confirm）是异步的：短暂等待；本地 localPermit 失败也会
                        // 在截止后明确报未授权，不会硬选。
                        let until = permissionDeadline ?? ContinuousClock.now + .seconds(2)
                        permissionDeadline = until
                        if ContinuousClock.now >= until {
                            throw MediaPlaybackError.unauthorized("该文件不在当前授权范围内")
                        }
                    } else {
                        throw MediaPlaybackError.stale("目录里已找不到该文件（可能被移动/删除）")
                    }
                } else if ContinuousClock.now >= deadline {
                    throw MediaPlaybackError.openingFailed("等待文件列表超时")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            slice.choose(rowID: entry.path)
            let playDeadline = ContinuousClock.now + .seconds(12)
            while true {
                try Task.checkCancellation()
                if let notice = slice.playback.notice {
                    throw MediaPlaybackError.unconfirmed("播放器报错：\(notice)")
                }
                if slice.presented?.id == entry.path,
                   slice.playback.phase == .playing || slice.playback.phase == .paused {
                    break
                }
                if slice.playback.phase == .failed {
                    throw MediaPlaybackError.unconfirmed("播放器没有进入播放阶段")
                }
                if ContinuousClock.now >= playDeadline {
                    throw MediaPlaybackError.unconfirmed("等待播放器起播超时")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let playback = slice.playback
            let phaseText: String
            switch playback.phase {
            case .playing: phaseText = "playing"
            case .paused: phaseText = "paused"
            default: phaseText = playback.phase.remoteLabel
            }
            return "已开始\(entry.source == .nas ? " NAS " : "本地")播放：\(entry.name)（\(entry.location)）。"
                + "播放器回读：\(phaseText)，进度 \(playback.positionMs / 1000) / \(playback.durationMs / 1000) 秒。"
                + "请用 get_playback_state 再次确认。"
        } catch {
            await closeMediaPage(page)
            throw error
        }
    }
}

@MainActor struct ShellSessionView: View {
    @ObservedObject var session: ShellPageSession
    @ObservedObject private var links: CinemaWebLinks
    @StateObject private var edge = EdgeState()
    init(session: ShellPageSession) {
        self.session = session
        self.links = session.webLinks
    }
    var body: some View {
        if let workspace = session.workspace { CinemaWorkspaceView(workspace: workspace) { contents } }
        else { contents }
    }
    @ViewBuilder private var contents: some View {
        if let phone = session.phone { phone }
        else if let browser = session.browser { browser.view }
        else if let files = session.files { files.view }
        else if let downloads = session.downloads { CinemaDownloadsView(page: downloads) }
        else if let page = session.history { CinemaHistoryView(page: page, choose: session.chooseHistory) }
        else if let root = session.serverRoot { ServerRootView(root: root, choose: session.chooseShare) }
        else if session.productionHome {
            ZStack {
                CinemaHomeView(items: session.homeSlots, selection: session.resolvedHomeSelection,
                                page: session.homeDisplayPage, pageCount: session.homePageCount,
                                activate: session.activateHome, changePage: session.changeHomePage,
                                voice: session.homeVoice,
                                activateVoice: { session.beginHomeVoice() },
                                primaryVoiceAction: { session.primaryHomeVoiceAction() },
                                cancelVoice: { session.cancelHomeVoice() })
                    .allowsHitTesting(session.homeNotice == nil)
                if let title = session.homeNotice {
                    Color.black.opacity(0.66).ignoresSafeArea()
                    VStack(spacing: 26) {
                        Text(title).font(.system(size: 36, weight: .medium)).foregroundStyle(.white)
                        Button("返回首页", action: session.dismissHomeNotice).font(.system(size: 26))
                    }.padding(48).background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 24))
                }
            }
        } else { MockNavigationView(router: session.router, edgeState: edge) }
    }
}
