// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Persistence.swift · 责任: 下载任务状态 JSON 持久化（原子写、版本号、位图编解码）
//
// 持久化内容是“重启续传”的唯一依据：metainfo 原始字节、完成 piece 位图、保存路径。
// 重启后会对位图中的 piece 重新做 SHA1 校验，文件被外部改动时自动降级为未完成。

import ContractKit
import Foundation

public struct M10PersistedTask: Codable, Sendable {
    public var id: String
    public var infoHashHex: String
    public var name: String
    public var state: MTDownloadState
    public var addedAt: Date
    public var completedAt: Date?
    public var totalLength: Int64
    public var pieceLength: Int
    public var completedPieces: Data
    public var saveRootPath: String
    public var localName: String
    public var torrentData: Data?
    public var infoData: Data?
    public var magnetURI: String?
    public var trackers: [String]
    public var seededSeconds: Int
    public var isPrivate: Bool

    public init(id: String, infoHashHex: String, name: String, state: MTDownloadState,
                addedAt: Date, completedAt: Date?, totalLength: Int64, pieceLength: Int,
                completedPieces: Data, saveRootPath: String, localName: String,
                torrentData: Data?, infoData: Data?, magnetURI: String?, trackers: [String],
                seededSeconds: Int, isPrivate: Bool) {
        self.id = id
        self.infoHashHex = infoHashHex
        self.name = name
        self.state = state
        self.addedAt = addedAt
        self.completedAt = completedAt
        self.totalLength = totalLength
        self.pieceLength = pieceLength
        self.completedPieces = completedPieces
        self.saveRootPath = saveRootPath
        self.localName = localName
        self.torrentData = torrentData
        self.infoData = infoData
        self.magnetURI = magnetURI
        self.trackers = trackers
        self.seededSeconds = seededSeconds
        self.isPrivate = isPrivate
    }
}

public struct M10PersistedState: Codable, Sendable {
    public static let currentVersion = 1
    public static let maxFileBytes = 64 * 1024 * 1024
    public static let maxTasks = 10_000

    public var version: Int
    public var saveDirectory: String
    public var tasks: [M10PersistedTask]

    public init(version: Int = M10PersistedState.currentVersion,
                saveDirectory: String, tasks: [M10PersistedTask]) {
        self.version = version
        self.saveDirectory = saveDirectory
        self.tasks = tasks
    }
}

public enum M10StateStore {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func load(from url: URL) throws -> M10PersistedState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? NSNumber,
               size.intValue > M10PersistedState.maxFileBytes {
                throw M10EngineError.persistenceFailure("状态文件超过上限")
            }
            let data = try Data(contentsOf: url)
            let state = try makeDecoder().decode(M10PersistedState.self, from: data)
            guard state.version == M10PersistedState.currentVersion else {
                throw M10EngineError.persistenceFailure("状态文件版本不兼容：\(state.version)")
            }
            guard state.tasks.count <= M10PersistedState.maxTasks else {
                throw M10EngineError.persistenceFailure("状态文件任务数量超限")
            }
            return state
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw M10EngineError.persistenceFailure("读取状态文件失败：\(error.localizedDescription)")
        }
    }

    public static func save(_ state: M10PersistedState, to url: URL) throws {
        try save(state, holding: DownloadStateLease(url))
    }

    static func save(_ state: M10PersistedState, holding lease: DownloadStateLease) throws {
        try lease.validate()
        do {
            let data = try makeEncoder().encode(state)
            try withExtendedLifetime(lease) { try data.write(to: lease.stateURL, options: [.atomic]) }
        } catch {
            throw M10EngineError.persistenceFailure("写入状态文件失败：\(error.localizedDescription)")
        }
    }

    public static func encodeBitmap(_ bits: PieceBitfield) -> Data {
        bits.data
    }

    public static func decodeBitmap(_ data: Data, pieceCount: Int) -> PieceBitfield {
        guard pieceCount > 0, data.count == (pieceCount + 7) / 8 else {
            return PieceBitfield(pieceCount: pieceCount)
        }
        return PieceBitfield(data: data, pieceCount: pieceCount) ?? PieceBitfield(pieceCount: pieceCount)
    }
}
