// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaLocalFiles.swift · 责任: 本地文件授权适配、目录浏览、图片读取与本地播放续播
import AppKit
import ContractKit
import CoreKit
import CryptoKit
import Foundation
import M04Storage
import M07Player
import M13Shell

/// Connects the M04 record to the shell protocol. All paths crossing the shell boundary are
/// canonicalized inside M04; the UI only displays what the store confirmed.
@MainActor final class CinemaLocalFileAccess: MTLocalFileAccessControlling {
    let store: M04LocalFileAccess
    /// 外置卷自动只读协调器：本地文件页打开前 refresh，卷拔掉后只撤销「自动添加」的只读授权。
    let externalVolumes: M04ExternalVolumeAccess
    /// 最近一次外置卷 refresh 的结果（页面起始目录与降级诊断用）。
    private(set) var lastVolumeRefresh: M04ExternalVolumeAccess.RefreshResult?

    init(store: M04LocalFileAccess) {
        self.store = store
        self.externalVolumes = M04ExternalVolumeAccess(store: store)
        configureMediaMap()
    }

    /// 测试/预览注入点：显式传入协调器（可注入固定卷列表），生产装配不需要。
    init(store: M04LocalFileAccess, externalVolumes: M04ExternalVolumeAccess) {
        self.store = store
        self.externalVolumes = externalVolumes
        configureMediaMap()
    }

    /// 1.5.0.20：本地目录授权接入共享媒体地图（与 NAS 同图、同搜索、同本地优先播放）。
    private func configureMediaMap() {
        let center = MediaMapCenter.shared
        let store = self.store
        center.localGrants = { [weak self] in self?.grants.map(\.path) }
        center.localCanRead = { [store] path in store.canRead(path) }
        // 应用启动即检查：旧已有本地授权但无地图/地图超过 7 天 → 立刻补刷；之后每 7 天自动刷新。
        if !CommandLine.arguments.contains("--mock") { center.startWeeklyMaintenance() }
    }

    var grants: [MTLocalFileGrant] {
        store.grants().map { .init(path: $0.path, mode: $0.mode == .readWrite ? .readWrite : .readOnly,
                                   grantedAt: $0.grantedAt) }
    }

    func grantAll(_ mode: MTLocalFileMode) throws {
        _ = try store.grantAll(mode: mode == .readWrite ? .readWrite : .readOnly)
        MediaMapCenter.shared.localGrantsDidChange()
    }

    func grant(path: String, mode: MTLocalFileMode) throws {
        _ = try store.grant(path: path, mode: mode == .readWrite ? .readWrite : .readOnly)
        MediaMapCenter.shared.localGrantsDidChange()
    }

    func revoke(path: String) throws {
        _ = try store.revoke(path: path)
        MediaMapCenter.shared.localGrantsDidChange()
    }
    func canRead(_ path: String) -> Bool { store.canRead(path) }
    func canWrite(_ path: String) -> Bool { store.canWrite(path) }
    /// 外壳的「刷新授权列表」也触发一次外置卷扫描：插入的磁盘无需先打开本地文件页就会出现在列表里。
    /// 页面打开路径仍由 `CinemaLocalFilePageFactory.make` 负责；这里只是给设置页一个同步入口。
    func reload() { _ = refreshExternalVolumes() }

    /// 打开本地文件页前调用：识别当前挂载的外置卷，自动补「只读」授权并清理已拔掉卷的自动授权。
    /// 永不抛错；登记表损坏/不可写等降级信息在结果的 `error` 里，页面仍应打开。
    @discardableResult
    func refreshExternalVolumes() -> M04ExternalVolumeAccess.RefreshResult {
        let before = store.grants()
        let result = externalVolumes.refresh()
        lastVolumeRefresh = result
        // 外置卷插入/拔出会自动补/撤只读授权：授权集合变化时刷新本地地图条目。
        if store.grants() != before { MediaMapCenter.shared.localGrantsDidChange() }
        return result
    }
}

/// Local file page assembly. Mirrors FilePageFactory but never contacts M05/M06 and never treats
/// a missing share name as a NAS source.
@MainActor enum CinemaLocalFilePageFactory {
    nonisolated static let rootURI = "local://"

    /// - Parameter rootPath: AI 本地优先播放传入的授权根路径（地图条目的 rootURI 对应路径）；
    ///   nil = 首页「本地文件」正常入口（授权根/外置卷列表）。传入时会再次核对授权，撤销即拒绝。
    static func make(access: CinemaLocalFileAccess, rootPath: String? = nil) throws -> MTFilePage {
        // 进入本地文件页 / 应用首次进入：已授权但无地图或地图过期时补刷（后台，不阻塞）。
        MediaMapCenter.shared.ensureFreshOnEntry()
        // 进入页面前先识别当前挂载的外置卷：自动补只读授权、清理已拔掉卷的自动授权。
        // 降级失败不阻断打开，只记录诊断（不含路径）。
        let external = access.refreshExternalVolumes()
        if let error = external.error {
            FileHandle.standardError.write(Data(("本地文件页：外置卷降级 — " + error + "\n").utf8))
        }
        let grants = access.grants
        guard !grants.isEmpty else { throw MTLocalFilePageError.noGrantedRoot }
        // 只要当前有外置卷，就从卷列表进入：根列表会显式列出每个设备的卷名（含被更宽授权覆盖的），
        // 让用户看到所有外接设备，而不是直接钻进唯一授权目录；没有外置卷时保持原有行为。
        let startURI: String
        if let rootPath {
            guard rootPath.hasPrefix("/"), access.canRead(rootPath) else {
                throw MTLocalFilePageError.rootNotAuthorized
            }
            startURI = URL(fileURLWithPath: rootPath).absoluteString
        } else if external.hasVolumes {
            startURI = rootURI
        } else if grants.count == 1, grants[0].path != "/" {
            startURI = URL(fileURLWithPath: grants[0].path).absoluteString
        } else {
            startURI = rootURI
        }
        let cinema = try CinemaAppAudio.make(nasClient: MTServiceClient(endpoint: .nas, maxRetries: 0))
        let player = cinema.player
        let progress = LocalPlaybackStore()
        let store = access.store
        // 本页根列表在打开时确定：之后其它页面/设置刷新卷列表也不影响这一页看到的外接设备。
        let volumeRows = M04ExternalVolumeAccess.rootVolumeRows(volumes: external.volumes,
                                                                grants: store.grants())
        return MTFilePage(
            rootURI: startURI, shareName: "", videoView: cinema.surface, player: player,
            browse: { uri in try browse(uri, access: access, volumeRows: volumeRows) },
            resolve: { uri, size, mtime in progress.resolve(uri: uri, sizeBytes: size, mtime: mtime) },
            save: { snapshot in try progress.save(snapshot) },
            pauseAndCapture: { await player.pauseAndCapture() },
            stopAndCapture: { await player.stopAndCapture() },
            subscribe: { AsyncThrowingStream { _ in } },
            confirm: { [] },
            forward: { _ in },
            loadImage: { uri in try loadImage(uri, store: store) },
            local: true, title: "本地文件",
            localPermit: { uri in
                guard let path = Self.filePath(uri) else { return false }
                return store.canRead(path)
            })
    }

    nonisolated private static func filePath(_ uri: String) -> String? {
        if uri == rootURI { return nil }
        guard let url = URL(string: uri), url.isFileURL else { return nil }
        return url.path
    }

    /// 根列表 = 用户授权目录 + 打开页面时挂载的外置卷。
    /// 外置卷无论是否由 refresh 自动补了授权都显式列出（用卷名），只读的在名字后标注；
    /// 若已有挂载点完全相同的授权，则用卷行替换那条授权行，避免同一设备出现两行。
    private static func rootEntries(access: CinemaLocalFileAccess,
                                    volumeRows: [M04ExternalVolumeAccess.RootVolumeRow]) -> [MTBrowseEntry] {
        let grants = access.grants
        let volumeGrantPaths = Set(volumeRows.compactMap(\.matchingGrantPath))
        var entries: [MTBrowseEntry] = []
        for grant in grants where !volumeGrantPaths.contains(grant.path) {
            guard grant.path.hasPrefix("/") else { continue }
            let url = URL(fileURLWithPath: grant.path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: grant.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            entries.append(MTBrowseEntry(name: grant.path == "/" ? "全部本地文件" : grant.displayName,
                                         path: url.absoluteString, localPath: grant.path,
                                         sizeBytes: 0, mtime: values?.contentModificationDate ?? .distantPast,
                                         isDir: true, readable: true, writable: grant.mode.isWritable))
        }
        for row in volumeRows {
            let url = URL(fileURLWithPath: row.path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: row.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { continue }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            entries.append(MTBrowseEntry(
                name: row.isWritable ? row.displayName : row.displayName + "（只读）",
                path: url.absoluteString, localPath: row.path,
                sizeBytes: 0, mtime: values?.contentModificationDate ?? .distantPast,
                isDir: true, readable: true, writable: row.isWritable))
        }
        return entries.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func browse(_ uri: String, access: CinemaLocalFileAccess,
                               volumeRows: [M04ExternalVolumeAccess.RootVolumeRow]) throws -> [MTBrowseEntry] {
        if uri == rootURI { return rootEntries(access: access, volumeRows: volumeRows) }
        guard let path = filePath(uri), access.canRead(path), let url = URL(string: uri) else { return [] }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return []
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey, .isSymbolicLinkKey]
        let children = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants])
        guard children.count <= 50_000 else { return [] }
        var entries: [MTBrowseEntry] = []
        entries.reserveCapacity(children.count)
        for child in children {
            let resolved = child.resolvingSymlinksInPath()
            let childPath = resolved.path
            guard access.canRead(childPath) else { continue }
            guard let values = try? resolved.resourceValues(forKeys: Set(keys)) else { continue }
            let isDir = values.isDirectory == true
            let isFile = values.isRegularFile == true
            guard isDir || isFile else { continue }
            let writable = access.canWrite(childPath)
            entries.append(MTBrowseEntry(
                name: child.lastPathComponent, path: resolved.absoluteString, localPath: childPath,
                sizeBytes: Int64(values.fileSize ?? 0),
                mtime: values.contentModificationDate ?? .distantPast,
                isDir: isDir, readable: true, writable: writable))
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private nonisolated static func loadImage(_ uri: String, store: M04LocalFileAccess) throws -> Data {
        guard let path = filePath(uri), store.canRead(path) else {
            throw ImageReaderError.sourceUnavailable
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard store.canRead(resolved.path) else { throw ImageReaderError.sourceUnavailable }
        let values = try resolved.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize else {
            throw ImageReaderError.sourceUnavailable
        }
        let limit = ImageReaderConfig.defaultMaxSourceBytes
        guard size <= limit else { throw ImageReaderError.tooLarge(bytes: size) }
        return try Data(contentsOf: resolved, options: [.mappedIfSafe])
    }
}

/// Lightweight local resume-position store. Media IDs are content-addressed by path + size + mtime
/// so replacing a file does not silently resume the previous film at the old position.
@MainActor final class LocalPlaybackStore {
    private struct Entry: Codable, Sendable {
        var positionMs: Int64
        var durationMs: Int64
        var sizeBytes: Int64
        var mtime: Date
        var savedAt: Date
    }
    private struct Record: Codable, Sendable { var version = 1; var entries: [String: Entry] }

    private let fileURL: URL
    private var entries: [String: Entry]

    init(fileURL: URL? = nil) {
        let base = DevelopmentChannel.support.appendingPathComponent("LocalPlayback", isDirectory: true)
        self.fileURL = fileURL ?? base.appendingPathComponent("progress.json")
        if let data = try? Data(contentsOf: self.fileURL),
           let record = try? JSONDecoder().decode(Record.self, from: data) {
            entries = record.entries
        } else { entries = [:] }
    }

    func resolve(uri: String, sizeBytes: Int64, mtime: Date) -> MTMediaItem {
        let url = URL(string: uri)
        let path = url?.path ?? uri
        let id = Self.identifier(path: path, sizeBytes: sizeBytes, mtime: mtime)
        let saved = entries[id]
        let valid = saved.map { $0.sizeBytes == sizeBytes && abs($0.mtime.timeIntervalSince(mtime)) < 1 } ?? false
        if saved == nil || !valid {
            // Remember the fingerprint at open; `save` then only has to move the position.
            entries[id] = Entry(positionMs: 0, durationMs: 0, sizeBytes: sizeBytes, mtime: mtime, savedAt: Date())
            try? persist()
        }
        let title = url?.lastPathComponent ?? (path as NSString).lastPathComponent
        return MTMediaItem(id: id, title: title, kind: .movie, sizeBytes: sizeBytes,
                           provider: .local, uri: uri,
                           fingerprint: .init(size: sizeBytes, headSha256: "", tailSha256: ""),
                           positionMs: valid ? max(0, saved?.positionMs ?? 0) : 0)
    }

    func save(_ snapshot: MTPlaybackSnapshot) throws {
        guard !snapshot.itemId.isEmpty else { return }
        let entry = Entry(positionMs: max(0, snapshot.positionMs), durationMs: max(0, snapshot.durationMs),
                          sizeBytes: 0, mtime: .distantPast, savedAt: Date())
        // Preserve the fingerprint recorded at open when only the position changed.
        if var old = entries[snapshot.itemId] {
            old.positionMs = entry.positionMs; old.durationMs = entry.durationMs; old.savedAt = entry.savedAt
            entries[snapshot.itemId] = old
        } else {
            entries[snapshot.itemId] = entry
        }
        if entries.count > 500 {
            let keep = entries.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(500)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        try persist()
    }

    private func persist() throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Record(entries: entries))
        try data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private static func identifier(path: String, sizeBytes: Int64, mtime: Date) -> String {
        var data = Data(path.utf8)
        data.append(Data("|\(sizeBytes)|\(mtime.timeIntervalSince1970)".utf8))
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "local." + digest.prefix(32)
    }
}
