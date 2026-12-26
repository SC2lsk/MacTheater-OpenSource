// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Runtime.swift · 责任: 引擎内部运行时对象（任务、peer 连接状态、事件流 hub）
//
// 这些类型全部由 BTDownloadEngine actor 独占访问（经 actor 方法），因此不加 Sendable 标注；
// socket/事件 hub 本身是 @unchecked Sendable 的跨隔离边界对象。

import ContractKit
import Foundation

// MARK: - 事件流

final class M10EventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<[MTDownloadTask]>.Continuation] = [:]

    var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return continuations.count
    }

    func stream() -> AsyncStream<[MTDownloadTask]> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in self?.remove(id) }
        }
    }

    func publish(_ snapshot: [MTDownloadTask]) {
        lock.lock()
        let targets = Array(continuations.values)
        lock.unlock()
        for target in targets { target.yield(snapshot) }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        continuations[id] = nil
        lock.unlock()
    }
}

// MARK: - Peer 运行时

final class M10PeerState {
    let id = UUID()
    let jobID: String
    let session: Int
    let socket: PeerSocket
    let reader: PeerWireReader
    let address: PeerAddress?
    let inbound: Bool
    let connectedAt = Date()

    // 连接 / choke 状态
    var amChoking = true
    var amInterested = false
    var peerChoking = true
    var peerInterested = false
    var supportsExtended = false

    // 对端 piece 情况；元数据未知时先存原始 bitfield 字节。
    var peerHas: PieceBitfield?
    var rawBitfield: Data?

    // BEP10 / BEP9
    var peerUtMetadataID: UInt8?
    var peerMetadataSize: Int?
    var metadataPieces: [Int: Data] = [:]
    var metadataRequested: Set<Int> = []
    var metadataRejected = false

    // 当前正在下载的 piece
    var currentPiece: Int?
    var currentPieceLength = 0
    var blockReceived: [Bool] = []
    var blockRequested: [Bool] = []
    var blocks: [Data?] = []

    // 统计 / 惩罚
    var receivedBytes: Int64 = 0
    var badPieceStrikes = 0
    var keepAliveTask: Task<Void, Never>?

    init(jobID: String, session: Int, socket: PeerSocket, reader: PeerWireReader,
         address: PeerAddress?, inbound: Bool) {
        self.jobID = jobID
        self.session = session
        self.socket = socket
        self.reader = reader
        self.address = address
        self.inbound = inbound
    }

    func resetCurrentPiece() {
        currentPiece = nil
        currentPieceLength = 0
        blockReceived = []
        blockRequested = []
        blocks = []
    }
}

// MARK: - 任务运行时

final class M10TorrentJob {
    let id: String
    let infoHash: Data
    let infoHashHex: String
    let addedAt: Date
    var displayName: String
    var metainfo: TorrentMetainfo?
    var magnetURI: String?
    var magnetDisplayName: String?
    var trackerURLs: [URL]
    var state: MTDownloadState = .queued
    var paused = false
    var error: MTError?
    var completedAt: Date?

    var completed: PieceBitfield
    var downloadedBytes: Int64 = 0
    var uploadedBytes: Int64 = 0
    var storage: TorrentStorage?
    var layout: StorageLayout?
    var saveRoot: URL
    var localName = ""

    var assignments: [Int: UUID] = [:]
    var peers: [UUID: M10PeerState] = [:]
    var connecting: Set<PeerAddress> = []
    var knownPeers: Set<PeerAddress> = []
    var bannedPeers: Set<PeerAddress> = []
    var badPieceCounts: [Int: Int] = [:]

    var sessionID = 0
    var announceTask: Task<Void, Never>?
    var trackerConsecutiveFailures = 0
    var metadataAttempts = 0

    var seedSeconds = 0
    var rateBps: Int64 = 0
    var lastTickAt = Date()
    var lastTickBytes: Int64 = 0

    init(id: String, infoHash: Data, addedAt: Date, saveRoot: URL, displayName: String,
         trackerURLs: [URL] = [], pieceCount: Int = 0) {
        self.id = id
        self.infoHash = infoHash
        self.infoHashHex = M10Hash.hexString(infoHash)
        self.addedAt = addedAt
        self.saveRoot = saveRoot
        self.displayName = displayName
        self.trackerURLs = trackerURLs
        self.completed = PieceBitfield(pieceCount: pieceCount)
    }

    var pieceCount: Int { metainfo?.pieceCount ?? completed.pieceCount }
    var totalLength: Int64 { metainfo?.totalLength ?? 0 }

    func ownPieceLength(_ index: Int) -> Int {
        guard let metainfo else { return 0 }
        return metainfo.pieceLength(at: index)
    }

    func isComplete() -> Bool {
        guard let metainfo, metainfo.pieceCount > 0 else { return false }
        return completed.completedCount == metainfo.pieceCount
    }

    func primaryPath() -> String {
        if let layout { return layout.primaryPath }
        // 磁力任务在拿到 metadata 前还没有确定的落盘路径，不能凭空拼一个。
        return saveRoot.path
    }
}

// MARK: - 快照映射

enum M10TaskMapper {
    static func snapshot(_ job: M10TorrentJob) -> MTDownloadTask {
        MTDownloadTask(
            id: job.id,
            name: job.displayName,
            sizeBytes: job.totalLength,
            downloadedBytes: min(max(0, job.downloadedBytes), max(0, job.totalLength)),
            rateBps: max(0, job.rateBps),
            state: job.state,
            seededSeconds: job.seedSeconds,
            localPath: job.primaryPath(),
            nasTarget: nil,
            itemId: nil,
            error: job.error,
            addedAt: job.addedAt,
            completedAt: job.completedAt
        )
    }
}
