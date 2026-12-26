// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: StorageTypes.swift · 责任: 缓存条目与存储池状态
//
// 冻结契约。

import Foundation

public enum MTCacheState: String, Codable, Sendable {
    case none, partial, complete, pinned, stale
}

public enum MTPinReason: String, Codable, Sendable {
    case user, manualCopy
}

public struct MTCacheEntry: Codable, Sendable, Identifiable {
    /// `sha1(provider|uri|size|mtime)`
    public var id: String { key }
    public let key: String
    public let itemId: String
    public var state: MTCacheState
    public var bytesCached: Int64
    public var bytesTotal: Int64
    public var poolBytes: Int64
    public var createdAt: Date
    public var lastAccessAt: Date
    public var pinReason: MTPinReason?
    /// 剧集/会话分组键，用于整组淘汰（FR-CACHE-18）
    public var sessionKey: String?

    public init(
        key: String, itemId: String, state: MTCacheState,
        bytesCached: Int64, bytesTotal: Int64, poolBytes: Int64,
        createdAt: Date, lastAccessAt: Date,
        pinReason: MTPinReason? = nil, sessionKey: String? = nil
    ) {
        self.key = key
        self.itemId = itemId
        self.state = state
        self.bytesCached = bytesCached
        self.bytesTotal = bytesTotal
        self.poolBytes = poolBytes
        self.createdAt = createdAt
        self.lastAccessAt = lastAccessAt
        self.pinReason = pinReason
        self.sessionKey = sessionKey
    }
}

public enum MTPoolState: String, Codable, Sendable {
    case normal, high, full, blocked
}

public struct MTPoolStatus: Codable, Sendable {
    public let capacityBytes: Int64
    public let usedBytes: Int64
    public let cacheBytes: Int64
    /// 不可再生数据（未搬迁下载）。任何清理不得删除。
    public let stagingBytes: Int64
    public let systemFreeBytes: Int64
    public let highWaterPct: Int
    public let lowWaterPct: Int
    public let state: MTPoolState
    public let writeBytesToday: Int64

    /// **UI 必须展示这个数**：实际可用于缓存的容量。
    public var cacheWritableBytes: Int64 { max(0, capacityBytes - stagingBytes) }

    public init(
        capacityBytes: Int64, usedBytes: Int64, cacheBytes: Int64, stagingBytes: Int64,
        systemFreeBytes: Int64, highWaterPct: Int = 80, lowWaterPct: Int = 60,
        state: MTPoolState = .normal, writeBytesToday: Int64 = 0
    ) {
        self.capacityBytes = capacityBytes
        self.usedBytes = usedBytes
        self.cacheBytes = cacheBytes
        self.stagingBytes = stagingBytes
        self.systemFreeBytes = systemFreeBytes
        self.highWaterPct = highWaterPct
        self.lowWaterPct = lowWaterPct
        self.state = state
        self.writeBytesToday = writeBytesToday
    }
}

/// 触发一：开播前判定。
public struct MTCachePlanRequest: Codable, Sendable {
    public let itemId: String
    public let sizeBytes: Int64
    public let estimatedPeakBps: Int64

    public init(itemId: String, sizeBytes: Int64, estimatedPeakBps: Int64) {
        self.itemId = itemId
        self.sizeBytes = sizeBytes
        self.estimatedPeakBps = estimatedPeakBps
    }
}

public struct MTCachePlan: Codable, Sendable {
    public let mode: MTCacheMode
    public let reason: String
    /// R₀ = 预读吞吐 ÷ (平均码率 × 1.6)
    public let r0: Double

    public init(mode: MTCacheMode, reason: String, r0: Double) {
        self.mode = mode
        self.reason = reason
        self.r0 = r0
    }
}

/// 触发二：播放中上报，返回是否升级。
public struct MTCacheObserveRequest: Codable, Sendable {
    public let cacheKey: String
    public let throughputBps: Int64
    public let consumeRateBps: Int64

    public init(cacheKey: String, throughputBps: Int64, consumeRateBps: Int64) {
        self.cacheKey = cacheKey
        self.throughputBps = throughputBps
        self.consumeRateBps = consumeRateBps
    }
}

public enum MTCacheAction: String, Codable, Sendable {
    case keep, escalateToB, escalateToC, promptCopy, downgradeToA
}

public struct MTCacheObserveResult: Codable, Sendable {
    public let mode: MTCacheMode
    public let action: MTCacheAction
    /// R = 吞吐 ÷ 消费速率
    public let r: Double
    public let reason: String

    public init(mode: MTCacheMode, action: MTCacheAction, r: Double, reason: String) {
        self.mode = mode
        self.action = action
        self.r = r
        self.reason = reason
    }
}

public struct MTWriteStats: Codable, Sendable {
    public let totalBytesWritten: Int64
    public let writeBytesToday: Int64
    public let writeCapBytesPerDay: Int64
    /// 粗略寿命估算（按 100TBW 保守值）
    public let estimatedLifeUsedPct: Double

    public init(totalBytesWritten: Int64, writeBytesToday: Int64,
                writeCapBytesPerDay: Int64, estimatedLifeUsedPct: Double) {
        self.totalBytesWritten = totalBytesWritten
        self.writeBytesToday = writeBytesToday
        self.writeCapBytesPerDay = writeCapBytesPerDay
        self.estimatedLifeUsedPct = estimatedLifeUsedPct
    }
}
