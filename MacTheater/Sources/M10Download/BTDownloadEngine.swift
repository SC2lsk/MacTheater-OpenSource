// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: BTDownloadEngine.swift · 责任: 本机 BitTorrent 下载/做种引擎的公开 facade 与 runtime
//
// 能力边界（明确声明，不伪造）：
// - 已实现：.torrent（bencode/metainfo/单文件/多文件/piece SHA1）、HTTP(S) tracker（compact/dict peers、
//   announce-list）、TCP peer wire（handshake/bitfield/have/interested/unchoke/request/piece/keepalive、
//   以及 BEP10/BEP9 扩展握手与 ut_metadata）、磁力链接（btih + tr，通过 ut_metadata 取 metadata）、
//   pause/resume/remove、状态持久化与重启续传、完成后继续做种并向 peer 供片。
// - 未实现：DHT、UDP tracker、BEP52 v2-only 种子、WebSeed/HTTP 下载、限速。相关入口会返回明确错误。

import ContractKit
import CryptoKit
import Foundation
import Network

public actor BTDownloadEngine {
    public typealias EngineError = M10EngineError

    // MARK: - 公开配置

    public struct Configuration: Sendable {
        /// 新任务的暂存目录（必须是本地可写目录）。
        public var saveDirectory: URL
        /// 0 表示由系统分配临时端口。
        public var listenPort: UInt16
        /// 每个任务最多同时连接的 peer 数（上限 100）。
        public var maxPeers: Int
        /// 监听地址；nil 表示所有网卡。回环测试建议 "127.0.0.1"。
        public var listenHost: String?
        /// 固定 20 字节 peer id；nil 时启动随机生成。
        public var peerID: Data?
        public var connectTimeout: TimeInterval
        public var handshakeTimeout: TimeInterval
        public var trackerTimeout: TimeInterval
        /// announce interval 下限，避免测试 tracker 的 interval=1 造成请求风暴。
        public var announceIntervalFloor: TimeInterval
        /// DHT **未实现**；为 true 时 start() 抛 featureNotSupported。
        public var enableDHT: Bool

        public init(saveDirectory: URL,
                    listenPort: UInt16 = 0,
                    maxPeers: Int = 50,
                    listenHost: String? = nil,
                    peerID: Data? = nil,
                    connectTimeout: TimeInterval = 8,
                    handshakeTimeout: TimeInterval = 10,
                    trackerTimeout: TimeInterval = 10,
                    announceIntervalFloor: TimeInterval = 10,
                    enableDHT: Bool = false) {
            self.saveDirectory = saveDirectory
            self.listenPort = listenPort
            self.maxPeers = maxPeers
            self.listenHost = listenHost
            self.peerID = peerID
            self.connectTimeout = connectTimeout
            self.handshakeTimeout = handshakeTimeout
            self.trackerTimeout = trackerTimeout
            self.announceIntervalFloor = announceIntervalFloor
            self.enableDHT = enableDHT
        }
    }

    public static let dhtSupported = false
    public static let udpTrackerSupported = false
    public static let supportedFeatures: [String] = [
        "bencode-metainfo", "single-file", "multi-file", "piece-sha1",
        "http-tracker", "https-tracker", "compact-peers", "dict-peers", "announce-list",
        "peer-wire", "seeding", "magnet-ut-metadata", "pause-resume", "persistence",
    ]

    // MARK: - 状态

    private let configuration: Configuration
    private let stateFileURL: URL?
    private let eventHub = M10EventHub()
    private let peerID: Data
    private var currentSaveDirectory: URL
    private var listener: NWListener?
    private var listenPort: UInt16 = 0
    private var running = false
    private var stateLease: DownloadStateLease?
    private var starting = false
    private var startupCancelled = false
    private var jobs: [String: M10TorrentJob] = [:]
    private var tickerTask: Task<Void, Never>?
    private var tickCount = 0
    private var persistenceDirty = false
    private var inboundConnections = 0

    // MARK: - Init

    public init(configuration: Configuration, stateFileURL: URL?) throws {
        guard !configuration.saveDirectory.path.isEmpty else {
            throw EngineError.invalidConfiguration("saveDirectory 为空")
        }
        guard configuration.maxPeers > 0 else {
            throw EngineError.invalidConfiguration("maxPeers 必须为正")
        }
        guard configuration.announceIntervalFloor >= 1 else {
            throw EngineError.invalidConfiguration("announceIntervalFloor 必须 ≥ 1 秒")
        }
        if let fixed = configuration.peerID {
            guard fixed.count == 20 else {
                throw EngineError.invalidConfiguration("peerID 必须 20 字节")
            }
        }
        self.configuration = configuration
        self.stateFileURL = stateFileURL
        self.currentSaveDirectory = configuration.saveDirectory.standardizedFileURL
        if let fixed = configuration.peerID {
            self.peerID = fixed
        } else {
            var bytes = [UInt8](Data("-MT1000-".utf8))
            var generator = SystemRandomNumberGenerator()
            while bytes.count < 20 { bytes.append(UInt8(truncatingIfNeeded: generator.next() as UInt64)) }
            self.peerID = Data(bytes.prefix(20))
        }
    }

    // MARK: - 生命周期

    public func start() async throws {
        guard !running else { return }
        guard !starting else { throw EngineError.persistenceFailure("下载引擎正在启动，请稍后重试") }
        guard !configuration.enableDHT else {
            throw EngineError.featureNotSupported("DHT 未实现；Configuration.enableDHT 必须为 false")
        }
        starting = true
        startupCancelled = false
        defer {
            starting = false
            if !running {
                listener?.cancel(); listener = nil; listenPort = 0
                for job in jobs.values { job.storage?.close() }
                stateLease = nil
            }
        }
        // Acquire before restoring jobs (which may create/preallocate files),
        // probing the download folder, or opening a network listener.
        stateLease = try stateFileURL.map { try DownloadStateLease($0) }
        currentSaveDirectory = try StorageResolver.prepareDirectory(configuration.saveDirectory)
        if let lease = stateLease {
            // Another owner may have updated or removed jobs since stop().
            jobs.removeAll()
            let state: M10PersistedState?
            do {
                state = try M10StateStore.load(from: lease.stateURL)
            } catch let error as M10EngineError {
                throw error
            } catch {
                throw EngineError.persistenceFailure("读取下载状态失败：\(error.localizedDescription)")
            }
            if let state {
                do {
                    try restorePersistedState(state)
                } catch let error as M10EngineError {
                    throw error
                } catch {
                    throw EngineError.persistenceFailure("恢复下载状态失败：\(error.localizedDescription)")
                }
            }
        }
        let port: UInt16
        do {
            port = try await startListener()
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw EngineError.networkFailure("监听端口失败：\(error.localizedDescription)")
        }
        try Task.checkCancellation()
        guard !startupCancelled else { throw EngineError.notStarted }
        try stateLease?.validate()
        for job in jobs.values where !job.paused {
            if let storage = job.storage { try storage.reopenIfNeeded() }
        }
        listenPort = port
        running = true
        for job in jobs.values where !job.paused { startJob(job) }
        tickerTask = Task { [weak self] in
            await self?.runTicker()
        }
        persistenceDirty = true
        persistNow()
        publish()
    }

    public func stop() async {
        if starting { startupCancelled = true; listener?.cancel(); return }
        guard running else { return }
        running = false
        tickerTask?.cancel()
        tickerTask = nil
        for job in jobs.values {
            job.sessionID += 1
            job.announceTask?.cancel()
            job.announceTask = nil
            closePeers(job)
            job.assignments.removeAll()
            job.rateBps = 0
        }
        listener?.cancel()
        listener = nil
        listenPort = 0
        persistNow()
        for job in jobs.values { job.storage?.close() }
        stateLease = nil
        publish()
    }

    // MARK: - 查询

    /// 新任务的暂存目录。actor 存储属性，外部读取即 `await engine.saveDirectory`。
    public var saveDirectory: URL { currentSaveDirectory }

    /// 进度/状态变化；1 秒节流（ticker 每秒 publish 一次），每次 push 全量快照。多订阅者互不影响。
    public nonisolated func events() -> AsyncStream<[MTDownloadTask]> {
        eventHub.stream()
    }

    public func snapshot() async -> [MTDownloadTask] {
        snapshotLocked()
    }

    /// The downloaded layout (including collision suffixes), not a directory
    /// walk or a reconstruction from untrusted torrent names. Never grants write access.
    public func completedLayout(for id: String) -> StorageLayout? {
        guard let job = jobs[id], job.error == nil, job.completedAt != nil, job.isComplete(),
              job.totalLength > 0, job.downloadedBytes == job.totalLength,
              job.state == .seeding || job.state == .paused || job.state == .pendingMigrate,
              let layout = job.layout, layout.totalLength == job.totalLength else { return nil }
        return layout
    }

    public func task(id: String) async -> MTDownloadTask? {
        guard let job = jobs[id] else { return nil }
        return M10TaskMapper.snapshot(job)
    }

    /// 磁力任务取回 metadata 后可查；测试与适配器用它确认 BEP9 结果。
    public func metainfo(for id: String) async -> TorrentMetainfo? {
        jobs[id]?.metainfo
    }

    public func listeningPort() async -> UInt16 {
        listenPort
    }

    public func setSaveDirectory(_ url: URL) async throws {
        guard running || stateFileURL == nil else { throw EngineError.notStarted }
        guard !url.path.isEmpty else {
            throw EngineError.invalidConfiguration("目录为空")
        }
        currentSaveDirectory = try StorageResolver.prepareDirectory(url)
        persistenceDirty = true
        persistNow()
        publish()
    }

    // MARK: - 任务操作

    public func addTorrentFile(_ url: URL) async throws -> String {
        guard url.isFileURL else {
            throw EngineError.invalidTorrent("不是本地文件 URL")
        }
        guard running else { throw EngineError.notStarted }
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? NSNumber, size.intValue > Bencode.maxInputBytes {
                throw EngineError.invalidTorrent("种子文件过大")
            }
            data = try Data(contentsOf: url)
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw EngineError.invalidTorrent("无法读取种子文件：\(error.localizedDescription)")
        }
        return try await addTorrentData(data, name: nil)
    }

    public func addTorrentData(_ data: Data, name: String?) async throws -> String {
        guard running else { throw EngineError.notStarted }
        let metainfo: TorrentMetainfo
        do {
            metainfo = try TorrentMetainfo(torrentData: data, fallbackName: name)
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw EngineError.invalidTorrent(error.localizedDescription)
        }
        if let existing = jobs[metainfo.infoHashHex] {
            return existing.id
        }
        let job = M10TorrentJob(id: metainfo.infoHashHex, infoHash: metainfo.infoHash,
                                addedAt: Date(), saveRoot: currentSaveDirectory,
                                displayName: metainfo.name,
                                trackerURLs: metainfo.announceURLs,
                                pieceCount: metainfo.pieceCount)
        job.metainfo = metainfo
        job.saveRoot = currentSaveDirectory
        job.completedAt = nil
        do {
            try installStorage(job: job, metainfo: metainfo, adoptExisting: true)
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw EngineError.storageFailure(error.localizedDescription)
        }
        if job.isComplete() {
            job.state = .seeding
            if job.completedAt == nil { job.completedAt = Date() }
        } else if job.state != .paused {
            job.state = .downloading
        }
        jobs[job.id] = job
        persistenceDirty = true
        persistNow()
        publish()
        startJob(job)
        return job.id
    }

    public func addMagnet(_ uri: String) async throws -> String {
        let magnet: MagnetLink
        do {
            magnet = try MagnetLink(uri: uri)
            try magnet.validateForDownload()
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw EngineError.invalidMagnet(error.localizedDescription)
        }
        guard running else { throw EngineError.notStarted }
        if let existing = jobs[magnet.infoHashHex] {
            return existing.id
        }
        let display = magnet.displayName ?? "磁力任务 \(String(magnet.infoHashHex.prefix(8)))"
        let job = M10TorrentJob(id: magnet.infoHashHex, infoHash: magnet.infoHash,
                                addedAt: Date(), saveRoot: currentSaveDirectory,
                                displayName: display,
                                trackerURLs: magnet.trackers)
        job.magnetURI = magnet.rawURI
        job.magnetDisplayName = magnet.displayName
        job.state = .downloading
        jobs[job.id] = job
        persistenceDirty = true
        persistNow()
        publish()
        startJob(job)
        return job.id
    }

    public func pause(id: String) async {
        guard running || stateFileURL == nil else { return }
        guard let job = jobs[id], !job.paused else { return }
        job.paused = true
        job.state = .paused
        job.sessionID += 1
        job.announceTask?.cancel()
        job.announceTask = nil
        closePeers(job)
        job.assignments.removeAll()
        job.rateBps = 0
        persistenceDirty = true
        persistNow()
        publish()
    }

    public func resume(id: String) async {
        guard running || stateFileURL == nil else { return }
        guard let job = jobs[id], job.paused else { return }
        job.paused = false
        job.error = nil
        if job.isComplete() {
            job.state = .seeding
            if job.completedAt == nil { job.completedAt = Date() }
        } else {
            job.state = .downloading
        }
        startJob(job)
        persistenceDirty = true
        persistNow()
        publish()
    }

    public func remove(id: String, deleteFiles: Bool) async {
        guard running || stateFileURL == nil else { return }
        guard let job = jobs[id] else { return }
        job.sessionID += 1
        job.paused = true
        job.announceTask?.cancel()
        job.announceTask = nil
        closePeers(job)
        job.assignments.removeAll()
        jobs[id] = nil
        if deleteFiles, let storage = job.storage {
            do {
                try storage.removeFiles()
            } catch {
                job.error = (error as? M10EngineError)?.contractError
                    ?? EngineError.storageFailure(error.localizedDescription).contractError
            }
        } else {
            job.storage?.close()
        }
        persistenceDirty = true
        persistNow()
        publish()
    }

    public func setPausedAll(_ paused: Bool) async {
        for job in jobs.values {
            if paused {
                if !job.paused { await pause(id: job.id) }
            } else if job.paused {
                await resume(id: job.id)
            }
        }
    }

    // MARK: - 持久化

    private func persistNow() {
        guard let stateLease else {
            persistenceDirty = false
            return
        }
        let tasks = jobs.values
            .sorted { ($0.addedAt, $0.id) < ($1.addedAt, $1.id) }
            .map(persistedTask)
        let state = M10PersistedState(saveDirectory: currentSaveDirectory.path, tasks: tasks)
        do {
            try M10StateStore.save(state, holding: stateLease)
            persistenceDirty = false
        } catch {
            // 不让持久化失败打断传输；任务错误可见。下一次状态变化会重试。
            for job in jobs.values where job.error == nil {
                job.error = EngineError.persistenceFailure(error.localizedDescription).contractError
            }
        }
    }

    private func persistedTask(_ job: M10TorrentJob) -> M10PersistedTask {
        let rawTorrent = job.metainfo?.rawTorrent
        let infoData = rawTorrent == nil ? job.metainfo?.rawInfo : nil
        return M10PersistedTask(
            id: job.id,
            infoHashHex: job.infoHashHex,
            name: job.displayName,
            state: job.paused ? .paused : job.state,
            addedAt: job.addedAt,
            completedAt: job.completedAt,
            totalLength: job.totalLength,
            pieceLength: job.metainfo?.pieceLength ?? 0,
            completedPieces: M10StateStore.encodeBitmap(job.completed),
            saveRootPath: job.saveRoot.path,
            localName: job.localName.isEmpty ? job.displayName : job.localName,
            torrentData: rawTorrent,
            infoData: infoData,
            magnetURI: job.magnetURI,
            trackers: job.trackerURLs.map(\.absoluteString),
            seededSeconds: job.seedSeconds,
            isPrivate: job.metainfo?.isPrivate ?? false
        )
    }

    private func restorePersistedState(_ state: M10PersistedState) throws {
        for persisted in state.tasks {
            guard jobs[persisted.id] == nil else { continue }
            let infoHash: Data?
            if let hex = M10Hash.data(fromHex: persisted.infoHashHex), hex.count == 20 {
                infoHash = hex
            } else {
                infoHash = nil
            }
            var metainfo: TorrentMetainfo?
            if let torrentData = persisted.torrentData {
                metainfo = try? TorrentMetainfo(torrentData: torrentData)
            } else if let infoData = persisted.infoData {
                metainfo = try? TorrentMetainfo(infoDict: infoData)
            }
            guard let resolvedHash = metainfo?.infoHash ?? infoHash else { continue }
            guard metainfo != nil || persisted.magnetURI != nil else { continue }
            let root = (try? StorageResolver.prepareDirectory(
                URL(fileURLWithPath: persisted.saveRootPath))) ?? currentSaveDirectory
            let display = metainfo?.name ?? persisted.name
            let job = M10TorrentJob(id: persisted.id, infoHash: resolvedHash,
                                    addedAt: persisted.addedAt, saveRoot: root,
                                    displayName: display,
                                    trackerURLs: persisted.trackers.compactMap { URL(string: $0) },
                                    pieceCount: metainfo?.pieceCount ?? 0)
            job.metainfo = metainfo
            job.magnetURI = persisted.magnetURI
            job.completedAt = persisted.completedAt
            job.seedSeconds = persisted.seededSeconds
            job.paused = persisted.state == .paused
            job.state = job.paused ? .paused : .downloading
            if let metainfo {
                try restoreStorage(job: job, metainfo: metainfo, persisted: persisted)
            } else {
                job.completed = PieceBitfield(pieceCount: 0)
                job.downloadedBytes = 0
            }
            jobs[job.id] = job
        }
    }

    private func restoreStorage(job: M10TorrentJob, metainfo: TorrentMetainfo,
                                persisted: M10PersistedTask) throws {
        let localName = persisted.localName.isEmpty
            ? StorageResolver.sanitizeLocalName(metainfo.name)
            : persisted.localName
        let layout = try StorageResolver.resolve(metainfo: metainfo, saveRoot: job.saveRoot,
                                                 localName: localName, createFiles: false)
        let storage = TorrentStorage(layout: layout)
        try storage.preallocate()
        var bits = M10StateStore.decodeBitmap(persisted.completedPieces, pieceCount: metainfo.pieceCount)
        var validPieces = 0
        var downloaded: Int64 = 0
        for index in 0..<metainfo.pieceCount where bits[index] {
            let ok = (try? storage.verifyPiece(index: index,
                                               pieceLength: metainfo.pieceLength,
                                               totalLength: metainfo.totalLength,
                                               expectedHash: metainfo.pieceHashes[index])) ?? false
            if ok {
                validPieces += 1
                downloaded += Int64(metainfo.pieceLength(at: index))
            } else {
                bits[index] = false
            }
        }
        job.storage = storage
        job.layout = layout
        job.localName = layout.localName
        job.completed = bits
        job.downloadedBytes = downloaded
        job.lastTickBytes = downloaded
        if validPieces == metainfo.pieceCount, metainfo.pieceCount > 0 {
            job.state = .seeding
            if job.completedAt == nil { job.completedAt = persisted.completedAt ?? Date() }
        } else {
            if job.completedAt != nil { job.completedAt = nil }
            job.state = job.paused ? .paused : .downloading
        }
    }

    // MARK: - 存储安装

    private func installStorage(job: M10TorrentJob, metainfo: TorrentMetainfo,
                                adoptExisting: Bool) throws {
        let saveRoot = job.saveRoot
        let baseName = StorageResolver.sanitizeLocalName(metainfo.name)
        var layout = try StorageResolver.resolve(metainfo: metainfo, saveRoot: saveRoot,
                                                 localName: baseName, createFiles: false)
        if StorageResolver.targetExists(layout) {
            if adoptExisting, StorageResolver.existingFileSizesMatch(layout),
               try adoptExistingData(job: job, metainfo: metainfo, layout: layout) {
                return
            }
            let unique = StorageResolver.uniqueLocalName(base: metainfo.name, saveRoot: saveRoot,
                                                         isMultiFile: metainfo.isMultiFile)
            layout = try StorageResolver.resolve(metainfo: metainfo, saveRoot: saveRoot,
                                                 localName: unique, createFiles: false)
        }
        let storage = TorrentStorage(layout: layout)
        try storage.preallocate()
        job.storage = storage
        job.layout = layout
        job.localName = layout.localName
        job.completed = PieceBitfield(pieceCount: metainfo.pieceCount)
        job.downloadedBytes = 0
        job.completedAt = nil
        if job.state != .paused { job.state = .downloading }
    }

    /// 已存在的目标文件与种子 piece 完全一致时复用（做种/秒传），否则返回 false。
    private func adoptExistingData(job: M10TorrentJob, metainfo: TorrentMetainfo,
                                   layout: StorageLayout) throws -> Bool {
        guard metainfo.pieceCount > 0 else { return false }
        let storage = TorrentStorage(layout: layout)
        var bits = PieceBitfield(pieceCount: metainfo.pieceCount)
        for index in 0..<metainfo.pieceCount {
            let ok = (try? storage.verifyPiece(index: index,
                                               pieceLength: metainfo.pieceLength,
                                               totalLength: metainfo.totalLength,
                                               expectedHash: metainfo.pieceHashes[index])) ?? false
            guard ok else {
                storage.close()
                return false
            }
            bits[index] = true
        }
        storage.close()
        job.storage = TorrentStorage(layout: layout)
        job.layout = layout
        job.localName = layout.localName
        job.completed = bits
        job.downloadedBytes = metainfo.totalLength
        job.state = .seeding
        if job.completedAt == nil { job.completedAt = Date() }
        return true
    }

    // MARK: - 任务启动 / 公告

    private func startJob(_ job: M10TorrentJob) {
        guard running, !job.paused else { return }
        if job.isComplete() {
            job.state = .seeding
            if job.completedAt == nil { job.completedAt = Date() }
        } else if job.metainfo != nil {
            job.state = .downloading
        } else if job.state != .downloading {
            job.state = .downloading
        }
        job.sessionID += 1
        let session = job.sessionID
        let jobID = job.id
        job.announceTask?.cancel()
        job.lastTickAt = Date()
        job.lastTickBytes = job.downloadedBytes
        job.announceTask = Task { [weak self] in
            await self?.announceLoop(jobID: jobID, session: session)
        }
        publish()
    }

    private func announceLoop(jobID: String, session: Int) async {
        var firstAnnounce = true
        while !Task.isCancelled {
            guard let job = jobs[jobID], job.sessionID == session, !job.paused else { return }
            let trackers = job.trackerURLs
            guard !trackers.isEmpty else {
                guard let job = jobs[jobID], job.sessionID == session, !job.paused else { return }
                job.error = job.error ?? EngineError.noTrackersForMagnet("没有可用的 tracker；DHT/UDP tracker 未启用").contractError
                return
            }
            let left = job.metainfo.map { max(0, $0.totalLength - job.downloadedBytes) } ?? 0
            do {
                let response = try await TrackerClient.announce(
                    trackers: trackers, infoHash: job.infoHash, peerID: peerID,
                    port: listenPort, uploaded: job.uploadedBytes,
                    downloaded: job.downloadedBytes, left: left,
                    event: firstAnnounce ? .started : nil,
                    timeout: configuration.trackerTimeout)
                guard let job = jobs[jobID], job.sessionID == session, !job.paused else { return }
                firstAnnounce = false
                job.trackerConsecutiveFailures = 0
                if job.error != nil, job.state != .failed, let code = job.error?.knownCode,
                   code == .timeout {
                    job.error = nil
                }
                acceptTrackerPeers(job: job, peers: response.peers)
                let interval = max(TimeInterval(max(1, response.interval)),
                                   configuration.announceIntervalFloor)
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard let job = jobs[jobID], job.sessionID == session, !job.paused else { return }
                job.trackerConsecutiveFailures += 1
                if let engineError = error as? M10EngineError {
                    switch engineError {
                    case .featureNotSupported, .noTrackersForMagnet, .invalidMagnet:
                        job.error = engineError.contractError
                        return
                    default:
                        if job.trackerConsecutiveFailures >= 3 {
                            job.error = engineError.contractError
                        }
                    }
                }
                let failures = min(job.trackerConsecutiveFailures, 6)
                let backoff = min(60.0, pow(2.0, Double(failures)) * 2)
                do {
                    try await Task.sleep(for: .seconds(backoff))
                } catch {
                    return
                }
            }
        }
    }

    private func acceptTrackerPeers(job: M10TorrentJob, peers: [PeerAddress]) {
        let limit = min(configuration.maxPeers, M10Protocol.maxPeersPerTask)
        for peer in peers {
            guard job.peers.count + job.connecting.count < limit else { return }
            if peer.port == listenPort, peer.isLoopback { continue }
            guard !job.bannedPeers.contains(peer),
                  !job.knownPeers.contains(peer),
                  !job.connecting.contains(peer) else { continue }
            job.knownPeers.insert(peer)
            job.connecting.insert(peer)
            let session = job.sessionID
            let jobID = job.id
            Task { [weak self] in
                await self?.connectPeer(jobID: jobID, session: session, address: peer)
            }
        }
    }

    private func announceCompleted(jobID: String) {
        guard let job = jobs[jobID], let metainfo = job.metainfo else { return }
        let trackers = job.trackerURLs
        let infoHash = job.infoHash
        let port = listenPort
        let peerID = peerID
        let timeout = configuration.trackerTimeout
        let uploaded = job.uploadedBytes
        Task {
            _ = try? await TrackerClient.announce(trackers: trackers, infoHash: infoHash,
                                                  peerID: peerID, port: port,
                                                  uploaded: uploaded,
                                                  downloaded: metainfo.totalLength,
                                                  left: 0, event: .completed, timeout: timeout)
        }
    }

    // MARK: - 连接 peer

    private func connectPeer(jobID: String, session: Int, address: PeerAddress) async {
        guard let job = jobs[jobID], job.sessionID == session, !job.paused else {
            return
        }
        defer { job.connecting.remove(address) }
        let socket: PeerSocket
        do {
            socket = try await PeerSocket.connect(to: address, timeout: configuration.connectTimeout)
        } catch {
            return
        }
        guard jobs[jobID] === job, job.sessionID == session, !job.paused else {
            socket.close()
            return
        }
        let reader = PeerWireReader(stream: socket.chunks())
        do {
            try await socket.send(try PeerHandshake(infoHash: job.infoHash, peerID: peerID).encoded())
            let remote = try await readHandshake(socket: socket, reader: reader)
            guard remote.infoHash == job.infoHash else {
                throw EngineError.protocolViolation("对端握手 info_hash 不匹配")
            }
            await attachAndDrive(job: job, socket: socket, reader: reader, remote: remote,
                                 address: address, inbound: false, session: session)
        } catch {
            socket.close()
        }
    }

    private func acceptInbound(_ connection: NWConnection) async {
        guard running, inboundConnections < M10Protocol.maxInboundConnections else {
            connection.cancel()
            return
        }
        inboundConnections += 1
        defer { inboundConnections -= 1 }
        let socket = PeerSocket(connection: connection)
        do {
            try await socket.startAndWaitReady(timeout: configuration.connectTimeout)
        } catch {
            socket.close()
            return
        }
        let reader = PeerWireReader(stream: socket.chunks())
        let remote: PeerHandshake
        do {
            remote = try await readHandshake(socket: socket, reader: reader)
        } catch {
            socket.close()
            return
        }
        guard let job = jobs.values.first(where: { $0.infoHash == remote.infoHash }),
              jobs[job.id] === job, !job.paused, job.state != .failed else {
            socket.close()
            return
        }
        let limit = min(configuration.maxPeers, M10Protocol.maxPeersPerTask)
        guard job.peers.count < limit else {
            socket.close()
            return
        }
        // 入站连接必须回握手（对端同样在等我们的 68 字节握手）。
        do {
            try await socket.send(try PeerHandshake(infoHash: job.infoHash, peerID: peerID).encoded())
        } catch {
            socket.close()
            return
        }
        await attachAndDrive(job: job, socket: socket, reader: reader, remote: remote,
                             address: nil, inbound: true, session: job.sessionID)
    }

    private func readHandshake(socket: PeerSocket, reader: PeerWireReader) async throws -> PeerHandshake {
        let timeout = configuration.handshakeTimeout
        let watchdog = Task { () -> Void in
            try? await Task.sleep(for: .seconds(timeout))
            if Task.isCancelled { return }
            socket.close()
        }
        defer { watchdog.cancel() }
        do {
            return try await reader.readHandshake()
        } catch {
            socket.close()
            throw error
        }
    }

    private func attachAndDrive(job: M10TorrentJob, socket: PeerSocket, reader: PeerWireReader,
                                remote: PeerHandshake, address: PeerAddress?,
                                inbound: Bool, session: Int) async {
        guard jobs[job.id] === job, job.sessionID == session, !job.paused else {
            socket.close()
            return
        }
        let peer = M10PeerState(jobID: job.id, session: session, socket: socket,
                                reader: reader, address: address, inbound: inbound)
        peer.supportsExtended = remote.supportsExtended
        job.peers[peer.id] = peer
        peer.keepAliveTask = Task { () -> Void in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if Task.isCancelled { return }
                try? await socket.send(PeerWireCodec.encode(.keepAlive))
            }
        }
        defer {
            peer.keepAliveTask?.cancel()
            socket.close()
            if jobs[job.id] === job {
                job.peers[peer.id] = nil
                if job.sessionID == peer.session {
                    releaseCurrentPiece(job: job, peer: peer)
                }
                if !job.paused, job.sessionID == peer.session { publish() }
            }
        }
        do {
            if remote.supportsExtended {
                let payload = PeerExtendedHandshake.encode(
                    metadataSize: job.metainfo?.rawInfo.count)
                try await socket.send(PeerWireCodec.encode(.extended(id: 0, payload: payload)))
            }
            // 主动 unchoke：本引擎随时愿意向任何 interested 的 peer 供片。
            try await socket.send(PeerWireCodec.encode(.unchoke))
            peer.amChoking = false
            if let _ = job.metainfo {
                try await socket.send(PeerWireCodec.encode(.bitfield(job.completed.data)))
            }
            try await peerLoop(job: job, peer: peer)
        } catch is CancellationError {
            // 正常停止/暂停路径。
        } catch let error as M10EngineError {
            if case .protocolViolation = error, let address {
                job.knownPeers.insert(address)
                job.bannedPeers.insert(address)
            }
        } catch {
            // 连接级错误：丢弃该 peer，任务继续由其他 peer / 后续 announce 推进。
        }
    }

    // MARK: - Peer 消息循环

    private func peerLoop(job: M10TorrentJob, peer: M10PeerState) async throws {
        while true {
            guard jobs[job.id] === job, job.sessionID == peer.session, !job.paused else { return }
            let message = try await peer.reader.readMessage()
            guard jobs[job.id] === job, job.sessionID == peer.session, !job.paused else { return }
            try await handleMessage(job: job, peer: peer, message: message)
            if job.metainfo != nil, job.isComplete() {
                // 下载完成：连接保留用于做种，仅停止请求。
            }
        }
    }

    private func handleMessage(job: M10TorrentJob, peer: M10PeerState,
                               message: PeerMessage) async throws {
        switch message {
        case .keepAlive:
            return
        case .choke:
            peer.peerChoking = true
            releaseCurrentPiece(job: job, peer: peer)
        case .unchoke:
            peer.peerChoking = false
            try await maybeRequestNext(job: job, peer: peer)
        case .interested:
            peer.peerInterested = true
            if peer.amChoking {
                try await peer.socket.send(PeerWireCodec.encode(.unchoke))
                peer.amChoking = false
            }
        case .notInterested:
            peer.peerInterested = false
        case .have(let index):
            if let metainfo = job.metainfo, index >= 0, index < metainfo.pieceCount {
                if peer.peerHas == nil {
                    peer.peerHas = PieceBitfield(pieceCount: metainfo.pieceCount)
                }
                peer.peerHas?[index] = true
                try await maybeSendInterested(job: job, peer: peer)
            }
        case .bitfield(let raw):
            if let metainfo = job.metainfo {
                guard let bits = PieceBitfield(data: raw, pieceCount: metainfo.pieceCount) else {
                    throw EngineError.protocolViolation("bitfield 长度/尾部非法")
                }
                peer.peerHas = bits
                try await maybeSendInterested(job: job, peer: peer)
            } else {
                peer.rawBitfield = raw
            }
        case .request(let index, let begin, let length):
            try await servePiece(job: job, peer: peer, index: index, begin: begin, length: length)
        case .piece(let index, let begin, let block):
            try await receivePieceBlock(job: job, peer: peer, index: index, begin: begin, block: block)
        case .cancel:
            return
        case .port:
            return
        case .extended(let id, let payload):
            try await handleExtendedMessage(job: job, peer: peer, id: id, payload: payload)
        case .unknown:
            return
        }
    }

    private func maybeSendInterested(job: M10TorrentJob, peer: M10PeerState) async throws {
        guard job.metainfo != nil, let peerHas = peer.peerHas, !peer.amInterested else { return }
        guard !job.isComplete() else { return }
        if job.completed.hasAny(peerHas) {
            try await peer.socket.send(PeerWireCodec.encode(.interested))
            peer.amInterested = true
            if !peer.peerChoking {
                try await maybeRequestNext(job: job, peer: peer)
            }
        }
    }

    private func maybeRequestNext(job: M10TorrentJob, peer: M10PeerState) async throws {
        guard let metainfo = job.metainfo, job.storage != nil,
              !job.paused, job.sessionID == peer.session,
              !peer.peerChoking, peer.currentPiece == nil,
              let peerHas = peer.peerHas else { return }
        var picked: Int?
        for index in 0..<metainfo.pieceCount where !job.completed[index]
            && job.assignments[index] == nil && peerHas[index] {
            picked = index
            break
        }
        guard let index = picked else { return }
        job.assignments[index] = peer.id
        peer.currentPiece = index
        peer.currentPieceLength = metainfo.pieceLength(at: index)
        let blockCount = max(1, (peer.currentPieceLength + M10Protocol.blockSize - 1) / M10Protocol.blockSize)
        peer.blockReceived = [Bool](repeating: false, count: blockCount)
        peer.blockRequested = [Bool](repeating: false, count: blockCount)
        peer.blocks = [Data?](repeating: nil, count: blockCount)
        try await sendBlockRequests(peer: peer)
    }

    private func sendBlockRequests(peer: M10PeerState) async throws {
        guard let index = peer.currentPiece else { return }
        let pieceLength = peer.currentPieceLength
        var outstanding = 0
        for block in 0..<peer.blockReceived.count
        where peer.blockRequested[block] && !peer.blockReceived[block] {
            outstanding += 1
        }
        for block in 0..<peer.blockReceived.count {
            if outstanding >= M10Protocol.requestWindow { break }
            if peer.blockReceived[block] || peer.blockRequested[block] { continue }
            let begin = block * M10Protocol.blockSize
            let length = min(M10Protocol.blockSize, pieceLength - begin)
            guard length > 0 else { continue }
            try await peer.socket.send(PeerWireCodec.encode(
                .request(index: index, begin: begin, length: length)))
            peer.blockRequested[block] = true
            outstanding += 1
        }
    }

    private func receivePieceBlock(job: M10TorrentJob, peer: M10PeerState,
                                   index: Int, begin: Int, block: Data) async throws {
        guard let metainfo = job.metainfo, let storage = job.storage else { return }
        guard peer.currentPiece == index, index >= 0, index < metainfo.pieceCount else { return }
        let pieceLength = peer.currentPieceLength
        guard begin >= 0, begin < pieceLength, begin % M10Protocol.blockSize == 0 else {
            throw EngineError.protocolViolation("piece 消息 begin 非法")
        }
        let blockIndex = begin / M10Protocol.blockSize
        guard blockIndex < peer.blockReceived.count else {
            throw EngineError.protocolViolation("piece 消息 block 越界")
        }
        let expectedLength = min(M10Protocol.blockSize, pieceLength - begin)
        guard block.count == expectedLength else {
            throw EngineError.protocolViolation("piece 消息块长度非法：期望 \(expectedLength)，实际 \(block.count)")
        }
        if peer.blockReceived[blockIndex] { return }
        peer.blockReceived[blockIndex] = true
        peer.blocks[blockIndex] = block
        peer.receivedBytes += Int64(block.count)

        if let missing = peer.blockReceived.firstIndex(of: false) {
            // 还没收齐：补窗口继续请求。
            _ = missing
            try await sendBlockRequests(peer: peer)
            return
        }
        // 收齐整个 piece：SHA1 校验通过才落盘。
        var assembled = Data()
        assembled.reserveCapacity(pieceLength)
        for part in peer.blocks {
            guard let part else {
                peer.resetCurrentPiece()
                job.assignments[index] = nil
                return
            }
            assembled.append(part)
        }
        guard assembled.count == pieceLength else {
            peer.resetCurrentPiece()
            job.assignments[index] = nil
            throw EngineError.protocolViolation("piece 组装长度异常")
        }
        let expectedHash = metainfo.pieceHashes[index]
        if M10Hash.sha1(assembled) == expectedHash {
            do {
                try storage.writePiece(index: index, pieceLength: metainfo.pieceLength,
                                       data: assembled, totalLength: metainfo.totalLength)
            } catch {
                job.assignments[index] = nil
                peer.resetCurrentPiece()
                job.state = .failed
                job.error = EngineError.storageFailure(error.localizedDescription).contractError
                persistenceDirty = true
                persistNow()
                publish()
                throw error
            }
            job.completed[index] = true
            job.downloadedBytes += Int64(assembled.count)
            job.assignments[index] = nil
            job.badPieceCounts[index] = nil
            peer.badPieceStrikes = 0
            peer.resetCurrentPiece()
            if job.error != nil, job.state != .failed { job.error = nil }
            if job.isComplete() {
                completeJob(job)
            } else if job.completed.completedCount % 4 == 0 {
                persistenceDirty = true
            }
            publish()
            try await maybeRequestNext(job: job, peer: peer)
        } else {
            // 坏 piece：丢弃，不写盘；同一 peer 连续坏块达到阈值就拉黑。
            job.assignments[index] = nil
            job.badPieceCounts[index, default: 0] += 1
            peer.badPieceStrikes += 1
            peer.resetCurrentPiece()
            job.error = EngineError.protocolViolation(
                "piece \(index) SHA1 校验失败，数据已丢弃").contractError
            publish()
            if peer.badPieceStrikes >= M10Protocol.badPieceLimit {
                if let address = peer.address {
                    job.bannedPeers.insert(address)
                }
                throw EngineError.protocolViolation("对端连续发送坏 piece，已断开")
            }
            try await maybeRequestNext(job: job, peer: peer)
        }
    }

    private func servePiece(job: M10TorrentJob, peer: M10PeerState,
                            index: Int, begin: Int, length: Int) async throws {
        guard let metainfo = job.metainfo, let storage = job.storage,
              index >= 0, index < metainfo.pieceCount else { return }
        guard job.completed[index] else { return }
        let pieceLength = metainfo.pieceLength(at: index)
        guard begin >= 0, length > 0, length <= 2 * M10Protocol.blockSize,
              begin + length <= pieceLength else { return }
        let data: Data
        do {
            data = try storage.read(globalOffset: Int64(index) * Int64(metainfo.pieceLength) + Int64(begin),
                                    length: length)
        } catch {
            return
        }
        try await peer.socket.send(PeerWireCodec.encode(
            .piece(index: index, begin: begin, block: data)))
        job.uploadedBytes += Int64(data.count)
    }

    private func closePeers(_ job: M10TorrentJob) {
        let peers = Array(job.peers.values)
        job.peers.removeAll()
        for peer in peers {
            peer.keepAliveTask?.cancel()
            peer.socket.close()
        }
    }

    private func releaseCurrentPiece(job: M10TorrentJob, peer: M10PeerState) {
        if let index = peer.currentPiece {
            if job.assignments[index] == peer.id { job.assignments[index] = nil }
        }
        peer.resetCurrentPiece()
    }

    // MARK: - 扩展协议（BEP10 / BEP9）

    private func handleExtendedMessage(job: M10TorrentJob, peer: M10PeerState,
                                       id: UInt8, payload: Data) async throws {
        if id == 0 {
            guard let handshake = PeerExtendedHandshake(payload: payload) else { return }
            peer.peerUtMetadataID = handshake.utMetadataID
            peer.peerMetadataSize = handshake.metadataSize
            if job.metainfo == nil, peer.peerUtMetadataID != nil, peer.peerMetadataSize != nil {
                try await requestMetadataPieces(job: job, peer: peer)
            }
            return
        }
        guard id == 1 else { return } // 本引擎在扩展握手中把 ut_metadata 固定映射为 1
        let message: UTMetaMessage
        do {
            message = try UTMetaMessage.decode(payload: payload)
        } catch {
            throw EngineError.protocolViolation("ut_metadata 消息非法")
        }
        switch message.messageType {
        case .request:
            guard let metainfo = job.metainfo else {
                try await sendMetadataReject(peer: peer, piece: message.piece)
                return
            }
            let rawInfo = metainfo.rawInfo
            let total = (rawInfo.count + UTMetaMessage.metadataPieceSize - 1) / UTMetaMessage.metadataPieceSize
            guard message.piece >= 0, message.piece < total else {
                try await sendMetadataReject(peer: peer, piece: message.piece)
                return
            }
            let start = message.piece * UTMetaMessage.metadataPieceSize
            let end = min(rawInfo.count, start + UTMetaMessage.metadataPieceSize)
            let slice = rawInfo.subdata(in: start..<end)
            let reply = UTMetaMessage(messageType: .data, piece: message.piece,
                                      totalSize: rawInfo.count, data: slice)
            try await peer.socket.send(PeerWireCodec.encode(
                .extended(id: peer.peerUtMetadataID ?? 1, payload: reply.encoded())))
        case .data:
            guard job.metainfo == nil, let chunk = message.data,
                  let metadataSize = peer.peerMetadataSize,
                  metadataSize > 0, metadataSize <= M10Protocol.maxMetadataSize else { return }
            let total = (metadataSize + UTMetaMessage.metadataPieceSize - 1) / UTMetaMessage.metadataPieceSize
            guard total > 0, total <= 1024, message.piece >= 0, message.piece < total else { return }
            let start = message.piece * UTMetaMessage.metadataPieceSize
            let expectedLength = min(UTMetaMessage.metadataPieceSize, metadataSize - start)
            guard chunk.count == expectedLength else {
                throw EngineError.protocolViolation("ut_metadata 数据分片长度非法")
            }
            peer.metadataPieces[message.piece] = chunk
            if peer.metadataPieces.count == total {
                var assembled = Data()
                assembled.reserveCapacity(metadataSize)
                for index in 0..<total {
                    guard let part = peer.metadataPieces[index] else { return }
                    assembled.append(part)
                }
                guard M10Hash.sha1(assembled) == job.infoHash else {
                    peer.metadataPieces.removeAll()
                    peer.metadataRequested.removeAll()
                    job.metadataAttempts += 1
                    if let address = peer.address { job.bannedPeers.insert(address) }
                    throw EngineError.protocolViolation("metadata SHA1 与 infohash 不一致")
                }
                try attachMetadata(job, infoData: assembled)
                try await refreshPeersAfterMetadata(job: job)
            } else {
                try await requestMetadataPieces(job: job, peer: peer)
            }
        case .reject:
            peer.metadataRequested.remove(message.piece)
            peer.metadataRejected = true
        }
    }

    private func sendMetadataReject(peer: M10PeerState, piece: Int) async throws {
        guard let utID = peer.peerUtMetadataID else { return }
        let reply = UTMetaMessage(messageType: .reject, piece: piece).encoded()
        try await peer.socket.send(PeerWireCodec.encode(.extended(id: utID, payload: reply)))
    }

    private func requestMetadataPieces(job: M10TorrentJob, peer: M10PeerState) async throws {
        guard job.metainfo == nil, let utID = peer.peerUtMetadataID,
              let metadataSize = peer.peerMetadataSize,
              metadataSize > 0, metadataSize <= M10Protocol.maxMetadataSize else { return }
        let total = (metadataSize + UTMetaMessage.metadataPieceSize - 1) / UTMetaMessage.metadataPieceSize
        guard total > 0, total <= 1024 else { return }
        var outstanding = peer.metadataRequested.count - peer.metadataPieces.count
        for piece in 0..<total {
            if outstanding >= 16 { break }
            if peer.metadataRequested.contains(piece) || peer.metadataPieces[piece] != nil { continue }
            try await peer.socket.send(PeerWireCodec.encode(
                .extended(id: utID, payload: UTMetaMessage(messageType: .request, piece: piece).encoded())))
            peer.metadataRequested.insert(piece)
            outstanding += 1
        }
    }

    private func attachMetadata(_ job: M10TorrentJob, infoData: Data) throws {
        guard job.metainfo == nil else { return }
        let metainfo: TorrentMetainfo
        do {
            metainfo = try TorrentMetainfo(infoDict: infoData,
                                           fallbackName: job.magnetDisplayName,
                                           announceURLs: job.trackerURLs)
        } catch let error as M10EngineError {
            job.metadataAttempts += 1
            throw error
        } catch {
            job.metadataAttempts += 1
            throw EngineError.invalidTorrent(error.localizedDescription)
        }
        guard metainfo.infoHash == job.infoHash else {
            job.metadataAttempts += 1
            throw EngineError.metadataUnavailable("metadata infohash 与磁力链接不一致")
        }
        job.metainfo = metainfo
        job.displayName = metainfo.name
        job.completed = PieceBitfield(pieceCount: metainfo.pieceCount)
        job.downloadedBytes = 0
        do {
            try installStorage(job: job, metainfo: metainfo, adoptExisting: true)
        } catch {
            job.state = .failed
            job.error = (error as? M10EngineError)?.contractError
                ?? EngineError.storageFailure(error.localizedDescription).contractError
            persistenceDirty = true
            persistNow()
            publish()
            throw error
        }
        job.trackerURLs = mergedTrackers(job.trackerURLs, metainfo.announceURLs)
        if job.isComplete() {
            job.state = .seeding
            if job.completedAt == nil { job.completedAt = Date() }
        } else if job.state != .paused {
            job.state = .downloading
        }
        persistenceDirty = true
        persistNow()
        publish()
    }

    private func refreshPeersAfterMetadata(job: M10TorrentJob) async throws {
        guard let metainfo = job.metainfo else { return }
        for peer in job.peers.values {
            if peer.peerHas == nil, let raw = peer.rawBitfield {
                if let bits = PieceBitfield(data: raw, pieceCount: metainfo.pieceCount) {
                    peer.peerHas = bits
                }
                peer.rawBitfield = nil
            }
            if peer.currentPiece == nil {
                try await maybeSendInterested(job: job, peer: peer)
            }
        }
    }

    private func mergedTrackers(_ first: [URL], _ second: [URL]) -> [URL] {
        var merged: [URL] = []
        for url in first + second where !merged.contains(url) {
            merged.append(url)
            if merged.count >= M10Protocol.maxTrackers { break }
        }
        return merged
    }

    private func completeJob(_ job: M10TorrentJob) {
        guard let metainfo = job.metainfo else { return }
        job.state = .seeding
        job.completedAt = job.completedAt ?? Date()
        job.downloadedBytes = metainfo.totalLength
        job.rateBps = 0
        job.lastTickBytes = job.downloadedBytes
        job.assignments.removeAll()
        for peer in job.peers.values { releaseCurrentPiece(job: job, peer: peer) }
        persistenceDirty = true
        persistNow()
        publish()
        announceCompleted(jobID: job.id)
    }

    // MARK: - 监听

    private func startListener() async throws -> UInt16 {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        if let host = configuration.listenHost, !host.isEmpty {
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: .any)
        }
        let requestedPort: NWEndpoint.Port = configuration.listenPort == 0
            ? .any
            : (NWEndpoint.Port(rawValue: configuration.listenPort) ?? .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: requestedPort)
        } catch {
            throw EngineError.networkFailure("创建监听失败：\(error.localizedDescription)")
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.acceptInbound(connection) }
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let gate = ReadyGate(continuation)
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        gate.succeed()
                    case .failed(let error):
                        gate.fail(EngineError.networkFailure("监听失败：\(error.localizedDescription)"))
                    case .cancelled:
                        gate.fail(EngineError.networkFailure("监听已取消"))
                    default:
                        break
                    }
                }
                listener.start(queue: .global(qos: .utility))
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                    if !gate.isFinished {
                        gate.fail(EngineError.timedOut("监听端口就绪超时"))
                        listener.cancel()
                    }
                }
            }
        } catch {
            listener.cancel()
            self.listener = nil
            throw error
        }
        guard let port = listener.port?.rawValue else {
            throw EngineError.networkFailure("无法获取监听端口")
        }
        return port
    }

    // MARK: - 时钟 / 事件

    private func runTicker() async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard running else { return }
            tick()
        }
    }

    private func tick() {
        tickCount += 1
        let now = Date()
        for job in jobs.values {
            let elapsed = max(0.001, now.timeIntervalSince(job.lastTickAt))
            let delta = job.downloadedBytes - job.lastTickBytes
            job.rateBps = job.paused ? 0 : max(0, Int64(Double(delta) / elapsed))
            job.lastTickAt = now
            job.lastTickBytes = job.downloadedBytes
            if job.state == .seeding, !job.paused {
                job.seedSeconds += 1
                if job.seedSeconds % 10 == 0 { persistenceDirty = true }
            }
        }
        if tickCount % 5 == 0, persistenceDirty { persistNow() }
        publish()
    }

    private func snapshotLocked() -> [MTDownloadTask] {
        jobs.values
            .sorted { ($0.addedAt, $0.id) < ($1.addedAt, $1.id) }
            .map(M10TaskMapper.snapshot)
    }

    private func publish() {
        eventHub.publish(snapshotLocked())
    }
}
