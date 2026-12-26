// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: M09Log.swift · 责任: 输入模块的结构化日志门面（可注入，便于隔离测试）

import CoreKit
import Foundation

/// 日志级别。与 CoreKit `MTLogLevel` 同序。
public enum M09LogLevel: String, Sendable, Comparable {
    case debug, info, warn, error, critical

    private var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .warn: 2
        case .error: 3
        case .critical: 4
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// M09 日志接口。生产实现走 CoreKit `MTLog`；隔离测试注入记录器。
public protocol M09Logging: Sendable {
    /// 提交一条结构化日志。
    ///
    /// - Parameters:
    ///   - level: 日志级别。
    ///   - event: 英文小写点分事件名，如 `input.gamepad.disconnect`。
    ///   - fields: 四字段之外的附加字符串字段。
    /// - Note: 不得传密码、明文输入文本等隐私字段；调用方负责脱敏。
    func log(_ level: M09LogLevel, _ event: String, _ fields: [String: String])
}

/// 生产日志：转发到 CoreKit `MTLog`。
public struct CoreKitM09Log: M09Logging {
    public init() {}

    public func log(_ level: M09LogLevel, _ event: String, _ fields: [String: String]) {
        switch level {
        case .debug: MTLog.debug(event, fields)
        case .info: MTLog.info(event, fields)
        case .warn: MTLog.warn(event, fields)
        case .error: MTLog.error(event, fields)
        case .critical: MTLog.critical(event, fields)
        }
    }
}

/// 空日志：不产生 IO，供隔离测试与纯逻辑使用。
public struct NullM09Log: M09Logging {
    public init() {}
    public func log(_ level: M09LogLevel, _ event: String, _ fields: [String: String]) {}
}

/// 内存记录器：隔离测试断言日志内容用，线程安全。
public final class RecordingM09Log: M09Logging, @unchecked Sendable {
    /// 一条被记录的日志。
    public struct Entry: Sendable, Equatable {
        public let level: M09LogLevel
        public let event: String
        public let fields: [String: String]
    }

    private let lock = NSLock()
    private var storage: [Entry] = []

    public init() {}

    public func log(_ level: M09LogLevel, _ event: String, _ fields: [String: String]) {
        lock.withLock { storage.append(Entry(level: level, event: event, fields: fields)) }
    }

    /// 已记录日志的拷贝；读取后不影响后续记录。
    public var entries: [Entry] { lock.withLock { storage } }
}
