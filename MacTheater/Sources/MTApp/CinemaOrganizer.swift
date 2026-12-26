// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI

@MainActor final class CinemaOrganizer: ObservableObject {
    private struct Selection: Codable {
        let source, target: LocalArchive.Root
        var automaticSince: Date?
    }
    private let config: URL
    private let journal: ArchiveJournal
    private var selection: Selection?
    private var planner = ArchivePlanner()
    private weak var downloads: CinemaDownloadAdapter?
    private var worker, resample: Task<Void, Never>?
    private let scheduler: ArchiveScanScheduler
    private var scanError = false
    @Published private(set) var nasPreview: NASArchivePlan?
    private var observer: NSObjectProtocol?
    private var queued = false, game = false
    private var choices: [ArchivePlanner.Source: [String]] = [:]
    private var automatic = Set<ArchivePlanner.Source>()
    private var known: Set<ArchivePlanner.Source>?
    @Published private(set) var plans: [ArchivePlanner.Plan] = []
    @Published private(set) var folders: [[String]] = []
    @Published private(set) var status = "选择当前下载根和不同的归档根，先预览再复制。"
    @Published private(set) var busy = false
    @Published private(set) var enabled = false
    @Published private(set) var configured = false
    @Published var confirmation = false
    var destination: String { selection?.target.url.path ?? "未授权" }
    var source: String { selection?.source.url.path ?? downloads?.directory ?? "未设置" }
    private var archive: LocalArchive? {
        guard let selection else { return nil }
        return try? LocalArchive(source: selection.source, destination: selection.target, quota: 64 << 30)
    }
    init(directory: URL) {
        scheduler = ArchiveScanScheduler(file: directory.appendingPathComponent("scan-schedule.json"))
        config = directory.appendingPathComponent("roots.json")
        journal = ArchiveJournal(directory: directory.appendingPathComponent("receipts"))
        if let bytes = try? Data(contentsOf: config), let stored = try? JSONDecoder().decode(Selection.self, from: bytes) {
            selection = stored; configured = true; enabled = stored.automaticSince != nil
            status = "上次授权已加载，等待核对。"
        }
    }
    func attach(_ downloads: CinemaDownloadAdapter) {
        self.downloads = downloads
        downloads.archiveChanged = { [weak self] in self?.scheduler.request() }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduler.wake() }
        }
        do {
            try scheduler.start(enabled: enabled) { [weak self] in
                guard let self, self.enabled, !self.game else { return }
                if let current = self.worker { await current.value }
                try Task.checkCancellation()
                guard !self.game, self.enabled, !self.busy else { return }
                self.scan(previewOnly: true)
                await self.worker?.value
                try Task.checkCancellation()
                if self.scanError { throw LocalArchive.Issue.io }
                if self.plans.contains(where: { $0.automatic && self.automatic.contains($0.source) }) {
                    self.schedule()
                }
            }
        } catch { enabled = false; status = "计划存储不可用，已暂停自动扫描。" }
    }
    func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer); self.observer = nil }
        scheduler.stop(); cancel(); downloads?.archiveChanged = nil
    }
    func setGame(_ active: Bool) {
        game = active
        if active { cancel(); status = "游戏期间暂停整理。" } else { schedule() }
    }
    func cancel() {
        scheduler.cancel(); queued = false; resample?.cancel(); resample = nil; worker?.cancel()
    }
    private func save(_ next: Selection?) throws {
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: config, options: .atomic)
        selection = next; configured = next != nil; enabled = next?.automaticSince != nil
        nasPreview = nil
        plans = []; folders = []; planner = ArchivePlanner(); choices = [:]; known = nil; automatic = []
        do { try scheduler.setEnabled(enabled) } catch { enabled = false; throw error }
    }
    func revoke() {
        cancel()
        do { try save(nil); status = "已撤销整理授权；原件和已归档文件均保留。" }
        catch { enabled = false; status = "未能保存撤销，已暂停本次自动整理。请检查权限再重试。" }
    }
    func chooseTarget() {
        guard let downloads, !busy, !game else { return }
        let picker = NSOpenPanel(); picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.canCreateDirectories = true; picker.allowsMultipleSelection = false
        picker.message = "允许读取当前 BT 下载目录中已完成的文件，并向所选目录中的已有文件夹新增副本。不会移动或清理原件。"
        picker.prompt = "授权并预览"
        guard picker.runModal() == .OK, let url = picker.url, !busy else { return }
        do {
            let source = try LocalArchive.Root(URL(fileURLWithPath: downloads.directory, isDirectory: true))
            let target = try LocalArchive.Root(url)
            _ = try LocalArchive(source: source, destination: target, quota: 64 << 30)
            cancel(); try save(.init(source: source, target: target)); scan()
        } catch { status = "请选择两个不重叠的本地目录，不支持链接或网络卷。" }
    }
    func setAutomatic(_ active: Bool) {
        guard var next = selection, !busy else { return }
        next.automaticSince = active ? Date() : nil
        do { cancel(); try save(next); scan() }
        catch { status = "未能保存自动整理设置。" }
    }
    func choose(_ folder: [String]?, for plan: ArchivePlanner.Plan) {
        guard !busy else { return }
        choices[plan.source] = folder
        automatic.remove(plan.source)
        scan()
    }
    private func schedule() {
        guard enabled && !game else { return }
        if busy { queued = true } else { scan() }
    }
    private func later() {
        guard resample == nil else { return }
        resample = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(31)) } catch { return }
            self?.resample = nil
            guard let self else { return }
            if self.busy { self.queued = true } else { self.scan() }
        }
    }
    func previewNAS(_ row: ArchivePlanner.Plan) {
        guard !busy, !game, row.stable, let archive, let folder = row.folder, let downloads else { return }
        busy = true; nasPreview = nil; status = "正在本机计算摘要，不会连接 NAS…"
        worker = Task { @MainActor in
            defer {
                worker = nil; busy = false
                if queued { queued = false; scan() }
            }
            do {
                guard try await downloads.archiveSources(in: archive.source).contains(row.source),
                      try archive.source.inspect(row.item.path) == row.item else { throw LocalArchive.Issue.changed }
                let plan = try await NASArchiveBridge.preview(root: archive.source, path: row.item.path, directory: folder)
                try Task.checkCancellation()
                guard plan.generation == selection?.source.generation,
                      try archive.source.inspect(row.item.path) == row.item else { throw LocalArchive.Issue.changed }
                nasPreview = plan; status = "仅预览：使用本地匹配的相对目录，不代表 NAS 已授权或存在该目录。"
            } catch { status = "未生成计划：操作取消、源文件改变或权限不可用。" }
        }
    }
    func scan(copy requested: Set<String> = [], previewOnly: Bool = false) {
        scanError = true
        guard !busy, !game, let downloads, let archive else { return }
        guard archive.source.url.path == downloads.directory else {
            status = "下载位置已变化，请重新授权。"; return
        }
        busy = true; status = "正在核对已完成任务…"
        let journal = journal
        worker = Task { @MainActor in
            defer {
                busy = false; worker = nil
                if queued { queued = false; scan() }
            }
            do {
                let sources = try await downloads.archiveSources(in: archive.source)
                try Task.checkCancellation()
                let live = Set(sources)
                if enabled, let known, let since = selection?.automaticSince {
                    automatic.formUnion(live.subtracting(known).filter { ($0.completedAt ?? .distantPast) > since })
                }
                automatic.formIntersection(live); known = live
                let previous = planner, selections = choices
                let scanning = Task.detached(priority: .utility) {
                    var next = previous
                    let rows = try next.scan(archive, files: sources, journal: journal, choices: selections)
                    return (next, rows)
                }
                let (next, rows) = try await withTaskCancellationHandler { try await scanning.value } onCancel: { scanning.cancel() }
                try Task.checkCancellation()
                planner = next; folders = next.folders; plans = rows
                scanError = false
                if rows.contains(where: { !$0.stable }) { later() }
                let batch = rows.filter { row in
                    !previewOnly && row.ready && (requested.contains(row.id) || (enabled && row.automatic && automatic.contains(row.source) && choices[row.source] == nil))
                }
                guard !batch.isEmpty else {
                    status = "共 \(rows.count) 项，\(rows.filter(\.ready).count) 项可复制，跳过 \(next.skipped) 项。原件全部保留。"
                    return
                }
                var remaining: Int64 = 128 << 30
                guard batch.count <= 100 else { throw LocalArchive.Issue.quota }
                for row in batch {
                    guard row.item.bytes <= remaining else { throw LocalArchive.Issue.quota }
                    remaining -= row.item.bytes
                }
                for (i, row) in batch.enumerated() {
                    try Task.checkCancellation()
                    guard !game, downloads.directory == archive.source.url.path,
                          try await downloads.archiveSources(in: archive.source).contains(row.source) else { throw LocalArchive.Issue.changed }
                    try Task.checkCancellation()
                    status = "复制与校验 \(i + 1) / \(batch.count) · \(row.name)"
                    let copying = Task.detached(priority: .utility) {
                        try journal.commit(row, archive: archive, authorized: { !Task.isCancelled })
                    }
                    do { try await withTaskCancellationHandler { try await copying.value } onCancel: { copying.cancel() } }
                    catch {
                        if Task.isCancelled { throw CancellationError() }
                        guard (try? journal.state(row.id)) != nil else {
                            automatic.remove(row.source)
                            status = "归档未提交，请检查记录目录或其他实例是否正在写入。"
                            return
                        }
                    }
                    try Task.checkCancellation()
                    automatic.remove(row.source)
                }
                queued = true
            } catch is CancellationError { status = "已停止，已提交的副本保留。" }
            catch LocalArchive.Issue.quota { status = "超过上限：最多 5000 个来源、4000 个目录，单批 100 项 / 128 GiB。" }
            catch { status = "暂时无法核对下载清单或目录，请检查下载引擎及目录授权。" }
        }
    }
}

struct OrganizerView: View {
    @ObservedObject var model: CinemaOrganizer
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("来源：\(model.source)").lineLimit(1).truncationMode(.middle)
            Text("目标：\(model.destination)").lineLimit(1).truncationMode(.middle)
            HStack {
                Button("选归档根并预览") { model.chooseTarget() }.disabled(model.busy)
                Button("刷新计划") { model.scan() }.disabled(!model.configured || model.busy)
                Button("撤销授权") { model.revoke() }.disabled(!model.configured)
                if model.busy { ProgressView().controlSize(.small); Button("停止") { model.cancel() } }
            }
            Toggle("仅自动复制新完成且唯一匹配的影片和字幕", isOn: Binding(get: { model.enabled }, set: { active in
                if active { model.confirmation = true } else { model.setAutomatic(false) }
            })).disabled(!model.configured || model.busy)
            Text("只新增副本，保留原件。电影目录示例：星海 (2022)；剧集：远航 / Season 02。")
                .font(.callout).foregroundStyle(.secondary)
            Text(model.status).font(.callout)
            if let preview = model.nasPreview {
                GroupBox("NAS 计划 · 只读预览，不上传") {
                    Text(verbatim: preview.target.joined(separator: "/") + " · \(preview.bytes) 字节\nSHA-256：" + preview.sha256)
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            List(model.plans) { plan in
                HStack {
                    VStack(alignment: .leading) {
                        Text(verbatim: plan.name).lineLimit(1).truncationMode(.middle)
                        Text(plan.status).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu(plan.folder?.joined(separator: " / ") ?? "选择目标") {
                        Button("重新匹配") { model.choose(nil, for: plan) }
                        ForEach(model.folders, id: \.self) { folder in
                            Button(folder.joined(separator: " / ")) { model.choose(folder, for: plan) }
                        }
                    }.frame(maxWidth: 240)
                    Button("NAS 预览") { model.previewNAS(plan) }.disabled(!plan.stable || plan.folder == nil)
                    Button(plan.state == .intent ? "核对并补复制" : "复制") { model.scan(copy: [plan.id]) }
                        .disabled(!plan.ready)
                }.disabled(model.busy).padding(.vertical, 4)
            }
        }.alert("启用自动复制？", isPresented: $model.confirmation) {
            Button("启用") { model.setAutomatic(true) }; Button("取消", role: .cancel) {}
        } message: { Text("先建立已有文件基线。以后只复制新完成且唯一匹配的文件。每 15 分钟补扫，不删除原件。") }
    }
}
