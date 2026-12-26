// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import Combine
import ContractKit
import CoreKit

/// A single host producer for physical input. An edge pair replaces (never accompanies) its tap event.
public enum CinemaShellInput: Sendable {
    case event(MTInputEvent), menuDown, menuUp, confirmDown, confirmUp, cancelHolds
    case trigger(MTDirection, fallback: MTInputEvent?)
    case stick(x: Double, y: Double), stickMove(MTInputEvent)
    case browserFullscreen, browserKeyboard
}

@MainActor final class CinemaWorkspace: ObservableObject {
    @Published private(set) var quickOpen = false {
        didSet { slice?.setQuickMenuVisible(quickOpen) }
    }
    /// 当前快捷菜单层级：一级 / 场景二级（浏览器或播放）/ 网站与收藏三级。
    @Published private(set) var quickLevel: CinemaQuickLevel = .root
    @Published private(set) var quickSelection: CinemaQuickRow?
    @Published private(set) var quickBusy = false
    @Published private(set) var quickQuitPrompt = false
    @Published private(set) var quitSelected = false
    /// 打开“网站与收藏”时取的浏览器快照；收藏/固定切换后按同一快照接口刷新。
    @Published private(set) var quickSites: MTBrowserSiteSnapshot?
    /// 网站与收藏里最近一次操作的回读反馈（已收藏/已取消…）。
    @Published private(set) var sitesMessage: String?
    private var appCloseRequested = false
    var requestCinemaClose: (() -> Void)?
    var discardQueuedInput: (() -> Void)?
    private func resetQuitInput() { cancelHolds(); discardQueuedInput?() }
    func cancelQuit() {
        guard quickQuitPrompt else { return }; quickQuitPrompt = false; quitSelected = false; resetQuitInput()
    }
    func answerQuit(_ yes: Bool) {
        guard quickQuitPrompt, quickOpen, allowsQuickMenu, !appCloseRequested else { return }
        guard yes else { cancelQuit(); return }
        appCloseRequested = true; cancelQuit(); requestCinemaClose?()
    }
    @Published private(set) var decodePicker: CinemaQuickItem?
    @Published private(set) var decodeOptions: MTVideoDecodeState?
    @Published private(set) var decodeFocus = 0
    @Published private(set) var decodeMessage: String?
    static let motionCommandID = "motion60-toggle"
    var decodeChoices: [String] {
        guard let state = decodeOptions else { return [] }
        if decodePicker == .decoder { return state.decoders }
        return (state.motionInterpolationEnabled == nil ? [] : [Self.motionCommandID]) + state.hardwareModes
    }
    var selectedDecodeID: String? { decodePicker == .decoder ? decodeOptions?.decoder : decodeOptions?.hardware }
    /// 关闭解码器/解码模式子面板，回到打开它的那一级快捷菜单（一级或播放二级）。
    func backFromDecode() {
        quickGeneration = UUID(); quickBusy = false; decodePicker = nil; decodeOptions = nil; decodeMessage = nil
        quickLevel = decodeReturnLevel; decodeReturnLevel = .root
        quickSelection = quickMenuRows.first(where: \.enabled)?.row
    }
    private func openDecode(_ item: CinemaQuickItem) async {
        guard let slice, slice.canChooseDecode, let engine = slice.decode else { return }
        let visit = slice.presented?.id, token = quickGeneration
        decodeReturnLevel = quickLevel
        decodePicker = item; decodeOptions = nil; decodeFocus = 0; decodeMessage = nil; quickBusy = true
        let state = await engine.videoDecodeState()
        guard token == quickGeneration else { return }; quickBusy = false
        guard self.slice === slice, slice.presented?.id == visit, slice.canChooseDecode, let state else { decodeMessage = "当前没有可选的视频解码设置"; return }
        decodeOptions = state; decodeFocus = item == .decodeMode && state.motionInterpolationEnabled != nil ? 0 : (decodeChoices.firstIndex(of: selectedDecodeID ?? "") ?? 0)
        if decodeChoices.isEmpty { decodeMessage = "当前没有可用选项" }
    }
    func applyDecode(_ index: Int) async {
        guard quickOpen, !quickBusy, let item = decodePicker, let state = decodeOptions, decodeChoices.indices.contains(index),
              let slice, slice.canChooseDecode, let engine = slice.decode else { return }
        let visit = slice.presented?.id, token = quickGeneration, value = decodeChoices[index]
        let isMotion = item == .decodeMode && value == Self.motionCommandID
        if !isMotion && state.motionInterpolationEnabled == true { decodeMessage = "请先关闭本片运动补偿，再更换解码配置";return }
        quickBusy = true; decodeFocus = index; decodeMessage = isMotion ? "正在核验滤镜和实际输出帧率…" : nil
        let result: MTVideoDecodeState?
        if isMotion { result = await engine.chooseMotionInterpolation(enabled: state.motionInterpolationEnabled == false, generation:state.generation) }
        else { result = await engine.chooseVideoDecode(decoder: item == .decoder ? value : state.decoder,
            hardware: item == .decodeMode ? value : state.hardware, generation: state.generation) }
        let fresh = result == nil && isMotion ? await engine.videoDecodeState() : nil
        guard token == quickGeneration else { return }; quickBusy = false
        guard self.slice === slice, slice.presented?.id == visit, slice.canChooseDecode else { decodeOptions=nil;return }
        guard let result else {
            decodeOptions = fresh?.generation == state.generation ? fresh : nil
            decodeMessage = isMotion ? (decodeOptions?.motionInterpolationEnabled == false ? "未应用；当前未启用补偿。播放后可重试。" : "未能确认切换，请关闭补偿或退出本片恢复。") : "未能应用，请返回并重新选择"; return
        }
        decodeOptions = result; decodeMessage = isMotion ? (result.motionInterpolationEnabled == true ? "本片运动补偿已开启" : "已关闭补偿，恢复原解码设置") : "已应用所选设置"
    }
    private var quickGeneration = UUID()
    /// 解码器/解码模式子面板关闭后回到的层级。
    private var decodeReturnLevel: CinemaQuickLevel = .root
    private var quickSubscriptions = Set<AnyCancellable>()
    let settings: T18ShellModel
    let volumeHUD: MTSystemVolumeHUD
    let exit: T19ExitFlow
    private weak var session: ShellPageSession?
    var pendingRoot = false
    private var playingSubscription: AnyCancellable?, noticeSubscription: AnyCancellable?
    private var menuIsDown = false, confirmIsDown = false, confirmInExit = false
    private var browserConfirmHandledOnDown = false
    var modules: MTModulePanel?
    var openManagement: (() -> Void)?
    var openManagementOverview: (() -> Void)?
    @Published var modulesOpen = false { didSet { moduleNavFocus = nil } }
    @Published private(set) var moduleNavFocus: Int?
    func moduleBackToManagement() { modules?.cancel(); modulesOpen = false; pageChanged(); openManagementOverview?() }
    @Published var inStandby = false
    /// 影院正在关闭（退出流程已接管）时，回家请求必须明确拒绝而不是当作成功。
    var isClosingForReturn: Bool { appCloseRequested }
    var coversPage: Bool { modulesOpen || quickOpen || settings.page != .none || exit.isPresented }
    private var slice: FilePlayerSlice? { session?.files?.slice }
    var quickPlaybackHint: String {
        let t = settings.t
        let system: String? = settings.systemVolumeBackend.map { _ in
            let level = settings.systemVolumePercent.map { "\(MTVolumeScale.levelIndex(percent: $0))/\(MTVolumeScale.maxLevel)（\($0)%）" } ?? "—"
            return t("系统音量", "System volume") + " " + level
        }
        guard slice?.presented != nil else {
            return (system ?? t("未播放", "Not playing")) + t(" · 影片字幕和播放设置不可用", " · captions and player settings unavailable")
        }
        var parts: [String] = []
        if let system { parts.append(system) }
        if let percent = slice?.volumePercent { parts.append(t("播放器软件音量", "Player software volume") + " \(percent)%") }
        return parts.isEmpty ? t("当前影片", "Current movie") : parts.joined(separator: " · ")
    }
    var guideItems: [(String,String)] {
        // 阅读器打开时隐藏 M13 的底部 guide bar：模块自己的 HUD 已含按键说明，避免两层重叠。
        if session?.files?.slice.imageReader.isOpen == true { return [] }
        let page = pageGuideItems
        return page.isEmpty ? [] : page + [("LB/RB",settings.t("系统音量","System volume"))]
    }
    private var pageGuideItems: [(String,String)] {
        guard let session, session.productionHome else { return [] }
        let confirm = settings.swappedButtons ? "B" : "A", back = settings.swappedButtons ? "A" : "B"
        let t = settings.t
        let choose = ("✥",t("选择","Select")), ok = (confirm,t("确认","Confirm")), previous = (back,t("返回","Back"))
        if exit.isPresented { return exit.page == .working ? [] : [("✥",t("选择","Select")),("A",t("确认","Confirm")),("B",t("返回","Back"))] }
        if settings.alerts.current?.surface == .overlay || session.homeNotice != nil { return [ok,previous] }
        if modulesOpen { return [choose,ok,previous] }
        if quickQuitPrompt { return [("↔",t("选择","Select")),ok,(back,t("取消","Cancel"))] }
        if quickOpen { return [choose,ok,(back,decodePicker == nil && settings.displayPicker.origin == nil ? t("关闭","Close") : t("返回","Back"))] }
        if settings.page == .wizard && settings.step == 0 && !settings.canCancelWizard { return [choose,ok] }
        if settings.page != .none { return [choose,ok,previous] }
        if let slice {
            if slice.scrubMs != nil && slice.canScrub { return [("↔",t("调整 10 秒","Adjust 10 s")),(confirm,t("跳转","Seek")),(back,t("取消","Cancel"))] }
            if slice.presented != nil { return !slice.controlsVisible || slice.isLeaving ? [] : [choose,ok,(back,t("退出播放","Leave player"))] }
            return [ (choose.0,t("选择文件","Select file")),("LT/RT",t("上一页 / 下一页","Page up/down")),
                     (confirm,slice.browser.loadFailed ? t("重试","Retry") : t("打开","Open")),previous,
                     (t("菜单键","Menu"),t("快捷设置","Quick settings"))]
        }
        if session.browser != nil {
            // 网页视频全屏时隐藏 M13 的底部按键导航条：全屏画面只留视频与播放器自己的控件。
            if session.browserVideoFullscreen { return [] }
            return [("✥",t("摇杆移光标 / 方向键跳焦点","Stick cursor / D-pad focus")),
                    ("LT/RT",t("上/下翻页","Page up/down")),
                    ("R3",t("视频全屏","Video fullscreen")),
                    (confirm,t("点击","Click")),previous,(t("菜单键","Menu"),t("快捷设置","Quick settings"))]
        }
        if session.history != nil { return [choose,(confirm,t("打开所在文件夹","Open folder")),previous] }
        if session.serverRoot != nil { return [choose,(confirm,t("打开共享","Open share")),previous] }
        let settingsHint = ("↑",t("顶栏 · 语音/设置","Top bar · voice/settings"))
        let open = (confirm,t("进入","Open"))
        let menu = (t("菜单键","Menu"),t("快捷设置","Quick settings"))
        return session.homePageCount > 1 ? [choose,open,settingsHint,("LT/RT",t("翻页","Switch page")),menu] : [choose,open,settingsHint,menu]
    }
    var quickSubtitleHint: String? { slice?.subtitleNotice }
    var allowsQuickMenu: Bool {
        !modulesOpen && session != nil && settings.page == .none && !exit.isPresented && session?.homeNotice == nil && settings.alerts.current?.surface != .overlay
    }
    var sessionIsHome: Bool { session?.showingHome == true }
    var quickInBrowser: Bool { session?.browser != nil }
    /// 一级最上面的场景入口卡片：浏览器优先，其次是正在播放的影片；两者都没有时整张卡片隐藏。
    /// 后续功能卡片按同样结构加进这个数组即可，一级会自动出现，进入后就是该功能的二级菜单。
    var quickSceneCards: [CinemaQuickSceneCard] {
        if session?.browser != nil {
            return [.init(id: "browser", level: .browser, title: settings.t("浏览器功能…", "Browser features…"),
                          detail: settings.t("上一页、刷新、起始页与网站收藏", "History, reload, start page and sites"),
                          icon: "globe")]
        }
        if slice?.presented != nil {
            return [.init(id: "player", level: .player, title: settings.t("播放器功能…", "Player features…"),
                          detail: settings.t("影片字幕与视频解码", "Captions and video decoding"),
                          icon: "play.rectangle")]
        }
        return []
    }
    func quickEnabled(_ item: CinemaQuickItem) -> Bool {
        switch item {
        case .management: return openManagement != nil
        case .modules: return modules != nil
        case .address: return session?.browser != nil
        case .webBack: return session?.browser?.canGoBack() == true
        case .webBackLock: return session?.browser != nil
        case .webForward: return session?.browser?.canGoForward() == true
        case .webKeyboard: return session?.browser?.canSummonKeyboard() == true
        case .webReload, .webStart, .webClose, .webSites, .reading: return session?.browser != nil
        case .decoder, .decodeMode: return slice?.canChooseDecode == true
        case .subtitle: return slice?.canCycleEmbeddedSubtitle == true
        case .display: return settings.displayBackend != nil
        case .nas: return session?.openNAS != nil && session?.files == nil && session?.browser == nil
        case .quit: return requestCinemaClose != nil
        // 只按“当前是否在子路由”判断：quickOpen 时 coversPage 为真，不能用 showingHome，
        // 否则在首页打开菜单会把“退回主菜单”错误地点亮。
        case .home: return session != nil && (session?.browser != nil || session?.files != nil || session?.serverRoot != nil || session?.history != nil)
        case .siteFavorite, .sitePinned: return quickSites?.current != nil
        case .audio, .output, .dismiss, .back: return true
        }
    }
    var quickMenuTitle: String {
        switch quickLevel {
        case .root: settings.t("快捷菜单", "Quick menu")
        case .browser: settings.t("浏览器功能", "Browser features")
        case .player: settings.t("播放器功能", "Player features")
        case .sites: settings.t("网站与收藏", "Sites & favorites")
        }
    }
    var quickMenuNotes: [String] {
        return switch quickLevel {
        case .root: [quickPlaybackHint] + (quickSubtitleHint.map { [$0] } ?? [])
        case .browser:
            session?.browser?.isBackButtonDisabled() == true
                ? [settings.t("B 键后退已禁用：不会再后退网页或退出浏览器；重新打开浏览器或再次选择该行后恢复。",
                              "B-back is off: it will not navigate back or exit the browser. Reopen the browser or choose this row again to restore.")]
                : [String]()
        case .player: [quickPlaybackHint]
        case .sites:
            if let snapshot = quickSites, snapshot.current == nil && snapshot.favorites.isEmpty && snapshot.pinned.isEmpty {
                [settings.t("当前没有网页，也还没有收藏或固定的网站。", "No page open and no saved sites yet.")]
            } else if quickSites?.current == nil {
                [settings.t("当前没有打开的网页；可以打开或移除下面收藏的网站。", "No page open; open or remove saved sites below.")]
            } else { [String]() }
        }
    }
    var quickMenuRows: [CinemaQuickMenuRow] {
        switch quickLevel {
        case .root:
            return (quickInBrowser ? [quickRow(for:.address)] : []) + quickSceneCards.map { card in
                CinemaQuickMenuRow(row: .scene(card.id), title: card.title, detail: card.detail, icon: card.icon, enabled: true)
            } + CinemaQuickItem.rootMenu.map(quickRow(for:))
        case .browser: return CinemaQuickItem.browserMenu.map(quickRow(for:))
        case .player: return CinemaQuickItem.playerMenu.map(quickRow(for:))
        case .sites: return quickSitesRows()
        }
    }
    private func quickRow(for item: CinemaQuickItem) -> CinemaQuickMenuRow {
        if item == .webBackLock {
            // 会话内临时开关：行标题反映当前状态，禁用后显示“恢复”，不写配置。
            let disabled = session?.browser?.isBackButtonDisabled() == true
            let title = disabled
                ? settings.t("恢复 B 键后退（当前已禁用）", "Re-enable B back (currently off)")
                : settings.t("禁用 B 键后退（重开浏览器后恢复）", "Disable B back (resets when browser reopens)")
            return CinemaQuickMenuRow(row: .item(item), title: title, detail: nil,
                                      icon: disabled ? "lock.fill" : "lock.open", enabled: quickEnabled(item))
        }
        return CinemaQuickMenuRow(row: .item(item), title: item.title, detail: nil, icon: item.icon, enabled: quickEnabled(item))
    }
    private func quickSitesRows() -> [CinemaQuickMenuRow] {
        guard let snapshot = quickSites, session?.browser != nil else { return [quickRow(for: .back)] }
        var rows: [CinemaQuickMenuRow] = []
        if let current = snapshot.current {
            let title = current.title.trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append(.init(row: .item(.siteFavorite),
                              title: snapshot.isFavorite ? settings.t("取消收藏当前网页", "Unfavorite current page") : settings.t("收藏当前网页", "Favorite current page"),
                              detail: title.isEmpty ? current.url.absoluteString : title, icon: "star", enabled: true))
            rows.append(.init(row: .item(.sitePinned),
                              title: snapshot.isPinned ? settings.t("从影院首页取消固定", "Unpin from cinema home") : settings.t("固定到影院首页", "Pin to cinema home"),
                              detail: nil, icon: "house", enabled: true))
        }
        for link in snapshot.favorites {
            let name = quickLinkTitle(link)
            rows.append(.init(row: .favorite(link), title: name + " · " + quickLinkHost(link.url), detail: nil, icon: "star.fill", enabled: true))
            rows.append(.init(row: .removeFavorite(link), title: settings.t("移除收藏：", "Remove favorite: ") + name, detail: nil, icon: "trash", enabled: true))
        }
        for link in snapshot.pinned {
            let name = quickLinkTitle(link)
            rows.append(.init(row: .pinned(link), title: name + " · " + quickLinkHost(link.url), detail: nil, icon: "house.fill", enabled: true))
            rows.append(.init(row: .removePinned(link), title: settings.t("取消首页固定：", "Unpin from home: ") + name, detail: nil, icon: "pin.slash", enabled: true))
        }
        rows.append(.init(row: .item(.back), title: settings.t("返回浏览器功能", "Back to browser features"), detail: nil, icon: "arrow.uturn.backward", enabled: true))
        return rows
    }
    private func quickLinkTitle(_ link: MTBrowserLink) -> String {
        let title = link.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? (link.url.host ?? link.url.absoluteString) : title
    }
    private func quickLinkHost(_ url: URL) -> String { url.host ?? url.absoluteString }
    private func quickRowEnabled(_ row: CinemaQuickRow) -> Bool { quickMenuRows.first { $0.row == row }?.enabled ?? false }
    private func refreshQuickSites() { quickSites = session?.browser?.sites() ?? .empty }
    /// 一级场景卡片进入二级菜单：浏览器和播放各自一套操作。
    private func enterQuickScene(_ card: CinemaQuickSceneCard) {
        guard card.level == .browser || card.level == .player else { return }
        guard card.level == .browser ? session?.browser != nil : slice?.presented != nil else { return }
        quickLevel = card.level
        quickSelection = quickMenuRows.first(where: \.enabled)?.row
    }
    /// 收藏/固定的移除直接写 CoreKit 的网站收藏存储，再按浏览器的网站快照接口刷新；
    /// 与首页固定卡片共用同一份数据，不经 M08 的独立网站面板。
    private func removeQuickSite(_ link: MTBrowserLink, pinned: Bool) {
        let index = quickMenuRows.firstIndex { $0.row == (pinned ? .removePinned(link) : .removeFavorite(link)) } ?? 0
        guard let links = session?.webLinks else { return }
        do {
            if pinned { try links.setPinned(false, url: link.url, title: link.title) }
            else { try links.setFavorite(false, url: link.url, title: link.title) }
            refreshQuickSites()
            sitesMessage = (pinned ? settings.t("已取消首页固定：", "Unpinned: ") : settings.t("已移除收藏：", "Removed: ")) + quickLinkTitle(link)
        } catch {
            sitesMessage = settings.t("未能保存更改，请重试。", "Could not save the change. Try again.")
        }
        reselectQuick(around: index)
    }
    private func reselectQuick(around index: Int) {
        let enabled = quickMenuRows.enumerated().filter { $0.element.enabled }.map(\.offset)
        guard !enabled.isEmpty else { quickSelection = nil; return }
        quickSelection = quickMenuRows[enabled.min { abs($0 - index) < abs($1 - index) } ?? enabled[0]].row
    }
    @discardableResult func toggleQuickMenu() -> Bool {
        // 阅读器自己的监听不经过 session.handle；Cmd+J 等绕过入口不能再把快捷菜单叠到阅读器上，
        // 否则菜单无法用手柄操作且按键会作用到看不见的阅读器。
        if slice?.imageReader.isOpen == true { return false }
        guard allowsQuickMenu, !appCloseRequested else { return false }
        if settings.displayPicker.origin == .quick { settings.displayPicker.back(); return true }
        if quickQuitPrompt { cancelQuit(); return true }
        if decodePicker != nil { backFromDecode(); return true }
        if quickOpen { dismissQuick() } else {
            quickLevel = .root; quickSites = nil; sitesMessage = nil
            settings.refreshSystemVolume()
            quickGeneration = UUID(); quickOpen = true
            quickSelection = quickMenuRows.first(where: \.enabled)?.row
            pageChanged()
        }
        return true
    }
    private func dismissQuick() {
        if settings.displayPicker.origin == .quick { settings.displayPicker.close() }
        backFromDecode()
        quickGeneration = UUID(); quickBusy = false; quickOpen = false
        quickLevel = .root; quickSites = nil; sitesMessage = nil; quickSelection = nil
        pageChanged()
    }
    /// 返回键逐级回退：网站与收藏→浏览器二级→一级→关闭；菜单键按同一顺序。
    func quickBack() {
        switch quickLevel {
        case .sites:
            quickLevel = .browser; quickSites = nil; sitesMessage = nil
            quickSelection = .item(.webSites)
            if !quickMenuRows.contains(where: { $0.row == .item(.webSites) }) { reselectQuick(around: 0) }
        case .browser, .player:
            quickLevel = .root
            quickSelection = quickMenuRows.first(where: \.enabled)?.row
        case .root:
            dismissQuick()
        }
    }
    private func moveQuick(_ delta: Int) {
        let rows = quickMenuRows.filter(\.enabled).map(\.row)
        guard !rows.isEmpty else { return }
        quickSelection = rows[min(rows.count-1, max(0,(quickSelection.flatMap { rows.firstIndex(of: $0) } ?? 0)+delta))]
    }
    /// 菜单行确认：场景卡片进二级，普通项走既有动作，收藏/固定条目打开或移除。
    func selectQuickRow(_ row: CinemaQuickRow) async {
        guard quickOpen, !quickQuitPrompt, !appCloseRequested, allowsQuickMenu, decodePicker == nil,
              settings.displayPicker.origin == nil, !quickBusy, quickRowEnabled(row) else { return }
        switch row {
        case .scene(let id):
            guard let card = quickSceneCards.first(where: { $0.id == id }) else { return }
            quickSelection = row
            enterQuickScene(card)
        case .item(let item): quickSelection = row; await chooseQuick(item)
        case .favorite(let link), .pinned(let link):
            let browser = session?.browser
            dismissQuick()
            browser?.openLink(link.url)
        case .removeFavorite(let link): removeQuickSite(link, pinned: false)
        case .removePinned(let link): removeQuickSite(link, pinned: true)
        }
    }
    func chooseQuick(_ item: CinemaQuickItem) async {
        guard quickOpen, !quickQuitPrompt, !appCloseRequested, allowsQuickMenu, decodePicker == nil,
              settings.displayPicker.origin == nil, quickEnabled(item), !quickBusy else { return }
        quickSelection = .item(item)
        switch item {
        case .management: dismissQuick(); openManagement?()
        case .modules: dismissQuick(); modulesOpen = true; modules?.reload(); pageChanged()
        case .address: let browser = session?.browser; dismissQuick(); await browser?.command(.openAddress)
        case .decoder, .decodeMode: await openDecode(item)
        case .subtitle:
            guard let slice else { return }; let token = quickGeneration; quickBusy = true
            defer { if token == quickGeneration { quickBusy = false } }
            await slice.cycleEmbeddedSubtitle(revealControls:false)
        case .display: settings.displayPicker.open(.quick,language:settings.language)
        case .output: settings.openAudioOutputPicker(); dismissQuick()
        case .audio: settings.openAudioSettings(); dismissQuick()
        case .nas: dismissQuick(); if session?.canConfigureNAS == true { session?.openNAS?() }
        case .home:
            dismissQuick()
            if let receipt = await session?.returnHome() { noteReturnBlocked(receipt) }
        case .quit: quitSelected = false; quickQuitPrompt = true; resetQuitInput()
        case .dismiss: dismissQuick()
        case .back: quickBack()
        case .reading: let browser = session?.browser; dismissQuick(); _ = await browser?.handle(.openSettings)
        case .webBackLock:
            guard let browser = session?.browser else { return }
            await browser.command(.toggleBackButton)
            // Keep the menu open: the row title and the note above it reflect the new state,
            // and focus stays on this row so a second press restores B immediately.
            guard quickOpen, allowsQuickMenu, !quickQuitPrompt else { return }
            objectWillChange.send()
            pageChanged()
        case .webBack, .webReload, .webForward, .webKeyboard, .webStart, .webClose:
            let command: MTBrowserCommand = switch item {
            case .webBack: .back; case .webReload: .reload; case .webForward: .forward
            case .webKeyboard: .summonKeyboard; case .webStart: .startPage
            default: .closePage
            }
            let browser = session?.browser; dismissQuick(); await browser?.command(command)
        case .webSites:
            guard session?.browser != nil else { return }
            quickSites = session?.browser?.sites() ?? .empty
            sitesMessage = nil
            quickLevel = .sites
            quickSelection = quickMenuRows.first(where: \.enabled)?.row
        case .siteFavorite, .sitePinned:
            guard let browser = session?.browser,
                  let before = quickSites, let current = before.current else { return }
            let pinned = item == .sitePinned
            let previous = pinned ? before.isPinned : before.isFavorite
            let fresh = browser.sites()
            guard fresh.current?.url == current.url, (pinned ? fresh.isPinned : fresh.isFavorite) == previous else {
                quickSites = fresh
                sitesMessage = settings.t("当前网页或收藏状态已变化，请重新选择。", "The page or saved status has changed. Choose again.")
                reselectQuick(around: 0)
                return
            }
            let expected = !previous
            if pinned { browser.togglePinned() } else { browser.toggleFavorite() }
            refreshQuickSites()
            // The store only publishes after a successful commit. Report what the
            // refreshed lists contain, not the requested state or a new page's flags.
            let links = pinned ? quickSites?.pinned : quickSites?.favorites
            let saved = links.map { $0.contains { $0.url == current.url } == expected } == true
            if !saved {
                sitesMessage = settings.t("未能保存更改，请重试。", "Could not save the change. Try again.")
            } else if pinned {
                sitesMessage = expected ? settings.t("已固定到影院首页", "Pinned to cinema home") : settings.t("已取消首页固定", "Unpinned from cinema home")
            } else {
                sitesMessage = expected ? settings.t("已收藏当前网页", "Favorited current page") : settings.t("已取消收藏当前网页", "Removed current page from favorites")
            }
            quickSelection = .item(item)
        }
    }
    init(settings: T18ShellModel, exit: T19ExitFlow, volumeHUD: MTSystemVolumeHUD? = nil) {
        self.settings = settings; self.exit = exit; self.volumeHUD = volumeHUD ?? MTSystemVolumeHUD()
    }
    var onPlaybackActive: ((Bool) -> Void)?
    func attach(to session: ShellPageSession) {
        session.$files.map { page -> AnyPublisher<Bool,Never> in
            guard let page else { return Just(false).eraseToAnyPublisher() }
            return page.slice.playback.$phase.map { $0 == .playing || $0 == .buffering }.eraseToAnyPublisher()
        }.switchToLatest().combineLatest(session.$browserMediaPlaying).map { $0 || $1 }.removeDuplicates().sink { [weak self] in self?.onPlaybackActive?($0) }.store(in:&quickSubscriptions)
        self.session = session
        playingSubscription = session.$files.map { page -> AnyPublisher<Bool, Never> in
            guard let slice = page?.slice else { return Just(false).eraseToAnyPublisher() }
            return slice.$presented.map { $0 != nil }.eraseToAnyPublisher()
        }.switchToLatest().combineLatest(session.$browser).map { $0 || $1 != nil }.removeDuplicates().sink { [weak settings] in settings?.playbackChanged($0) }
        noticeSubscription = session.$files.map { page -> AnyPublisher<String?, Never> in
            guard let slice = page?.slice else { return Just(nil).eraseToAnyPublisher() }
            return slice.playback.$notice.eraseToAnyPublisher()
        }.switchToLatest().compactMap { $0 }.sink { [weak session, weak settings] message in
            let alert = MTAlert(id: UUID().uuidString, severity: .warn, code: "ui.player.notice", title: message,
                                detail: "", surface: .toast, dedupeKey: "ui.player.notice:" + message, ttlSec: 5)
            settings?.present(alert, playing: session?.playbackOnScreen == true)
        }
        session.$files.map { page -> AnyPublisher<Void,Never> in
            guard let slice = page?.slice else { return Just(()).eraseToAnyPublisher() }
            return Publishers.MergeMany(slice.$controlsVisible.map { _ in () }.eraseToAnyPublisher(),
                slice.$presented.map { _ in () }.eraseToAnyPublisher(), slice.$isLeaving.map { _ in () }.eraseToAnyPublisher(),
                slice.$scrubMs.map { $0 != nil }.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
                slice.$volumePercent.map { _ in () }.eraseToAnyPublisher(), slice.$subtitleNotice.map { _ in () }.eraseToAnyPublisher(),
                slice.playback.$phase.removeDuplicates().map { _ in () }.eraseToAnyPublisher()).eraseToAnyPublisher()
        }.switchToLatest().sink { [weak self] _ in self?.objectWillChange.send() }.store(in:&quickSubscriptions)
        // 只订阅阅读器的 isOpen：打开/关闭时重算 guideItems，避免旧 guide bar 叠在阅读器 HUD 上。
        // 不订阅 objectWillChange/renderRevision，避免阅读器 60Hz 渲染刷新传导到整个工作区。
        session.$files.map { page -> AnyPublisher<Bool, Never> in
            guard let reader = page?.slice.imageReader else { return Just(false).eraseToAnyPublisher() }
            return reader.$isOpen.removeDuplicates().eraseToAnyPublisher()
        }.switchToLatest().sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &quickSubscriptions)
        // 浏览器网页视频全屏时底部按键导航条要隐藏；状态由浏览器页的观察者回报。
        session.$browserVideoFullscreen.removeDuplicates().sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &quickSubscriptions)
        settings.alerts.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in:&quickSubscriptions)
        // 程序化 overlay 告警不经过 session.handle：若阅读器还开着，先把阅读器关掉，
        // 让 M13 的告警层恢复可用，避免“面板盖住阅读器但手柄被吞/被阅读器抢走”的死角。
        settings.alerts.$current.removeDuplicates { $0?.id == $1?.id }.sink { [weak self] alert in
            guard let self else { return }
            if alert?.surface == .overlay, self.slice?.imageReader.isOpen == true {
                self.slice?.imageReader.close()
            }
        }.store(in:&quickSubscriptions)
        settings.displayPicker.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in:&quickSubscriptions)
        settings.connectNAS = { [weak session] in session?.openNAS?() }
        settings.requestExit = { [weak self] in self?.exit.open() }
        settings.requestUninstall = { [weak self] in self?.exit.openUninstall() }
    }
    /// 管理窗口 / 模块面板请求回影院首页。只填会话层回执（受理、路由发布、媒体清理）；
    /// 影院窗口是否可见、是否取得 key、有无 sheet/modal/管理窗口遮挡由 ShellApp 用
    /// `HomeReturnGate` 确认后补齐——`showingHome == true` 本身不是「首页可交互」。
    func enterHomeFromManagement(cleanupTimeout: Duration = .seconds(5)) async -> HomeReturnReceipt {
        guard let session else { return .rejected(.windowNotReady) }
        guard !appCloseRequested else { return .rejected(.closing) }
        guard !inStandby else { return .rejected(.standby) }
        guard exit.page != .working else { return .rejected(.exitInProgress) }
        pendingRoot = false; modules?.cancel(); modulesOpen = false
        exit.dismissPreviewForWake(); cancelQuit(); dismissQuick(); resetQuitInput()
        // This is an explicit Home action, not completion of the calibration wizard.
        settings.dismissForManagementHome()
        return await session.returnHome(timeout: cleanupTimeout)
    }

    /// 影院内（快捷菜单/模块面板）被阻塞时把「返回待完成」原因显示出来；路由成功不弹。
    /// 管理窗口路径由 ShellApp 的完整回执写入 navigationError，不重复提示。
    func noteReturnBlocked(_ receipt: HomeReturnReceipt) {
        guard let message = receipt.blockedMessage else { return }
        settings.present(MTAlert(id: "home-return", severity: .warn, code: "home.return.pending",
            title: message, detail: "", surface: .toast, dedupeKey: "home.return.pending", ttlSec: 6),
            playing: session?.playbackOnScreen == true)
    }
    @discardableResult func prepareForHardwareWake() -> Bool {
        settings.displayPicker.close()
        guard !settings.prepareForHardwareWake() else { return true }
        pendingRoot = false; backFromDecode(); quickQuitPrompt = false; quitSelected = false
        quickGeneration = UUID(); quickBusy = false; quickOpen = false
        quickLevel = .root; quickSites = nil; sitesMessage = nil; quickSelection = nil
        exit.dismissPreviewForWake(); resetQuitInput(); pageChanged(); return false
    }
    func pageChanged() {
        session?.browser?.stick(0, 0)
        if !coversPage, pendingRoot { pendingRoot = false; session?.showServerRoot() }
        session?.onRouteChange?()
    }
    func handle(_ event: MTInputEvent) async -> Bool {
        if modulesOpen, let modules {
            switch event {
            case .move(.up), .key(.up), .move(.left), .key(.left):
                if let pos = moduleNavFocus { moduleNavFocus = max(openManagementOverview == nil ? 1 : 0,pos-1) }
                else if modules.focus == 0 { moduleNavFocus = 1 } else { modules.move(-1) }
            case .move(.down), .key(.down), .move(.right), .key(.right):
                if let pos = moduleNavFocus { moduleNavFocus = pos == 0 ? 1 : nil } else { modules.move(1) }
            case .confirm, .key(.enter):
                if moduleNavFocus == 0 { moduleBackToManagement() }
                else if moduleNavFocus == 1 { noteReturnBlocked(await enterHomeFromManagement()) }
                else { modules.choose(modules.focus) }
            case .back, .key(.escape), .key(.backspace), .menu:
                if modules.busy { modules.cancel(); modulesOpen = false; pageChanged() }
                else if let back = modules.back { modules.perform(back) } else { modulesOpen = false; pageChanged() }
            default: break
            }; return true
        }
        if exit.isPresented {
            switch event {
            case .move(.up), .key(.up), .move(.left), .key(.left): exit.move(-1)
            case .move(.down), .key(.down), .move(.right), .key(.right): exit.move(1)
            case .confirm, .key(.enter): exit.activate()
            case .back, .key(.escape), .key(.backspace): exit.back()
            default: break
            }
            return true
        }
        if appCloseRequested { return true }
        if quickQuitPrompt {
            switch event {
            case .back, .key(.escape), .key(.backspace), .menu, .openSettings: cancelQuit()
            case .move(.right), .key(.right): quitSelected = true
            case .move(.left), .key(.left): quitSelected = false
            case .confirm, .key(.enter): answerQuit(quitSelected)
            default: break
            }
            return true
        }
        if settings.handle(event) { return true }
        if quickOpen, settings.displayPicker.origin == .quick { return settings.displayPicker.handle(event) }
        if quickOpen, decodePicker != nil {
            switch event {
            case .back, .key(.escape), .key(.backspace), .menu: backFromDecode()
            case .key(.up), .move(.up), .key(.left), .move(.left): if !quickBusy { decodeFocus = max(0, decodeFocus - 1) }
            case .key(.down), .move(.down), .key(.right), .move(.right): if !quickBusy { decodeFocus = min(max(0, decodeChoices.count - 1), decodeFocus + 1) }
            case .confirm, .key(.enter): await applyDecode(decodeFocus)
            default: break
            }; return true
        }
        if quickOpen {
            switch event {
            case .back, .key(.escape), .key(.backspace), .menu: quickBack()
            case .key(.up), .move(.up), .key(.left), .move(.left): moveQuick(-1)
            case .key(.down), .move(.down), .key(.right), .move(.right): moveQuick(1)
            case .confirm, .key(.enter): if let selection = quickSelection { await selectQuickRow(selection) }
            default: break
            }
            return true
        }
        // 1005：浏览器里的菜单键也交给快捷菜单（M08 不再有独立网站面板），不再直接放行给浏览器。
        if case .menu = event { _ = toggleQuickMenu(); return true }
        if case .openSettings = event { _ = toggleQuickMenu(); return true }; return false
    }
    /// Hold identity is reset on blur, sheet takeover, disconnection, or session shutdown.
    func cancelHolds() { if quickQuitPrompt { quitSelected = false }; menuIsDown = false; confirmIsDown = false; confirmInExit = false; browserConfirmHandledOnDown = false; exit.cancelHolds(); session?.browser?.stick(0, 0) }
    func steerBrowser(x: Double, y: Double) {
        if !coversPage, settings.alerts.current?.surface != .overlay { session?.browser?.stick(x, y) }
    }
    func input(_ input: CinemaShellInput) async -> Bool {
        guard let session else { return false }
        switch input {
        case .event(let event): return await session.handle(exit.isPresented ? event : settings.mapped(event))
        case .browserFullscreen:
            if !coversPage, settings.alerts.current?.surface != .overlay { await session.browser?.toggleFullscreen() }
        case .browserKeyboard:
            guard !inStandby, !coversPage, session.homeNotice == nil, settings.alerts.current?.surface != .overlay,
                  let browser = session.browser else {
                MTLog.info("browser.keyboard.l3.ignored", ["reason": session.browser == nil ? "not_browser" : "covered"])
                return true
            }
            browser.requestKeyboardShortcut()
        case .stick(let x, let y): steerBrowser(x: x, y: y)
        case .stickMove(let event):
            if session.browser == nil || coversPage || settings.alerts.current?.surface == .overlay {
                return await session.handle(event)
            }
        case .trigger(let direction, let fallback):
            if session.browser != nil {
                if !coversPage, settings.alerts.current?.surface != .overlay { await session.browser?.page(direction) }
            } else if !coversPage, settings.alerts.current?.surface != .overlay, session.pageFromTrigger(direction) {
                return true
            } else if let fallback {
                return await session.handle(exit.isPresented ? fallback : settings.mapped(fallback))
            }
        case .cancelHolds: cancelHolds()
        case .menuDown:
            guard !exit.isPresented, !menuIsDown else { return true }; menuIsDown = true
        case .menuUp:
            guard menuIsDown else { return true }; menuIsDown = false
            if !exit.isPresented { return await session.handle(.menu) }
        case .confirmDown:
            guard !confirmIsDown else { return true }; confirmIsDown = true; confirmInExit = exit.isPresented
            if confirmInExit { exit.confirm(pressed: true) }
            else if !inStandby, !coversPage, session.homeNotice == nil,
                    settings.alerts.current?.surface != .overlay, session.browser != nil,
                    case .confirm = settings.mapped(.confirm) {
                browserConfirmHandledOnDown = true
                return await session.handle(.confirm)
            }
        case .confirmUp:
            guard confirmIsDown else { return true }; confirmIsDown = false
            if browserConfirmHandledOnDown { browserConfirmHandledOnDown = false; return true }
            if confirmInExit { confirmInExit = false; exit.confirm(pressed: false) }
            else if !exit.isPresented { return await session.handle(settings.mapped(.confirm)) }
        }
        return true
    }
    func shutdown() {
        modules?.cancel()
        settings.displayPicker.close(); pendingRoot = false; quickGeneration = UUID(); quickOpen = false; quickBusy = false
        quickLevel = .root; quickSites = nil; sitesMessage = nil; quickSelection = nil
        playingSubscription = nil; cancelHolds(); exit.shutdown()
    }
}

@MainActor struct CinemaWorkspaceView<Content: View>: View {
    @ObservedObject var workspace: CinemaWorkspace
    @ObservedObject var settings: T18ShellModel
    @ObservedObject var exit: T19ExitFlow
    @ObservedObject var volumeHUD: MTSystemVolumeHUD
    let content: () -> Content
    init(workspace: CinemaWorkspace, @ViewBuilder content: @escaping () -> Content) {
        self.workspace = workspace; settings = workspace.settings; exit = workspace.exit; volumeHUD = workspace.volumeHUD; self.content = content
    }
    var body: some View {
        ZStack {
            // Keep native video attached during settings and exit; never reconstruct it as an alert host.
            content().opacity(settings.page == .none && !exit.isPresented ? 1 : 0)
                .environment(\.cinemaClockVisible, !workspace.inStandby && !workspace.coversPage && volumeHUD.feedback == nil)
                .disabled(workspace.coversPage)
                .allowsHitTesting(!workspace.coversPage)
                .accessibilityHidden(workspace.coversPage)
            if workspace.modulesOpen, let panel = workspace.modules {
                VStack(alignment:.leading) {
                    HStack {
                        if workspace.openManagementOverview != nil { Button("返回管理主窗口",action:workspace.moduleBackToManagement).overlay { if workspace.moduleNavFocus == 0 { RoundedRectangle(cornerRadius:6).stroke(.mint,lineWidth:3).allowsHitTesting(false) } } }
                        Button("关闭管理并进入影院主页") { Task { workspace.noteReturnBlocked(await workspace.enterHomeFromManagement()) } }.overlay { if workspace.moduleNavFocus == 1 { RoundedRectangle(cornerRadius:6).stroke(.mint,lineWidth:3).allowsHitTesting(false) } }
                    }.padding([.leading,.top],24)
                    MTModulePanelView(panel,large:true)
                }.padding(.bottom,56).background(Color.black).foregroundStyle(.white).colorScheme(.dark)
            }
            if workspace.allowsQuickMenu && workspace.quickOpen { CinemaQuickPanel(workspace:workspace) }
            if settings.page != .none && !exit.isPresented { T18Panel(model: settings) }
            if exit.isPresented { T19ExitView(flow: exit) }
            else { T18AlertLayer(model: settings) }
        }.overlay(alignment:.bottomLeading) {
            let items = workspace.guideItems
            if !items.isEmpty { CinemaGuideBar(items:items).padding(.leading,20).padding(.bottom,6) }
        }.onChange(of: settings.page) { _, _ in workspace.pageChanged() }
         .onChange(of: exit.isPresented) { _, _ in workspace.pageChanged() }
    }
}
