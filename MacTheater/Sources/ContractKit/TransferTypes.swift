// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: TransferTypes.swift · 责任: 下载任务与通用作业
//
// 冻结契约。

import Foundation

public enum MTDownloadState: String, Codable, Sendable {
    case queued, downloading, seeding, pendingMigrate, migrating, migrated, paused, failed
}

public struct MTDownloadTask: Codable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var sizeBytes: Int64
    public var downloadedBytes: Int64
    public var rateBps: Int64
    public var state: MTDownloadState
    public var seededSeconds: Int
    public var localPath: String
    public var nasTarget: String?
    /// 搬迁入库后回填，与本地路径解耦
    public var itemId: String?
    public var error: MTError?
    public var addedAt: Date
    public var completedAt: Date?

    public init(
        id: String, name: String, sizeBytes: Int64 = 0, downloadedBytes: Int64 = 0,
        rateBps: Int64 = 0, state: MTDownloadState = .queued, seededSeconds: Int = 0,
        localPath: String, nasTarget: String? = nil, itemId: String? = nil,
        error: MTError? = nil, addedAt: Date = Date(), completedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.sizeBytes = sizeBytes
        self.downloadedBytes = downloadedBytes
        self.rateBps = rateBps
        self.state = state
        self.seededSeconds = seededSeconds
        self.localPath = localPath
        self.nasTarget = nasTarget
        self.itemId = itemId
        self.error = error
        self.addedAt = addedAt
        self.completedAt = completedAt
    }
}

public struct MTLimits: Codable, Sendable {
    public var downBps: Int64
    public var upBps: Int64
    public var seedMinSeconds: Int
    /// 形如 `["02:00-08:00"]`
    public var schedule: [String]

    public init(downBps: Int64 = 0, upBps: Int64 = 0,
                seedMinSeconds: Int = 86_400, schedule: [String] = []) {
        self.downBps = downBps
        self.upBps = upBps
        self.seedMinSeconds = seedMinSeconds
        self.schedule = schedule
    }
}

public struct MTMigrateSchedule: Codable, Sendable {
    /// 形如 `["04:00"]`，24 小时制，可多个
    public var windows: [String]
    public var highWaterPct: Int
    public var lowWaterPct: Int

    public init(windows: [String] = ["04:00"], highWaterPct: Int = 80, lowWaterPct: Int = 60) {
        self.windows = windows
        self.highWaterPct = highWaterPct
        self.lowWaterPct = lowWaterPct
    }
}

public enum MTJobKind: String, Codable, Sendable {
    case migrate, scrape, index, precopy
}

public enum MTJobState: String, Codable, Sendable {
    case running, ok, failed, cancelled
}

public struct MTJob: Codable, Sendable, Identifiable {
    public let id: String
    public let kind: MTJobKind
    public var state: MTJobState
    /// 0.0 … 1.0
    public var progress: Double
    public var startedAt: Date
    public var endedAt: Date?
    public var message: String?
    public var error: MTError?

    public init(id: String, kind: MTJobKind, state: MTJobState = .running,
                progress: Double = 0, startedAt: Date = Date(),
                endedAt: Date? = nil, message: String? = nil, error: MTError? = nil) {
        self.id = id
        self.kind = kind
        self.state = state
        self.progress = progress
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.message = message
        self.error = error
    }
}
