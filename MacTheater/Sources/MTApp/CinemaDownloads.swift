// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaDownloads.swift · 责任: M10 BT 引擎与 M13 下载页/管理页之间的宿主适配
import AppKit
import ContractKit
import CoreKit
import Foundation
import M10Download
import M13Shell

/// Host adapter: the engine writes only inside its own staging directory or a folder the local
/// authorization record explicitly marked read-write. The adapter keeps the engine alive while
/// the cinema page closes; "stop" only detaches the observer.
@MainActor final class CinemaDownloadAdapter: MTDownloadControlling {
    static let stagingDefaultsKey = "download.stagingDirectory"
    private static let seedCleanupKey = "download.removeCompletedSeedFiles"
    private static let managedSeedsKey = "download.managedSeedSources.v1"
    private let managedSeeds: CinemaManagedSeeds
    private var seedSources: [String: [CinemaManagedSeeds.Seed]] = [:]
    private var cleanupRetryAfter = Date.distantPast
    private let access: CinemaLocalFileAccess?
    private let defaults: UserDefaults
    private let engine: BTDownloadEngine?
    private var cache: [MTDownloadTaskView] = []
    private(set) var directory: String
    private var observation: Task<Void, Never>?
    private var started = false
    var onChange: (() -> Void)?
    var archiveChanged: (() -> Void)?
    private var completedIDs = Set<String>()

    func archiveSources(in root: LocalArchive.Root) async throws -> [ArchivePlanner.Source] {
        guard let engine, started else { throw LocalArchive.Issue.io }
        let tasks = await engine.snapshot()
        var output: [ArchivePlanner.Source] = []
        for task in tasks where task.completedAt != nil && task.error == nil {
            try Task.checkCancellation()
            guard let layout = await engine.completedLayout(for: task.id),
                  layout.saveRoot.standardizedFileURL.path == root.url.path else { continue }
            let prefix = root.url.pathComponents
            for file in layout.files where file.url.pathComponents.starts(with: prefix) {
                guard output.count < 5000 else { throw LocalArchive.Issue.quota }
                output.append(.init(task: task.id, path: Array(file.url.pathComponents.dropFirst(prefix.count)), bytes: file.length, completedAt: task.completedAt))
            }
        }
        return output
    }

    var downloadDirectory: String { directory }

    init(access: CinemaLocalFileAccess?, seedDirectory: URL) {
        self.access = access
        managedSeeds = CinemaManagedSeeds(directory: seedDirectory)
        let defaults = UserDefaults(suiteName: DevelopmentChannel.suite("MacTheater.Downloads")) ?? .standard
        self.defaults = defaults
        let support = DevelopmentChannel.support
        let staging = support.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let saved = defaults.string(forKey: Self.stagingDefaultsKey).flatMap { path -> String? in
            guard path.hasPrefix("/") else { return nil }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            return path
        }
        directory = saved ?? staging.path
        let configuration = BTDownloadEngine.Configuration(
            saveDirectory: URL(fileURLWithPath: directory), listenPort: 0, maxPeers: 40)
        let state = support.appendingPathComponent("Downloads/state.json")
        engine = try? BTDownloadEngine(configuration: configuration, stateFileURL: state)
        if engine == nil { cache = [] }
        // Do not open the BT listener on a fresh launch with no saved work. Only resume from a
        // previous task list; otherwise start when the user opens the download page/management.
        if let savedSources = defaults.data(forKey: Self.managedSeedsKey),
           let decoded = try? JSONDecoder().decode([String: [CinemaManagedSeeds.Seed]].self, from: savedSources) {
            seedSources = decoded
        }
        if let persisted = try? M10StateStore.load(from: state), !persisted.tasks.isEmpty {
            Task { [weak self] in await self?.bootstrap() }
        }
    }

    private func bootstrap() async {
        guard let engine else { return }
        do { try await engine.start() } catch {
            cache = []; onChange?()
            return
        }
        started = true
        await observe(engine)
        await refresh()
    }

    func start() async {
        guard !started else { return }
        guard let engine else { return }
        do { try await engine.start() } catch {
            cache = []; return
        }
        started = true
        await observe(engine)
        await refresh()
    }

    private func ensureStarted() async {
        if !started { await start() }
    }

    private func observe(_ engine: BTDownloadEngine) async {
        guard observation == nil else { return }
        let stream = await engine.events()
        observation = Task { @MainActor [weak self] in
            for await tasks in stream {
                guard let self, !Task.isCancelled else { return }
                self.apply(tasks)
                self.onChange?()
            }
        }
    }

    /// The engine and completion observer keep running after leaving the cinema download page.
    /// The page releases its own callback; cleanup must still see completion events.
    func stop() async {}

    func snapshot() -> [MTDownloadTaskView] { cache }

    func refresh() async {
        guard let engine else { return }
        apply(await engine.snapshot())
        onChange?()
    }

    private func apply(_ tasks: [MTDownloadTask]) {
        let complete = Set(tasks.filter { $0.completedAt != nil && $0.error == nil }.map(\.id))
        if complete != completedIDs { completedIDs = complete; archiveChanged?() }
        cache = tasks.sorted {
            $0.addedAt == $1.addedAt ? $0.id < $1.id : $0.addedAt > $1.addedAt
        }.map(Self.view)
        cleanCompletedSeeds(tasks)
    }

    var removeCompletedSeedFiles: Bool { defaults.bool(forKey: Self.seedCleanupKey) }

    func setRemoveCompletedSeedFiles(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.seedCleanupKey)
        cleanupRetryAfter = .distantPast
        onChange?()
        if enabled { Task { [weak self] in await self?.refresh() } }
    }

    private func saveSeedSources() {
        if let data = try? JSONEncoder().encode(seedSources) { defaults.set(data, forKey: Self.managedSeedsKey) }
    }

    private func cleanCompletedSeeds(_ tasks: [MTDownloadTask]) {
        guard removeCompletedSeedFiles, !seedSources.isEmpty, Date() >= cleanupRetryAfter else { return }
        var changed = false
        for task in tasks where task.completedAt != nil && task.sizeBytes > 0 && task.downloadedBytes >= task.sizeBytes {
            guard let seeds = seedSources[task.id] else { continue }
            let remaining = seeds.filter { !managedSeeds.removeOriginal($0) }
            if remaining != seeds {
                if remaining.isEmpty { seedSources.removeValue(forKey: task.id) }
                else { seedSources[task.id] = remaining }
                changed = true
            }
            if !remaining.isEmpty { cleanupRetryAfter = Date().addingTimeInterval(20) }
        }
        if changed { saveSeedSources() }
    }

    private static func view(_ task: MTDownloadTask) -> MTDownloadTaskView {
        let progress: Double = task.sizeBytes > 0
            ? min(1, max(0, Double(task.downloadedBytes) / Double(task.sizeBytes))) : 0
        let stateText: String = switch task.state {
        case .queued: "排队中"
        case .downloading: "下载中"
        case .seeding: "做种中"
        case .pendingMigrate: "已完成（待整理）"
        case .migrating: "整理中"
        case .migrated: "已完成"
        case .paused: "已暂停"
        case .failed: "失败"
        }
        return .init(id: task.id, name: task.name, progress: progress, sizeBytes: task.sizeBytes,
                     downloadedBytes: task.downloadedBytes, rateBytesPerSecond: task.rateBps,
                     stateText: stateText,
                     isActive: task.state == .downloading || task.state == .seeding,
                     isPaused: task.state == .paused || task.state == .queued,
                     isSeeding: task.state == .seeding,
                     isFinished: task.state == .seeding || task.state == .pendingMigrate || task.state == .migrated,
                     errorText: task.error?.message)
    }

    func pause(id: String) async {
        await ensureStarted()
        guard let engine else { return }
        await engine.pause(id: id); await refresh()
    }

    func resume(id: String) async {
        await ensureStarted()
        guard let engine else { return }
        await engine.resume(id: id); await refresh()
    }

    func remove(id: String, deleteFiles: Bool) async {
        await ensureStarted()
        guard let engine else { return }
        await engine.remove(id: id, deleteFiles: deleteFiles)
        if seedSources.removeValue(forKey: id) != nil { saveSeedSources() }
        await refresh()
    }

    func addManagedTorrentFile(_ url: URL) async throws {
        await ensureStarted()
        guard let engine else { throw DownloadAdapterError.unavailable }
        let store = managedSeeds
        let (data, seed): (Data, CinemaManagedSeeds.Seed)
        do { (data, seed) = try await Task.detached(priority: .userInitiated) { try store.read(url) }.value }
        catch { throw DownloadAdapterError.invalidTorrent }
        let id = try await engine.addTorrentData(data, name: seed.name)
        var sources = seedSources[id] ?? []
        if !sources.contains(seed) {
            // Different files with the same info hash can map to the same BT task.
            sources.removeAll { $0.name == seed.name }
            if sources.count < 128 { sources.append(seed) }
            seedSources[id] = sources
            saveSeedSources()
        }
        await refresh()
    }

    func addTorrentFile(_ url: URL) async throws {
        if managedSeeds.owns(url) { try await addManagedTorrentFile(url); return }
        await ensureStarted()
        guard let engine else { throw DownloadAdapterError.unavailable }
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 <= 32 * 1024 * 1024 }) == true else {
            throw DownloadAdapterError.invalidTorrent
        }
        _ = try await engine.addTorrentFile(url)
        await refresh()
    }

    func addTorrentData(_ data: Data, name: String) async throws {
        await ensureStarted()
        guard let engine else { throw DownloadAdapterError.unavailable }
        _ = try await engine.addTorrentData(data, name: name)
        await refresh()
    }

    func addMagnet(_ text: String) async throws {
        await ensureStarted()
        guard let engine else { throw DownloadAdapterError.unavailable }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.lowercased().hasPrefix("magnet:?"), value.utf8.count <= 32 * 1024 else {
            throw DownloadAdapterError.invalidMagnet
        }
        _ = try await engine.addMagnet(value)
        await refresh()
    }

    func setPausedAll(_ paused: Bool) async {
        guard let engine else { return }
        await engine.setPausedAll(paused); await refresh()
    }

    func setDownloadDirectory(_ path: String) async throws {
        await ensureStarted()
        guard let engine else { throw DownloadAdapterError.unavailable }
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        // Only the app-owned staging directory is writable without a broad grant. Everything else
        // must be covered by an explicit local read-write authorization.
        let staging = DevelopmentChannel.support.appendingPathComponent("Downloads", isDirectory: true)
            .resolvingSymlinksInPath().path
        let allowed = resolved.path == staging || access?.canWrite(resolved.path) == true
        guard allowed else { throw DownloadAdapterError.notWritable }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DownloadAdapterError.invalidDirectory
        }
        try await engine.setSaveDirectory(resolved)
        directory = resolved.path
        defaults.set(resolved.path, forKey: Self.stagingDefaultsKey)
        await refresh()
    }
}

private enum DownloadAdapterError: Error, LocalizedError {
    case unavailable, invalidTorrent, invalidMagnet, invalidDirectory, notWritable
    var errorDescription: String? {
        switch self {
        case .unavailable: "BT 下载引擎未启动。"
        case .invalidTorrent: "种子文件无法读取或超过 32 MB。"
        case .invalidMagnet: "磁力链接格式不正确。"
        case .invalidDirectory: "暂存目录不存在或不是文件夹。"
        case .notWritable: "该目录没有本地读写授权。请先在管理窗口 →「本地文件授权」中授权，或使用默认暂存目录。"
        }
    }
}
