// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import M11AI
import CryptoKit

@MainActor final class WorkspacePanelModel: ObservableObject {
    final class Access: @unchecked Sendable {
        private let mutex = NSLock()
        private var current: UUID?
        func set(_ id: UUID?) { mutex.withLock { current = id } }
        func permits(_ id: UUID) -> Bool { mutex.withLock { current == id } }
    }
    private let access = Access()
    private let ledger: ActionLedger?
    private let device, session: UUID
    private let defaults: UserDefaults
    @Published var target = ""
    @Published var managing = false
    @Published var trash: [WorkspaceStore.TrashItem] = []

    /// Space-limit settings. A quota is an upper bound on bytes stored in the workspace
    /// (hidden versions and trash included), never a reservation. It is persisted in the
    /// current UserDefaults domain; development and formal builds use distinct bundles.
    static let quotaDefaultsKey = "workspace.quotaMB"
    static let quotaChoicesMB = [64, 256, 1024, 2048, 4096]
    static let defaultQuotaMB = 64
    static let minimumQuotaMB = 1
    static let maximumQuotaMB = 4096
    /// Text handed to the model stays at the historical 8 KiB limit, which is also the
    /// TurnEngine per-result hard cap.
    static let textLimit = 8192

    init(ledger: ActionLedger?, device: UUID, session: UUID, defaults: UserDefaults = .standard) {
        self.ledger = ledger; self.device = device; self.session = session; self.defaults = defaults
        let stored = defaults.object(forKey: Self.quotaDefaultsKey) as? Int ?? Self.defaultQuotaMB
        quotaMB = (Self.minimumQuotaMB...Self.maximumQuotaMB).contains(stored) ? stored : Self.defaultQuotaMB
    }
    enum Mode: String, CaseIterable {
        case read = "读取文本", write = "写入文本", folder = "建立目录"
        /// All legacy per-turn modes map to the single full-authorization `workspace` tool.
        var tool: CinemaTool { .workspace }
        func matches(_ command: CinemaCommand) -> Bool {
            switch (self, command) {
            case (.read, .readText), (.write, .writeText), (.folder, .createFolder): true
            default: false
            }
        }
    }
    struct Grant: Sendable {
        let store: WorkspaceStore
        let path: String
        let mode: Mode
        let id = UUID()
        var tool: CinemaTool { .workspace }
    }
    @Published private(set) var directory: URL?
    @Published private(set) var files: [String] = []
    @Published private(set) var notice = "未授权。仅本机可使用，不允许手机读取。"
    @Published private(set) var quotaMB: Int
    /// Text of the "custom MB" field; owned by the model so the panel compiles without
    /// SwiftUI's `@State` macro in the isolated security-regression package.
    @Published var customQuotaText = ""
    @Published var path = "" { didSet { approved = false } }
    @Published var mode = Mode.read { didSet { approved = false } }
    @Published var approved = false
    private var store: WorkspaceStore?
    private let secret = SymmetricKey(size: .bits256)
    var quotaBytes: Int64 { Int64(quotaMB) << 20 }
    var canEditQuota: Bool { directory != nil }
    var hasWorkspace: Bool { directory != nil && store != nil }
    static func quotaLabel(_ megabytes: Int) -> String {
        megabytes >= 1024 && megabytes % 1024 == 0 ? "\(megabytes / 1024) GB" : "\(megabytes) MB"
    }
    /// A grant is usable only while the access token and the current store generation still
    /// match. Both are replaced synchronously by `revoke()` / `adopt(_:)` / `setQuotaMB(_:)`,
    /// so a queued or in-flight operation that captured an older grant can never touch the
    /// new root.
    private func permits(_ generation: UUID) -> Bool {
        access.permits(generation) && store?.generation == generation
    }
    func clear() { approved = false }
    func revoke() {
        access.set(nil)
        store = nil; directory = nil; path = ""; target = ""; files = []; trash = []; approved = false; notice = "已撤销工作区授权。"
    }
    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "选择工作区"; panel.message = "请选择专用的本地文本目录。仅本次运行有效，不要选择主目录或应用数据目录。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try adopt(url) } catch { notice = "请选择不含链接的本地专用目录。" }
    }
    /// Replaces the current root. The old access token and store are revoked before the new
    /// `WorkspaceStore` (with its fresh generation UUID) is installed, so every old grant is
    /// rejected from this point on: neither a queued operation nor a new root can use it.
    func adopt(_ url: URL) throws {
        revoke()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let components = url.standardizedFileURL.pathComponents
        guard !home.pathComponents.starts(with: components),
              !components.starts(with: home.appendingPathComponent("Library").pathComponents),
              !components.contains(where: { $0.hasPrefix(".") || $0.lowercased().hasSuffix(".app") }) else { throw AIError.denied }
        let selected = try WorkspaceStore(root: url, quotaBytes: quotaBytes)
        store = selected; access.set(selected.generation); directory = url; refresh(selected)
    }
    /// Applies a new upper bound to the active workspace. The store is rebuilt with a fresh
    /// generation, so outstanding per-turn grants and in-flight approvals from the previous
    /// generation are refused. A quota limits writes and never reserves disk space; lowering
    /// it below what is already stored is refused here (delete files first or raise the limit).
    @discardableResult
    func setQuotaMB(_ megabytes: Int) -> Bool {
        guard (Self.minimumQuotaMB...Self.maximumQuotaMB).contains(megabytes) else {
            notice = "空间上限需在 1–4096 MB 之间。"; return false
        }
        guard !managing else { notice = "工作区正在操作中，请稍后重试。"; return false }
        guard let directory, let current = store, permits(current.generation) else {
            notice = "请先选择工作区目录，再设置空间上限。"; return false
        }
        do {
            let selected = try WorkspaceStore(root: directory, quotaBytes: Int64(megabytes) << 20)
            // A lower quota must still fit current contents; otherwise even listing would
            // fail until files are removed. Refuse up front and keep the working store.
            do { _ = try selected.list() } catch WorkspaceStore.Issue.quota {
                notice = "当前工作区已用超过所选空间上限（\(Self.quotaLabel(megabytes))），未修改；请先删除文件或选择更大上限。"
                return false
            }
            access.set(selected.generation)
            store = selected
            quotaMB = megabytes
            defaults.set(megabytes, forKey: Self.quotaDefaultsKey)
            refresh(selected)
            notice = "空间上限已设为 \(Self.quotaLabel(megabytes))：上限不是预留，超限写入会被拒绝且不产生半文件。"
            return true
        } catch {
            notice = "无法应用空间上限，请检查工作区目录。"
            return false
        }
    }
    /// Parses a custom MB field for the quota Picker. Returns true when applied.
    @discardableResult
    func applyQuotaText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let megabytes = Int(trimmed) else { notice = "请输入 1–4096 的整数 MB。"; return false }
        return setQuotaMB(megabytes)
    }
    private func refresh(_ selected: WorkspaceStore) {
        Task {
            do {
                let (names, items) = try await Task.detached(priority: .utility) { (try selected.list(), try selected.trash()) }.value
                guard selected.generation == store?.generation else { return }
                trash = items
                files = names
                notice = "可选文本 \(names.count) 项 · 空间上限 \(Self.quotaLabel(Int(selected.quotaBytes >> 20)))（上限，不预留）· 此列表仅在本机显示"
            } catch {
                if selected.generation == store?.generation { notice = "无法列出目录，请检查文件数量和访问权限。" }
            }
        }
    }
    /// Manual local file operations only; the model never receives these paths or the approval ticket.
    func manage(_ operation: ActionLedger.Effect, restoring: WorkspaceStore.TrashItem? = nil) {
        guard let store, let ledger, !managing, permits(store.generation) else { notice = "工作区或执行账本不可用。"; return }
        approved = false; managing = true
        let source = path, destination = target
        Task {
            defer { managing = false }
            do {
                let file = try await Task.detached { restoring == nil ? try store.identify(source) : nil }.value
                let identity = file?.digest ?? Data((restoring?.id.uuidString ?? "").utf8)
                let digest = Data(HMAC<SHA256>.authenticationCode(for: identity + Data(destination.utf8), using: secret))
                let binding = ActionLedger.Binding(device: device, session: session, request: UUID(), effect: operation,
                                                  target: restoring?.id ?? UUID(), grant: store.generation, parameterDigest: digest)
                if operation == .workspaceRecycle, let file {
                    let ticket = try await ledger.propose(binding, approver: device)
                    let alert = NSAlert(); alert.messageText = "将指定文件移入工作区回收区？"
                    alert.informativeText = "\(file.path) · \(file.bytes) 字节\n仅此一次，60 秒内有效。不会永久删除。"
                    alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "移入回收区")
                    let allowed = alert.runModal() == .alertSecondButtonReturn
                    try await ledger.decide(ticket, by: device, allow: allowed)
                    if !allowed { notice = "已取消。"; return }
                }
                try await ledger.consume(binding)
                do {
                    try Task.checkCancellation()
                    guard permits(store.generation) else { throw AIError.denied }
                } catch {
                    // Consumed but provably not dispatched: close the intent as cancelled so the
                    // UI does not show a write that never started as "结果待核对".
                    try? await ledger.abandon(binding)
                    throw error
                }
                do {
                    try await Task.detached(priority: .utility) { [access] in
                        let allowed = { access.permits(store.generation) && !Task.isCancelled }
                        if let restoring, operation == .workspaceRestore {
                            try store.restore(restoring, authorized: allowed); return
                        }
                        guard let file, try store.identify(source) == file else { throw AIError.conflict }
                        switch operation {
                        case .workspaceCopy: try store.copy(file, to: destination, authorized: allowed)
                        case .workspaceRename: try store.rename(file, to: destination, authorized: allowed)
                        case .workspaceRecycle: _ = try store.recycle(file, authorized: allowed)
                        default: throw AIError.denied
                        }
                    }.value
                    try await ledger.complete(binding, confirmed: true)
                } catch {
                    // WorkspaceStore throws `revoked` only before a commit; the same-root atomic
                    // primitives roll back their temporary file. Other failures stay `unknown`.
                    if let issue = error as? WorkspaceStore.Issue, case .revoked = issue {
                        try? await ledger.abandon(binding)
                    } else {
                        try? await ledger.complete(binding, confirmed: false)
                    }
                    throw error
                }
                path = ""; target = ""; refresh(store)
            } catch { notice = "操作未确认，请核对文件、权限和重名冲突。未自动重试。" }
        }
    }
    func takeGrant() -> Grant? {
        defer { approved = false }
        guard !managing, approved, let store, !path.isEmpty, permits(store.generation) else { return nil }
        return Grant(store: store, path: path, mode: mode)
    }
    func perform(_ scope: Grant, command: CinemaCommand, key: TurnKey, ledger: ActionLedger?) async throws -> String {
        guard permits(scope.store.generation), command.tool == .workspace, scope.mode.matches(command) else { throw AIError.denied }
        try Task.checkCancellation()
        if command == .readText {
            let text = try await Task.detached(priority: .utility) { try scope.store.read(scope.path) }.value
            try Task.checkCancellation()
            // Never return old-root text after a switch/revoke, even if the read already finished.
            guard permits(scope.store.generation) else { throw AIError.denied }
            guard text.utf8.count <= 8192 else { throw AIError.limit }
            return text
        }
        guard let ledger else { throw AIError.denied }
        let payload: String
        switch command {
        case .writeText(let text): payload = text
        case .createFolder: payload = ""
        default: throw AIError.denied
        }
        let isWrite = scope.mode == .write
        let digest = Data(HMAC<SHA256>.authenticationCode(for: Data((scope.path + "\0" + payload).utf8), using: secret))
        let binding = ActionLedger.Binding(device: key.device, session: key.session, request: key.request,
            effect: isWrite ? .workspaceText : .workspaceFolder,
            target: scope.id, grant: scope.store.generation, parameterDigest: digest)
        try await ledger.consume(binding)
        do {
            try Task.checkCancellation()
            guard permits(scope.store.generation) else { throw AIError.denied }
        } catch {
            // The intent was persisted but no write was dispatched (revoke/switch/cancel in the
            // consume window): terminal `cancelled`, not `unknown`.
            try? await ledger.abandon(binding)
            throw error
        }
        do {
            try Task.checkCancellation()
            let action = Task.detached(priority: .utility) { [access] in
                let authorized = { !Task.isCancelled && access.permits(scope.store.generation) }
                if isWrite {
                    try scope.store.write(payload, to: scope.path, authorized: authorized)
                    guard try scope.store.read(scope.path) == payload else { throw AIError.unavailable }
                } else {
                    try scope.store.createDirectory(scope.path, authorized: authorized)
                }
            }
            try await withTaskCancellationHandler { try await action.value } onCancel: { action.cancel() }
            try await ledger.complete(binding, confirmed: true)
            refresh(scope.store)
            return isWrite ? "指定文本已写入并回读。" : "指定工作区目录已就绪。"
        } catch {
            if isWrite, let issue = error as? WorkspaceStore.Issue, case .revoked = issue {
                // The atomic write checks authorization before its rename; revoked therefore
                // means the text was not committed (only the hidden temp file was cleaned up).
                try? await ledger.abandon(binding)
            } else {
                try? await ledger.complete(binding, confirmed: false)
            }
            throw error
        }
    }

    // MARK: - Full-authorization workspace API

    private func activeStore() throws -> WorkspaceStore {
        guard directory != nil, let store, permits(store.generation) else { throw AIError.denied }
        return store
    }
    /// Runs blocking fd-based work off the main actor and forwards cancellation to it.
    private func offMain<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .utility) { try operation() }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }
    /// Lists visible text files below the current root (the same view as `store.list()`).
    /// No per-turn approval or single-path grant is consulted: a chosen root and a live
    /// generation are required, and the quota/path checks are the store's.
    func workspaceList() async throws -> [String] {
        let selected = try activeStore()
        let generation = selected.generation
        let names = try await offMain { try selected.list() }
        try Task.checkCancellation()
        guard permits(generation) else { throw AIError.denied }
        return names
    }
    /// Reads a UTF-8 `.txt`/`.md` text below the current root. The store's 1 MiB single-file,
    /// script-header/NUL and path checks still apply. Text handed to the model is capped at
    /// 8 KiB (also the TurnEngine per-result limit); longer files are truncated with a marker.
    func workspaceRead(_ path: String) async throws -> String {
        let selected = try activeStore()
        let generation = selected.generation
        let text = try await offMain { try selected.read(path) }
        try Task.checkCancellation()
        // Never return old-root text after a switch/revoke, even if the read already finished.
        guard permits(generation) else { throw AIError.denied }
        return Self.bounded(text, limit: Self.textLimit)
    }
    static func bounded(_ text: String, limit: Int = textLimit) -> String {
        let bytes = Array(text.utf8)
        guard bytes.count > limit else { return text }
        let marker = "\n…（已截断：文件共 \(bytes.count) 字节，仅显示开头部分）"
        var cut = max(0, limit - marker.utf8.count)
        while cut > 0, String(bytes: bytes.prefix(cut), encoding: .utf8) == nil { cut -= 1 }
        return String(decoding: bytes.prefix(cut), as: UTF8.self) + marker
    }
    /// Writes text to a relative path below the current root (new file via RENAME_EXCL,
    /// replacement via RENAME_SWAP with the old version kept as a hidden `.mt-version-*`
    /// backup), then reads it back to confirm. Atomicity and quota come from the store.
    @discardableResult
    func workspaceWrite(_ path: String, text: String) async throws -> String {
        let selected = try activeStore()
        let generation = selected.generation
        try Task.checkCancellation()
        try await offMain { [access] in
            let authorized = { !Task.isCancelled && access.permits(generation) }
            try selected.write(text, to: path, authorized: authorized)
            guard try selected.read(path) == text else { throw AIError.unavailable }
        }
        try Task.checkCancellation()
        guard permits(generation) else { throw AIError.denied }
        refresh(selected)
        return "已写入并回读：\(path)（\(text.utf8.count) 字节；覆盖时旧版已保留为隐藏版本）"
    }
    /// Creates the directory and any missing parents below the current root (idempotent,
    /// like `WorkspaceStore.createDirectory`); quota/count and path rules still apply.
    @discardableResult
    func workspaceCreateDirectory(_ path: String) async throws -> String {
        let selected = try activeStore()
        let generation = selected.generation
        try Task.checkCancellation()
        try await offMain { [access] in
            try selected.createDirectory(path, authorized: { !Task.isCancelled && access.permits(generation) })
        }
        try Task.checkCancellation()
        guard permits(generation) else { throw AIError.denied }
        refresh(selected)
        return "工作区目录已就绪：\(path)"
    }
    /// Permanently deletes a file or a directory tree below the current root. No per-turn
    /// approval is asked: the selected workspace root is the standing authorization. The
    /// store refuses root, traversal, links, hard links, executables and foreign-owned entries.
    @discardableResult
    func workspaceDelete(_ path: String) async throws -> String {
        let selected = try activeStore()
        let generation = selected.generation
        try Task.checkCancellation()
        let deletion = try await offMain { [access] in
            try selected.delete(path, authorized: { !Task.isCancelled && access.permits(generation) })
        }
        try Task.checkCancellation()
        guard permits(generation) else { throw AIError.denied }
        refresh(selected)
        return deletion.summary
    }
    /// Single entry point for the full-authorization `workspace` tool:
    /// action = list / read / write / mkdir / delete. No per-turn `approved`, `mode`, path
    /// selection or `takeGrant()` is consulted; a chosen root, a live generation, the quota
    /// and the store's path checks still are.
    func aiWorkspaceAction(action: String, path: String, text: String) async throws -> String {
        switch action {
        case "list":
            guard path.isEmpty, text.isEmpty else { throw AIError.invalidTool }
            return Self.listing(try await workspaceList())
        case "read":
            guard !path.isEmpty, text.isEmpty else { throw AIError.invalidTool }
            return try await workspaceRead(path)
        case "write":
            guard !path.isEmpty else { throw AIError.invalidTool }
            return try await workspaceWrite(path, text: text)
        case "mkdir":
            guard !path.isEmpty, text.isEmpty else { throw AIError.invalidTool }
            return try await workspaceCreateDirectory(path)
        case "delete":
            guard !path.isEmpty, text.isEmpty else { throw AIError.invalidTool }
            return try await workspaceDelete(path)
        default:
            throw AIError.invalidTool
        }
    }
    static func listing(_ names: [String]) -> String {
        guard !names.isEmpty else { return "工作区为空。" }
        let header = "工作区文件（\(names.count) 项）："
        var lines: [String] = []
        for name in names {
            let shown = lines.count + 1
            let tail = shown < names.count ? "\n…另有 \(names.count - shown) 项未显示" : ""
            let body = (lines + [name]).joined(separator: "\n")
            if header.utf8.count + 1 + body.utf8.count + tail.utf8.count > 7900 { break }
            lines.append(name)
        }
        var output = header + "\n" + lines.joined(separator: "\n")
        if lines.count < names.count { output += "\n…另有 \(names.count - lines.count) 项未显示" }
        return output
    }
}

struct WorkspacePanel: View {
    @ObservedObject var model: WorkspacePanelModel
    private var quotaBinding: Binding<Int> {
        Binding(get: { model.quotaMB }, set: { next in _ = model.setQuotaMB(next) })
    }
    @ViewBuilder private var quotaControls: some View {
        HStack(spacing: 8) {
            Text("空间上限")
            Picker("空间上限", selection: quotaBinding) {
                ForEach(WorkspacePanelModel.quotaChoicesMB, id: \.self) { megabytes in
                    Text(WorkspacePanelModel.quotaLabel(megabytes)).tag(megabytes)
                }
                if !WorkspacePanelModel.quotaChoicesMB.contains(model.quotaMB) {
                    Text(WorkspacePanelModel.quotaLabel(model.quotaMB)).tag(model.quotaMB)
                }
            }.labelsHidden().frame(width: 100)
            TextField("自定义 MB", text: $model.customQuotaText).textFieldStyle(.roundedBorder).frame(width: 90)
            Button("应用") {
                if model.applyQuotaText(model.customQuotaText) { model.customQuotaText = "" }
            }.disabled(model.customQuotaText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }.disabled(model.directory == nil)
        Text(model.directory == nil ? "选择工作区目录后可设置空间上限（1–4096 MB）。" : "空间上限是写入总量上限，不预留空间；修改后立即在当前工作区生效（旧授权失效）。")
            .font(.caption).foregroundStyle(.secondary)
    }
    @ViewBuilder private var manualManagement: some View {
        HStack {
            TextField("相对位置，例如 计划/观影.md", text: $model.path).textFieldStyle(.roundedBorder)
            if !model.files.isEmpty {
                Menu("已有文件") { ForEach(model.files, id: \.self) { name in Button(name) { model.path = name } } }
                    .frame(width: 120)
            }
        }
        DisclosureGroup("本机文件管理 · 不交给模型") {
            TextField("复制或改名的目标相对路径", text: $model.target).textFieldStyle(.roundedBorder)
            HStack {
                Button("复制") { model.manage(.workspaceCopy) }.disabled(model.target.isEmpty)
                Button("移动或改名") { model.manage(.workspaceRename) }.disabled(model.target.isEmpty)
                Button("移入回收区…") { model.manage(.workspaceRecycle) }
            }.disabled(model.path.isEmpty)
            ForEach(model.trash) { item in
                HStack {
                    Text(verbatim: item.path); Spacer(); Text(item.date, style: .date)
                    Button("恢复") { model.manage(.workspaceRestore, restoring: item) }
                }
            }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("选择专用目录") { model.choose() }
                if let url = model.directory {
                    Text(verbatim: url.path).lineLimit(1).truncationMode(.middle)
                    Spacer(); Button("撤销授权") { model.revoke() }
                }
            }
            Text(model.notice).foregroundStyle(.secondary)
            quotaControls
            if model.directory != nil {
                manualManagement
            }
        }.padding(.vertical, 8).disabled(model.managing)
    }
}
