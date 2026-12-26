// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import M13Shell
import M14Ops

private var cinemaVersion: String { DevelopmentChannel.version }

@MainActor final class CinemaManagementWindow: NSObject, NSWindowDelegate, ObservableObject, ManagementPadWindow {
    enum Page: String, CaseIterable { case overview = "概览", power = "电源逻辑", nas = "网络与 NAS", remote = "手机遥控", ai = "AI 助手", organizer = "下载整理", localFiles = "本地文件授权", directories = "授权目录", modules = "模块管理", downloads = "BT 下载", diagnostics = "诊断与关于" }
    var organizer: CinemaOrganizer?
    var ai: CinemaAI?
    let modules: CinemaModuleManagement, nas: CinemaNASHome
    let localFiles: CinemaLocalFileManagement?
    let downloads: CinemaDownloadManagement?
    let remote: CinemaRemoteService?
    /// Shared card model for the management overview / 手机遥控 page. When the host does not inject
    /// one (main.swift not wired yet), it is created here from `remote`, so the page still works.
    let remoteCard: RemotePairingCardModel?
    let background = BackgroundRunController()
    private let preferences = UserDefaults(suiteName:DevelopmentChannel.suite("MacTheater.Management")) ?? .standard
    private let marker = ManagementEntryPolicy.managementFrontedDefaultsKey
    @Published var page: Page = .overview { didSet { if oldValue == .modules && page != .modules { modules.panel.cancel() }; preferences.set(page.rawValue,forKey:"page"); if page == .modules || page == .directories { modules.panel.reload() } } }
    @Published var directoryList: [URL] = []
    @Published var searchText = ""
    @Published var directoryError = ""
    var alerts: T18AlertCenter?
    /// 返回影院首页的完整回执：homeReady 才关闭管理窗口；被阻塞时留下并显示「返回待完成」原因。
    var goToCinemaHome: HomeReturnHandler?
    var openCinemaPhone: (@MainActor () -> Void)?
    @Published var navigating = false
    @Published var navigationError = ""
    /// 左侧「进入主界面」的确认弹窗是否显示（SwiftUI `.alert` 绑定）。
    @Published var showingEnterConfirmation = false
    /// 1.5.0「测试设置环境」自检是否正在运行（按钮显示“正在检测…”并禁用重入）。
    @Published var environmentCheckRunning = false
    /// 管理页手动收集媒体地图时为 true，避免连点重入。
    @Published var mediaMapCollecting = false
    /// 给 SetupEnvironmentCheck（另一文件）弹窗用；本文件的 window 是 private。
    var hostWindow: NSWindow? { window }
    /// 首次从管理窗口确认进入主界面成功后的回调（每次进程只调一次）。main.swift 用它补做
    /// 正式通道里要等主窗口可见才合适的录屏/NAS 启动提示；`--home` 等显式入口不会走这里。
    var onMainEntered: (@MainActor () -> Void)?
    private var notifiedMainEntered = false
    /// 1.5.0.33：是否已在**本 build** 成功确认过「进入主界面」。每个版本号第一次正常启动都没有本
    /// build 的标记 → 先显示管理窗口；确认进入后写 `main.entered.<build token>`，同版本之后直接进主界面。
    var hasEnteredMain: Bool {
        ManagementEntryPolicy.hasEnteredMain(preferences, build: ManagementEntryPolicy.currentBuildToken())
    }
    private var currentBuildToken: String { ManagementEntryPolicy.currentBuildToken() }
    private var managementExitRequested = false
    private var applicationTerminationObserved = false
    func overview() { page = .overview; navigationError = ""; show() }
    func enterCinema() {
        guard !navigating, let goToCinemaHome else { return }; navigating = true; navigationError = ""
        // 管理窗口先退出前台：否则影院窗口永远不是 key，「已回首页」只会是路由发布而不可交互。
        // 若回执未达 homeReady，再显示管理窗口并写明原因（不关闭任何用户弹窗/sheet）。
        let hidden = window?.isVisible == true && window?.attachedSheet == nil
        if hidden { window?.orderOut(nil) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.navigating = false }
            let receipt = await goToCinemaHome(HomeReturnTiming())
            if receipt.homeReady {
                // 1.5.0：只有点确认 + 回执 homeReady 才算「进入过主界面」，写持久化标记；
                // 同时置旧 marker，下次正常启动沿用老行为（主窗口显示，不再弹首次管理）。
                self.recordMainEntered()
                self.close()
                if !self.notifiedMainEntered {
                    self.notifiedMainEntered = true
                    self.onMainEntered?()
                }
                return
            }
            if hidden { self.show() }
            self.navigationError = receipt.userMessage ?? "返回待完成，请稍后重试。"
        }
    }
    /// 左侧「进入主界面」入口：先弹确认框；取消不进入，确认后走既有 `enterCinema()` 回执逻辑。
    func requestEnterCinema() {
        guard !navigating, goToCinemaHome != nil else { return }
        navigationError = ""
        showingEnterConfirmation = true
    }
    func cancelEnterCinema() { showingEnterConfirmation = false }
    /// 管理页手动收集 NAS + 本地目录地图；进度由 MediaMapCenter.collectProgress 驱动。
    func collectMediaMap() {
        guard !mediaMapCollecting, !MediaMapCenter.shared.collectProgress.running else { return }
        mediaMapCollecting = true
        Task { @MainActor [weak self] in
            await MediaMapCenter.shared.collectManually()
            self?.mediaMapCollecting = false
        }
    }
    /// 确认弹窗的「进入主界面」：弹窗收起是异步的，等 sheet/modal 真正结束再走回家回执；
    /// 否则 HomeReturnGate 会把残留弹窗当成 .sheet/.modal 直接拒绝。
    func confirmEnterCinema() {
        showingEnterConfirmation = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = ContinuousClock.now + .seconds(1.5)
            while (self.window?.attachedSheet != nil || NSApp.modalWindow != nil), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }
            self.enterCinema()
        }
    }
    /// 成功进入主界面：记住已进入（本 build），并置旧 `management.fronted` 兼容标记。
    private func recordMainEntered() {
        ManagementEntryPolicy.markMainEntered(preferences, build: currentBuildToken)
    }
    private var window: NSWindow?
    init(modules:CinemaModuleManagement,nas:CinemaNASHome,
         localFiles: CinemaLocalFileManagement? = nil,
         downloads: CinemaDownloadManagement? = nil,
         remote: CinemaRemoteService? = nil,
         remoteCard: RemotePairingCardModel? = nil) {
        self.modules=modules; self.nas=nas; self.localFiles=localFiles; self.downloads=downloads; self.remote=remote
        self.remoteCard = remoteCard ?? remote.map { RemotePairingCardModel(service: $0) }
        super.init(); page=Page(rawValue:preferences.string(forKey:"page") ?? "") ?? .overview
        // 记录系统发起的退出（Cmd+Q / NSApp.terminate），避免 windowWillClose 里二次触发退出。
        NotificationCenter.default.addObserver(self, selector: #selector(applicationWillTerminate(_:)),
                                               name: NSApplication.willTerminateNotification, object: nil)
    }
    @objc private func applicationWillTerminate(_ notification: Notification) {
        applicationTerminationObserved = true
    }
    func showRemote() { page = .remote; show() }
    /// 关掉管理窗口，在放映厅画出连接手机页。影院还没接上时才留在管理页。
    func presentPhonePage() {
        guard let openCinemaPhone else { showRemote(); return }
        openCinemaPhone()
        close()
    }
    func firstPresentation() { guard !preferences.bool(forKey:marker) else { return }; preferences.set(true,forKey:marker); show() }
    func show() {
        if page == .modules { modules.panel.reload() }
        if window == nil {
            // 1.5.0：用户反馈管理页偏高——默认高度 760→700（约 −8%），并在 show() 里把高度压到可用
            // 屏幕高度的 90%（约小 10%）；最小高度 640→600。内容区可滚动，仍可手动拉大。
            let w = NSWindow(contentRect:NSRect(x:0,y:0,width:1180,height:700),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
            w.isReleasedWhenClosed=false; w.delegate=self; w.title="MacTheater · 管理"; w.minSize=NSSize(width:960,height:600)
            w.contentView=NSHostingView(rootView:ManagementView(host:self, background:background)); w.center(); w.setFrameAutosaveName("MacTheater.V1.Management"); window=w
        }
        guard let w=window else { return }; if let frame=(w.screen ?? NSScreen.main)?.visibleFrame {
            var r=w.frame
            // 1.5.0：高度压到当前屏幕可用高度的 90%（“稍微小 10%”），并限制在屏幕内；宽度只做 clamp。
            let compressed = max(w.minSize.height, min(frame.height * 0.9, r.height))
            r.size.width=min(frame.width,r.width); r.size.height=min(frame.height,compressed)
            r.origin.x=min(max(frame.minX,r.minX),frame.maxX-r.width)
            r.origin.y=min(max(frame.minY, frame.minY + (frame.height - r.height)/2), frame.maxY-r.height)
            w.setFrame(r,display:true)
        }; if w.isMiniaturized { w.deminiaturize(nil) }; w.makeKeyAndOrderFront(nil); NSApp.activate()
    }
    func windowWillClose(_ notification: Notification) {
        modules.panel.cancel(); ai?.leave()
        // 1.5.0：未进入主界面就关掉管理窗口（「稍后配置」/ 红叉）时，影院窗口仍隐藏；
        // 不能留下无窗口的后台进程。仅当「尚未进入 + 没有其它可见窗口」才退出；
        // 已进入主界面后关闭管理窗口（主窗口可见）不受影响。
        guard !managementExitRequested, !applicationTerminationObserved, !hasEnteredMain else { return }
        managementExitRequested = true
        Task { @MainActor [weak self] in
            guard let self, !self.applicationTerminationObserved else { return }
            // 本次窗口关闭完成后再数可见窗口（window 自身已不在可见列表）。
            let otherVisible = NSApp.windows.contains { $0.isVisible && !$0.isMiniaturized }
            guard ManagementEntryPolicy.shouldTerminateAfterManagementClose(
                hasEnteredMain: self.hasEnteredMain, hasOtherVisibleWindow: otherVisible) else {
                self.managementExitRequested = false
                return
            }
            NSApp.terminate(nil)
        }
    }
    private(set) var padFocusSince: TimeInterval?
    func windowDidResignKey(_ notification: Notification) { padFocusSince = nil }
    func windowDidBecomeKey(_ notification: Notification) {
        // 1.5.0：未确认进入主界面之前不启用焦点锁定（不隐藏 Dock/菜单栏），管理窗口是普通窗口。
        if hasEnteredMain { NSApp.presentationOptions = [.hideDock, .hideMenuBar] }
        padFocusSince = ProcessInfo.processInfo.systemUptime
    }
    func handlePad(_ key: NASLoginPanel.PadKey) {
        guard let window, NSApp.isActive, window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        switch key {
        case .previous, .left: window.selectPreviousKeyView(nil)
        case .next, .right: window.selectNextKeyView(nil)
        case .confirm: if let button=window.firstResponder as? NSButton { button.performClick(nil) } else if let view = window.firstResponder as? NSView { _ = view.accessibilityPerformPress() }
        case .back: if page == .overview { close() } else { overview() }
        }
    }
    func exportAudit() {
        guard let window else { return }; let picker = NSSavePanel(); picker.nameFieldStringValue = "MacTheater-V1-diagnostics.txt"
        // Export categories/counts only: never include content, paths, credentials, URLs or page text.
        let counts = Dictionary(grouping:alerts?.history ?? [],by: { $0.decision }).mapValues(\.count)
        let report = (["MacTheater " + cinemaVersion + " · 本次告警统计"] + counts.keys.sorted().map { "\($0)：\(counts[$0] ?? 0)" }).joined(separator:"\n")
        picker.beginSheetModal(for:window) { result in guard result == .OK, let url=picker.url else { return }; do { try report.write(to:url, atomically:true, encoding:.utf8) } catch { self.directoryError="导出失败："+error.localizedDescription } }
    }
    func switchPage(_ amount:Int) {
        let pages = Page.allCases
        guard let i = pages.firstIndex(of:page) else { return }; page = pages[min(max(0,i+amount),pages.count-1)]
    }
    func close() { window?.performClose(nil) }
    func open(_ url:URL) { page = .modules; show(); modules.panel.cancel(); modules.panel.perform { try await self.modules.open(url) } }
    func choosePackage() {
        guard let window, window.attachedSheet == nil else { return }; let picker=NSOpenPanel(); picker.canChooseDirectories=false; picker.canChooseFiles=true; picker.allowsMultipleSelection=false
        if let type=UTType(filenameExtension:"mtmod") { picker.allowedContentTypes=[type] }; picker.prompt="预览模块"; picker.message="仅预览授权目录中的 .mtmod，不会自动信任或安装。"
        picker.beginSheetModal(for:window) { result in guard result == .OK, let url=picker.url else { return }; self.open(url) }
    }
    func chooseDirectory() {
        guard let window, window.attachedSheet == nil else { return }; let picker=NSOpenPanel(); picker.canChooseFiles=false; picker.canChooseDirectories=true; picker.allowsMultipleSelection=false; picker.prompt="授权只读扫描"; picker.message="只扫描所选本地目录中的 .mtmod 包，不自动安装。"
        picker.beginSheetModal(for:window) { response in guard response == .OK, let url=picker.url else { return }; self.directoryOperation { try await self.modules.library.authorizeDirectory(url) } }
    }
    func directoryOperation(_ work:@escaping @MainActor () async throws -> Void = {}) { Task { do { try await work(); directoryList=try await modules.library.authorizedDirectories(); directoryError=""; modules.panel.reload() } catch { directoryError="目录操作失败："+error.localizedDescription } } }
}
private struct HostedNAS: NSViewRepresentable {
    let home:CinemaNASHome
    func makeNSView(context:Context)->NSView { home.makeManagementView() }
    func updateNSView(_ nsView:NSView,context:Context) {}
}
@MainActor private struct MediaMapCollectCard: View {
    @ObservedObject var host: CinemaManagementWindow
    @ObservedObject var maps: MediaMapCenter
    var body: some View {
        let progress = maps.collectProgress
        GroupBox("媒体地图") {
            VStack(alignment: .leading, spacing: 8) {
                Text("收集 NAS 与已授权本地目录的文件路径。存储预算 2 GB。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button(progress.running || host.mediaMapCollecting ? "正在收集…" : "收集地图") {
                        host.collectMediaMap()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(progress.running || host.mediaMapCollecting)
                    Text(statusLine(progress))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if progress.running || progress.finished {
                    ProgressView(value: min(1, max(0, progress.fraction)))
                        .progressViewStyle(.linear)
                    Text(progress.running
                         ? (progress.message.isEmpty ? "正在收集地图…" : progress.message)
                         : progress.message)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { maps.refreshIdleStatus() }
    }

    private func statusLine(_ progress: MediaMapCollectProgress) -> String {
        let budget = ByteCountFormatter.string(fromByteCount: Int64(MediaMapStore.storageBudgetBytes), countStyle: .binary)
        let used = ByteCountFormatter.string(fromByteCount: Int64(progress.fileBytes), countStyle: .file)
        if progress.entries > 0 {
            return "当前 \(progress.entries) 条 · 占用 \(used) / \(budget)"
        }
        if progress.fileBytes > 0 {
            return "当前占用 \(used) / \(budget)"
        }
        return "预算 \(budget)"
    }
}

@MainActor private struct ManagementView: View {
    @ObservedObject var host:CinemaManagementWindow
    @ObservedObject var background: BackgroundRunController
    @ObservedObject var maps = MediaMapCenter.shared
    var body: some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:10) { Text("MacTheater").font(.title.bold()); Text(cinemaVersion + " · 管理").foregroundStyle(.secondary); Divider()
                ForEach(CinemaManagementWindow.Page.allCases,id:\.self) { item in Button { host.page=item } label: { Text(item.rawValue).frame(maxWidth:.infinity,alignment:.leading).padding(6) }.buttonStyle(.bordered).tint(item == host.page ? .accentColor : nil) }
                Spacer(); Divider()
                // 1.5.0：左侧栏显眼的「进入主界面」入口（先确认；取消不进入，确认后走 enterCinema 回执）。
                Button(action: host.requestEnterCinema) { Label(ManagementEntryPolicy.enterMainButtonTitle, systemImage:"play.rectangle.fill").font(.headline).frame(maxWidth:.infinity).padding(.vertical,6) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(host.navigating || host.goToCinemaHome == nil)
                    .accessibilityHint(ManagementEntryPolicy.enterMainConfirmationMessage)
                Text("建议先完成全部需要键盘鼠标设置的项目").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if host.page == .overview { Button("稍后配置",action:host.close).keyboardShortcut(.cancelAction) }
            }.padding().frame(width:205).background(.bar).onMoveCommand { direction in
                switch direction { case .up: host.switchPage(-1); case .down: host.switchPage(1); default: break }
            }
            Divider()
            VStack(alignment:.leading,spacing:12) {
                if host.page != .overview {
                    HStack { Button("返回管理主窗口",action:host.overview).keyboardShortcut(.cancelAction); Spacer() }
                }
                if !host.navigationError.isEmpty { Text(host.navigationError).foregroundStyle(.secondary) }
                Text(host.page.rawValue).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                switch host.page {
                case .overview:
                    ScrollView {
                        VStack(alignment:.leading,spacing:10) {
                            // 1.5.0：进入主界面前先「测试设置环境」——逐项试屏幕录制、HTTPS 证书、
                            // 手机遥控服务、NAS 三级文件夹、本地网络、本地文件授权，并弹窗列出缺什么。
                            GroupBox("设置环境自检") {
                                HStack(spacing: 10) {
                                    Button(host.environmentCheckRunning ? "正在检测…" : "测试设置环境") { host.runSetupEnvironmentCheck() }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(host.environmentCheckRunning)
                                    Text(host.environmentCheckRunning
                                         ? "正在检查，完成后会弹出结果窗口…"
                                         : "点一下就会逐项检查，然后弹出窗口告诉你还缺什么。自动证书不使用钥匙串。")
                                        .font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            MediaMapCollectCard(host: host, maps: maps)
                            BackgroundRunCard(controller:background)
                            if DevelopmentChannel.enabled {
                                Text("开发版使用独立数据目录（MacTheater-Development）与独立后台标签；NAS、电源逻辑、常驻后台等与正式版一样可完整联动测试，不覆盖正式版数据、不接管正式 478xx 服务。")
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                            }
                            ScreenRecordingCard()
                            if let card = host.remoteCard { RemoteOverviewCard(card: card, open: { host.presentPhonePage() }) }
                            else { RemoteOverviewUnavailableCard(open: { host.presentPhonePage() }) }
                            Text("MacTheater " + cinemaVersion); Text("运行模式：请在电源逻辑页核验实际状态"); Text("NAS："+host.nas.accountDescription); Text("本地文件："+(host.localFiles?.summary ?? "未装配")); Text("BT 下载："+(host.downloads?.summary ?? "未装配")); Text("显示："+(NSScreen.main?.localizedName ?? "未知")); ModuleSummary(model:host.modules.panel); Text("可稍后完成电源、NAS 与本地文件授权；影院首页与快捷菜单始终保留管理入口。")
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }
                case .power: PowerManagementView()
                case .organizer:
                    if let organizer = host.organizer { OrganizerView(model: organizer) }
                case .ai:
                    if let ai = host.ai { CinemaAIView(ai: ai) } else { Text("AI 服务未装配。") }
                case .nas:
                    HostedNAS(home:host.nas)
                case .remote:
                    if let remote = host.remote, let card = host.remoteCard {
                        // 1.5.0：整页放进一个 ScrollView，内容再长也能滚到底（之前两段各自滚动，
                        // 上部文字多时把下方内容挤到看不见）。
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                SecureRemoteSetup(service: remote)
                                RemoteManagementCard(card: card)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    else { Text("手机遥控服务初始化失败，请检查白名单存储文件后重启影院。").foregroundStyle(.orange) }
                case .localFiles:
                    if let model = host.localFiles { CinemaLocalFileManagementView(model: model) }
                    else { Text("本地文件授权未装配。") }
                case .modules: Button("选择 .mtmod 文件…",action:host.choosePackage); TextField("搜索名称或包名（回车）", text:$host.searchText).onSubmit { host.modules.query=host.searchText; host.modules.panel.reload() }; MTModulePanelView(host.modules.panel)
                case .directories: Text("本地模块来源（只读）。NAS 子目录请在“网络与 NAS”中单独授权。"); Button("添加本地目录…",action:host.chooseDirectory); if !host.directoryError.isEmpty { Text(host.directoryError) }; ScrollView { ForEach(host.directoryList,id:\.self) { url in HStack { Text(verbatim:url.path); Spacer(); Button("撤销") { host.directoryOperation { try await host.modules.library.revokeDirectory(url) } } } } }.task { host.directoryOperation() }
                case .downloads:
                    if let model = host.downloads { CinemaDownloadManagementView(model: model) }
                    else { Text("BT 下载引擎未装配。") }
                case .diagnostics: Text("MacTheater " + cinemaVersion + " · 构建 " + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "开发版")); Text("最近告警").font(.headline); if let center=host.alerts { AuditView(center:center) }; Button("导出脱敏诊断摘要…",action:host.exportAudit); if let guide = Bundle.main.url(forResource:"ModuleGuide",withExtension:"md") { Button("打开模块开发指南") { NSWorkspace.shared.open(guide) } }; if !host.directoryError.isEmpty { Text(host.directoryError) }
                }
                Spacer(minLength:0)
            }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        }
        // 1.5.0：进入主界面前确认（正文用用户原话；取消不进入；确认后走 enterCinema 回执逻辑）。
        .alert(ManagementEntryPolicy.enterMainConfirmationTitle, isPresented: $host.showingEnterConfirmation) {
            Button(ManagementEntryPolicy.enterMainButtonTitle, action: host.confirmEnterCinema)
            Button(ManagementEntryPolicy.enterMainCancelTitle, role: .cancel, action: host.cancelEnterCinema)
        } message: {
            Text(ManagementEntryPolicy.enterMainConfirmationMessage)
        }
    }
}
private struct ModuleSummary:View { @ObservedObject var model:MTModulePanel; var body:some View { Text("模块："+model.summary) } }
private struct AuditView:View { @ObservedObject var center:T18AlertCenter; var body:some View { ScrollView { VStack(alignment:.leading) { if center.history.isEmpty { Text("本次会话暂无告警。") }; ForEach(center.history.reversed()) { record in HStack { Text(record.alert.code); Text(record.decision); Spacer(); Button(center.isMuted(record.alert) ? "恢复提醒":"本次不再提醒") { center.setMuted(!center.isMuted(record.alert),for:record.alert) } } } } } } }

/// 管理窗口首屏的醒目入口：常驻后台 + 开机启动。关闭时以主色描边和“推荐启用”提示引导开启。
@MainActor private struct BackgroundRunCard: View {
    @ObservedObject var controller: BackgroundRunController
    var body: some View {
        VStack(alignment:.leading, spacing:10) {
            HStack(alignment:.firstTextBaseline, spacing:12) {
                Image(systemName:"bolt.horizontal.circle.fill").font(.system(size:30)).foregroundStyle(.orange)
                Text("常驻后台与开机启动").font(.system(size:28,weight:.bold))
                Text("推荐启用").font(.system(size:16,weight:.bold)).foregroundStyle(.orange)
                    .padding(.horizontal,10).padding(.vertical,4)
                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                Spacer()
            }
            Text(controller.detail).font(.system(size:14)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack(spacing:14) {
                Button(controller.isEnabled ? "关闭常驻后台与开机启动" : "一键开启（推荐）") { controller.toggle() }
                    .controlSize(.large).disabled(controller.busy)
                Text(controller.title + (controller.busy ? " · 正在应用…" : ""))
                    .font(.system(size:13,weight:.semibold))
                    .foregroundStyle(controller.isEnabled ? Color.green : Color.secondary)
                Spacer()
            }
        }
        .padding(18)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(RoundedRectangle(cornerRadius:14).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius:14).stroke(Color.orange.opacity(0.55),lineWidth:2))
        .accessibilityElement(children:.combine)
        .accessibilityLabel("常驻后台与开机启动，推荐启用。当前\(controller.title)。")
    }
}

/// 管理窗口首屏：随时打开系统设置里的屏幕录制。1.4.0 起不再弹系统录屏审批框，只由应用内提示引导。
@MainActor private struct ScreenRecordingCard: View {
    @StateObject private var status = ScreenRecordingStatus()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "video.circle.fill").font(.system(size: 30)).foregroundStyle(.blue)
                Text("屏幕录制").font(.system(size: 28, weight: .bold))
                Text(status.allowed ? "已允许" : "未允许")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(status.allowed ? Color.green : Color.orange)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill((status.allowed ? Color.green : Color.orange).opacity(0.16)))
                Spacer()
            }
            Text(status.allowed
                 ? "手机投射需要这项权限。系统设置里已打开 MacTheater 的屏幕录制。"
                 : "手机投射需要这项权限。系统不会弹出询问框，要点下面的按钮去设置里打开。")
                .font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("打开屏幕录制设置") { ScreenRecordingAccess.openSettings() }
                .controlSize(.large)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.blue.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.blue.opacity(0.45), lineWidth: 2))
        .onAppear { status.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status.refresh()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("屏幕录制，\(status.allowed ? "已允许" : "未允许")。打开屏幕录制设置。")
    }
}
