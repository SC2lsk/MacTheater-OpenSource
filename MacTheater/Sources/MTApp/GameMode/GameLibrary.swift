// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import Security
import M13Shell
import UniformTypeIdentifiers

/// Only locally selected, signed bundles can become launch targets. No script,
/// executable path or launch argument is accepted from a remote client.
struct RegisteredGame {
    enum Issue: LocalizedError {
        case invalid, changed, unavailable
        var errorDescription: String? {
            switch self {
            case .invalid: "请选择已安装且签名有效的本机应用。"
            case .changed: "应用已移动或身份发生变化。请移除卡片后重新添加。"
            case .unavailable: "游戏目录不可用或已由其他窗口更新，请重新打开管理页。"
            }
        }
    }
    let url: URL
    let bundleID: String
    let name: String
    let requirement: String

    init(_ input: URL) throws {
        let url = input.resolvingSymlinksInPath().standardizedFileURL
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
              let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              id != Bundle.main.bundleIdentifier, id != "com.mactheater.cinema",
              bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
              let exe = bundle.executableURL?.resolvingSymlinksInPath(),
              exe.path.hasPrefix(url.path + "/Contents/MacOS/"),
              FileManager.default.isExecutableFile(atPath: exe.path) else { throw Issue.invalid }
        var code: SecStaticCode?, requirement: SecRequirement?, text: CFString?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
              SecCodeCopyDesignatedRequirement(code, flags, &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, flags, &text) == errSecSuccess, let text else { throw Issue.invalid }
        self.url = url; self.bundleID = id; self.requirement = text as String
        name = url.deletingPathExtension().lastPathComponent
    }

    func matches(_ card: GameCard) -> Bool {
        url.path == card.app.path && bundleID == card.bundleID && requirement == card.signingRequirement
    }
}

@MainActor final class GameLibrary: ObservableObject {
    private let file: URL
    @Published private(set) var cards: [GameCard] = []
    /// 内置 Steam 卡片：只有 /Applications/Steam.app 存在，且通过 RegisteredGame 的签名/路径
    /// 核验时才生成（不写 catalog、不伪造安装；未安装或核验失败时 nil → 首页不显示）。
    @Published private(set) var steamCard: GameCard?
    @Published var message: String?
    @Published var busy = false
    /// 启动后无法确认主游戏身份时保留的卡片（显示「无法确认游戏状态 · 请手动返回」）。
    @Published var uncertainGame: UUID?
    /// T122 子集：扫描到的已安装应用候选。只做候选，添加仍走 RegisteredGame 的签名/路径检查。
    @Published var candidates: [GameCandidate] = []
    @Published var scanning = false
    @Published var scanNotice: String?
    private var scanTask: Task<Void, Never>?
    private var scanFlag: GameCandidateScanCancellation?
    weak var window: NSWindow?
    private weak var panel: NSWindow?
    var launch: ((GameCard) -> Void)?
    var activeGame: UUID?
    /// 首页与启动器看到的全部卡片：内置 Steam 排在最前；catalog 已登记 Steam 时不重复显示。
    var allCards: [GameCard] {
        guard let steamCard, !cards.contains(where: { SteamGame.isSteam($0) }) else { return cards }
        return [steamCard] + cards
    }
    func contains(_ card: GameCard) -> Bool { allCards.contains(card) }
    lazy var shelf = CinemaGameShelf { [weak self] id in
        guard let self else { return }
        if let id, let card = allCards.first(where: { $0.id == id }), let launch {
            launch(card)
        } else { showManager() }
    }

    init(file: URL) { self.file = file; reload() }

    func reload() {
        steamCard = Self.loadSteamCard()
        do {
            cards = try GameCatalog(file: file).cards
            refreshTiles()
        } catch { message = RegisteredGame.Issue.unavailable.localizedDescription }
    }

    /// Steam 内置卡：必须走 RegisteredGame 的既有签名/路径核验，再由 SteamGame 核对固定
    /// 安装路径 + Valve bundle ID + 非空指定要求。任何一步失败都不生成卡片（不显示）。
    private static func loadSteamCard() -> GameCard? {
        let url = URL(fileURLWithPath: SteamGame.defaultAppPath)
        guard FileManager.default.fileExists(atPath: url.path),
              let registered = try? RegisteredGame(url),
              let card = SteamGame.builtInCard(app: registered.url, bundleID: registered.bundleID,
                                               requirement: registered.requirement) else { return nil }
        return card
    }

    func refreshTiles() {
        shelf.update(allCards.map { card in
            let present = card.isInstalled
            let steam = SteamGame.isSteam(card)
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: card.bundleID)
            // Steam 启动后会重执行到 AppBundle 副本（bundleURL 改变），不能再按登记路径过滤；
            // 以 bundleID 的主应用列表为准。普通游戏保持原有「路径 + 未终止」判定。
            let running = steam ? !apps.isEmpty : apps.contains {
                !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == card.app.path
            }
            let status: String
            if activeGame == card.id { status = "正在启动或运行" }
            else if uncertainGame == card.id { status = "无法确认游戏状态 · 请手动返回" }
            else if !present { status = steam ? "Steam 不可用 · 请确认已安装" : "应用不可用 · 请重新添加" }
            else if running { status = steam ? "继续大屏幕模式" : "继续游戏" }
            else { status = steam ? "大屏幕模式" : "启动游戏" }
            return CinemaGameTile(id: card.id, name: card.name, status: status,
                icon: present ? NSWorkspace.shared.icon(forFile: card.app.path) : nil)
        })
    }

    func edit(_ operation: (inout GameCatalog) throws -> Void) {
        do {
            var store = try GameCatalog(file: file)
            guard store.cards == cards else { throw GameCatalog.Issue.changed }
            try operation(&store)
            cards = store.cards; message = nil; refreshTiles()
        } catch GameCatalog.Issue.duplicate { message = "这个应用已经添加。" }
        catch GameCatalog.Issue.invalid { message = "请检查名称（1–80 字）及应用位置。" }
        catch { reload(); message = RegisteredGame.Issue.unavailable.localizedDescription }
    }

    func showManager() {
        guard let window, window.attachedSheet == nil, panel == nil else { return }
        reload()
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: GameManager(library: self)))
        sheet.title = "游戏管理"; panel = sheet
        window.beginSheet(sheet) { [weak self] _ in self?.panel = nil }
    }

    func dismiss() {
        guard let panel, panel.attachedSheet == nil else { return }
        window?.endSheet(panel)
    }

    func choose() {
        guard let panel, !busy else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]; picker.allowsMultipleSelection = false
        picker.directoryURL = URL(fileURLWithPath: "/Applications"); picker.prompt = "检查应用"
        picker.beginSheetModal(for: panel) { [weak self] result in
            guard result == .OK, let url = picker.url, let self else { return }
            self.busy = true
            Task { @MainActor in
                defer { self.busy = false }
                do {
                    let app = try await Task.detached(priority: .userInitiated) { try RegisteredGame(url) }.value
                    let confirm = NSAlert()
                    confirm.messageText = "添加“\(app.name)”？"
                    confirm.informativeText = "\(app.url.path)\n\(app.bundleID)\n添加后可从影院首页启动。"
                    confirm.addButton(withTitle: "添加"); confirm.addButton(withTitle: "取消")
                    guard await confirm.beginSheetModal(for: panel) == .alertFirstButtonReturn else { return }
                    self.edit { try $0.add(name: app.name, bundleID: app.bundleID, app: app.url, signingRequirement: app.requirement) }
                } catch { self.message = RegisteredGame.Issue.invalid.localizedDescription }
            }
        }
    }

    /// T122 子集：扫描 /Applications 与 ~/Applications 的候选。只读目录，不启动、不递归、不跟随链接。
    func scanApplications() {
        guard !scanning else { return }
        let flag = GameCandidateScanCancellation()
        scanFlag = flag
        scanning = true
        scanNotice = "正在扫描已安装应用…"
        candidates = []
        let roots = GameCandidateScanner.defaultRoots
        scanTask = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                GameCandidateScanner.scan(roots: roots, limit: 200, isCancelled: { flag.isCancelled })
            }.value
            guard let self else { return }
            self.scanning = false
            self.scanTask = nil
            self.scanFlag = nil
            self.candidates = result.candidates
            if result.cancelled {
                self.scanNotice = "已取消扫描，保留已找到的 \(result.candidates.count) 个候选。"
            } else if let hint = GameCandidateScanner.permissionHint(unreadable: result.unreadable) {
                self.scanNotice = hint + (result.candidates.isEmpty ? "" : " 已列出可读取目录的 \(result.candidates.count) 个候选。")
            } else if result.truncated {
                self.scanNotice = "候选较多，只显示前 \(result.candidates.count) 个。"
            } else if result.candidates.isEmpty {
                self.scanNotice = "没有找到可添加的应用；可用「添加游戏」手动选择。"
            } else {
                self.scanNotice = "找到 \(result.candidates.count) 个候选。添加时仍会检查签名与路径。"
            }
        }
    }

    func cancelScan() {
        guard scanning else { return }
        scanFlag?.cancel()
        scanNotice = "正在取消扫描…"
    }

    /// 从扫描候选中添加：仍重新做 RegisteredGame 签名/路径检查，并由用户确认后才写入卡片。
    func addCandidate(_ candidate: GameCandidate) {
        guard let panel, !busy else { return }
        busy = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            do {
                let app = try await Task.detached(priority: .userInitiated) { try RegisteredGame(candidate.url) }.value
                let confirm = NSAlert()
                confirm.messageText = "添加“\(app.name)”？"
                confirm.informativeText = "\(app.url.path)\n\(app.bundleID)\n\(app.requirement)\n添加后可从影院首页启动。"
                confirm.addButton(withTitle: "添加"); confirm.addButton(withTitle: "取消")
                guard await confirm.beginSheetModal(for: panel) == .alertFirstButtonReturn else { return }
                self.edit { try $0.add(name: app.name, bundleID: app.bundleID, app: app.url, signingRequirement: app.requirement) }
                self.candidates.removeAll { $0.id == candidate.id }
            } catch { self.message = RegisteredGame.Issue.invalid.localizedDescription }
        }
    }
}

private struct GameManager: View {
    @ObservedObject var library: GameLibrary
    @StateObject private var form = GameForm()
    private final class GameForm: ObservableObject {
        @Published var options = UserDefaults.standard.bool(forKey: "game.returnUsesOptions")
        @Published var recovery = UserDefaults.standard.bool(forKey: "game.recoverAfterCrash")
        @Published var removing: GameCard?
        @Published var editing: GameCard?
        @Published var title = ""
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("游戏管理").font(.title2.bold()); Spacer()
                Button("扫描已安装应用", systemImage: "magnifyingglass") { library.scanApplications() }
                    .disabled(library.scanning || library.busy)
                if library.scanning { Button("取消扫描") { library.cancelScan() } }
                Button("添加游戏", systemImage: "plus") { library.choose() }
            }
            if let notice = library.scanNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            if !library.candidates.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(library.candidates) { candidate in
                            HStack(spacing: 8) {
                                Text(candidate.name).lineLimit(1)
                                Text(candidate.bundleID).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                Button("添加") { library.addCandidate(candidate) }.disabled(library.busy)
                            }
                        }
                    }
                }.frame(maxHeight: 110)
            }
            Toggle("改用 Options + RT 长按 5 秒返回影院（重启生效，无 Options 时用 Menu）", isOn: $form.options)
                .onChange(of: form.options) { _, enabled in
                    UserDefaults.standard.set(enabled, forKey: "game.returnUsesOptions")
                }
            if DevelopmentChannel.enabled {
                Toggle("实验：影院异常退出后，在游戏结束时尝试重开主页（不注册后台）", isOn: $form.recovery)
                    .onChange(of: form.recovery) { _, enabled in
                        UserDefaults.standard.set(enabled, forKey: "game.recoverAfterCrash")
                    }
            }
            if let steam = library.steamCard {
                HStack(spacing: 8) {
                    Text(steam.name).lineLimit(1)
                    Text("内置卡片 · 已通过签名核验").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("首页固定显示 · 大屏幕模式").font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }
            if library.allCards.isEmpty {
                ContentUnavailableView("还没有游戏", systemImage: "gamecontroller", description: Text("选择已安装的 Mac 游戏，添加后可从首页打开。"))
            } else if !library.cards.isEmpty {
                List(Array(library.cards.enumerated()), id: \.element.id) { index, card in
                    HStack {
                        Text(card.name).lineLimit(1); Spacer()
                        Button("上移") { library.edit { try $0.move(card.id, to: index - 1) } }.disabled(index == 0)
                        Button("下移") { library.edit { try $0.move(card.id, to: index + 1) } }.disabled(index + 1 == library.cards.count)
                        Button("改名") { form.title = card.name; form.editing = card }
                        Button("移除") { form.removing = card }
                    }.buttonStyle(.borderless).padding(.vertical, 6)
                }
            }
            HStack {
                if library.busy { ProgressView().controlSize(.small); Text("正在检查应用身份…") }
                if let message = library.message { Text(message).foregroundStyle(.orange) }
                Spacer(); Button("完成") { library.dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width: 620, height: 480).disabled(library.busy)
        .alert("移除游戏卡片？", isPresented: Binding(get: { form.removing != nil }, set: { if !$0 { form.removing = nil } }), presenting: form.removing) { card in
            Button("移除", role: .destructive) { library.edit { try $0.remove(card.id) } }
            Button("取消", role: .cancel) {}
        } message: { card in Text("只移除“\(card.name)”的入口，不删除应用和游戏存档。") }
        .alert("修改卡片名称", isPresented: Binding(get: { form.editing != nil }, set: { if !$0 { form.editing = nil } }), presenting: form.editing) { card in
            TextField("游戏名称", text: $form.title)
            Button("保存") { library.edit { try $0.rename(card.id, to: form.title) } }
            Button("取消", role: .cancel) {}
        }
    }
}
