// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: SignalTypes.swift · 责任: 告警 / 健康 / 事件 / 电源状态
//
// 冻结契约。

import Foundation

// MARK: - 告警

public enum MTAlertSeverity: String, Codable, Sendable {
    case info, warn, critical
}

/// 呈现方式由**上报方建议、M13 裁决**。播放态一律降级（FR-MEM-03）。
public enum MTAlertSurface: String, Codable, Sendable {
    case toast, overlay, silent
}

public struct MTAlertAction: Codable, Sendable {
    public let id: String
    public let label: String
    /// 契约内动作 ID，如 `unloadModel` / `runMigration` / `openPool`
    public let command: String

    public init(id: String, label: String, command: String) {
        self.id = id
        self.label = label
        self.command = command
    }
}

public struct MTAlert: Codable, Sendable, Identifiable {
    public let id: String
    public let severity: MTAlertSeverity
    public let code: String
    public let title: String
    public let detail: String
    public var surface: MTAlertSurface
    public let actions: [MTAlertAction]
    /// 限频键：同 key 30 分钟内只弹一次
    public let dedupeKey: String
    public let ttlSec: Int
    public let createdAt: Date

    public init(id: String, severity: MTAlertSeverity, code: String,
                title: String, detail: String, surface: MTAlertSurface,
                actions: [MTAlertAction] = [], dedupeKey: String,
                ttlSec: Int = 15, createdAt: Date = Date()) {
        self.id = id
        self.severity = severity
        self.code = code
        self.title = title
        self.detail = detail
        self.surface = surface
        self.actions = actions
        self.dedupeKey = dedupeKey
        self.ttlSec = ttlSec
        self.createdAt = createdAt
    }
}

// MARK: - 健康

public enum MTHealthStatus: String, Codable, Sendable {
    case ok, degraded, down
}

public struct MTCheck: Codable, Sendable {
    public let name: String
    public let ok: Bool
    public let detail: String?

    public init(name: String, ok: Bool, detail: String? = nil) {
        self.name = name
        self.ok = ok
        self.detail = detail
    }
}

public struct MTHealth: Codable, Sendable {
    public let module: String
    public let status: MTHealthStatus
    public let version: String
    public let uptimeSec: Int
    public let rssBytes: Int64
    public let checks: [MTCheck]
    public let metrics: [String: Double]

    public init(module: String, status: MTHealthStatus, version: String,
                uptimeSec: Int, rssBytes: Int64, checks: [MTCheck] = [],
                metrics: [String: Double] = [:]) {
        self.module = module
        self.status = status
        self.version = version
        self.uptimeSec = uptimeSec
        self.rssBytes = rssBytes
        self.checks = checks
        self.metrics = metrics
    }
}

// MARK: - 事件

/// SSE 帧。`payload` 一律用 `MTJSON`，超过 64KB 的对象必须改为传 ID。
public struct MTEvent: Codable, Sendable {
    public let topic: String
    public let ts: Date
    public let payload: MTJSON

    public init(topic: String, ts: Date = Date(), payload: MTJSON = .object([:])) {
        self.topic = topic
        self.ts = ts
        self.payload = payload
    }
}

public enum MTEventTopic {
    public static let poolChanged = "pool.changed"
    public static let cacheMode = "cache.mode"
    public static let cacheEntry = "cache.entry"
    public static let nasMount = "nas.mount"
    public static let nasScan = "nas.scan"
    public static let libraryItem = "library.item"
    public static let downloadTask = "download.task"
    public static let downloadMigrate = "download.migrate"
    public static let aiState = "ai.state"
    public static let discoveryHit = "discovery.hit"
    public static let systemAlert = "system.alert"
    public static let systemHealth = "system.health"
}

// MARK: - 电源（M01 XPC 契约）

public struct MTPowerState: Codable, Sendable {
    public let onAC: Bool
    public let batteryPct: Int
    public let lidClosed: Bool
    public let sleepDisabled: Bool
    public let thermalPressure: String

    public init(onAC: Bool, batteryPct: Int, lidClosed: Bool,
                sleepDisabled: Bool, thermalPressure: String) {
        self.onAC = onAC
        self.batteryPct = batteryPct
        self.lidClosed = lidClosed
        self.sleepDisabled = sleepDisabled
        self.thermalPressure = thermalPressure
    }
}

public struct MTApplianceProfile: Codable, Sendable {
    public let neverSleep: Bool
    public let displaySleepMinutes: Int
    public let autoLoginExpected: Bool
    public let chargeLimitPct: Int?

    public init(neverSleep: Bool = true, displaySleepMinutes: Int = 10,
                autoLoginExpected: Bool = true, chargeLimitPct: Int? = 80) {
        self.neverSleep = neverSleep
        self.displaySleepMinutes = displaySleepMinutes
        self.autoLoginExpected = autoLoginExpected
        self.chargeLimitPct = chargeLimitPct
    }
}
