// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: Envelope.swift · 责任: 统一响应包络 / 错误 / JSON 编码策略
//
// 本文件属于**冻结契约**。执行模型不得修改字段名与类型，不得删除任何 case。
// 新增错误码需在 docs/02-工程/01-接口契约_v0.1.md §5 登记后再加。

import Foundation

// MARK: - 统一包络

public struct MTEnvelope<T: Codable & Sendable>: Codable, Sendable {
    public let ok: Bool
    public let data: T?
    public let error: MTError?
    public let traceId: String

    public init(ok: Bool, data: T?, error: MTError?, traceId: String) {
        self.ok = ok
        self.data = data
        self.error = error
        self.traceId = traceId
    }

    public static func success(_ data: T, traceId: String) -> MTEnvelope<T> {
        .init(ok: true, data: data, error: nil, traceId: traceId)
    }

    public static func failure(_ error: MTError, traceId: String) -> MTEnvelope<T> {
        .init(ok: false, data: nil, error: error, traceId: traceId)
    }
}

// MARK: - 错误

public struct MTError: Error, Codable, Sendable, LocalizedError {
    /// 形如 `MT-04-001`。已知码见 `MTErrorCode`，未知码按字符串透传。
    public let code: String
    public let message: String
    public let retryable: Bool
    public let detail: String?

    public var errorDescription: String? { message }

    public var knownCode: MTErrorCode? { MTErrorCode(rawValue: code) }

    public init(code: MTErrorCode, message: String, detail: String? = nil) {
        self.code = code.rawValue
        self.message = message
        self.retryable = code.retryable
        self.detail = detail
    }

    public init(code: String, message: String, retryable: Bool, detail: String? = nil) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.detail = detail
    }
}

public enum MTErrorCode: String, Codable, Sendable, CaseIterable {
    // 平台
    case configKeyMissing = "MT-00-001"
    case dependencyUnavailable = "MT-00-002"
    case contractVersionMismatch = "MT-00-003"
    case badRequest = "MT-00-004"
    case notFound = "MT-00-005"
    case timeout = "MT-00-006"
    case rateLimited = "MT-00-007"
    case internalError = "MT-00-008"
    // 存储池
    case poolFull = "MT-04-001"
    case poolCapacityInvalid = "MT-04-002"
    case cacheEntryMissing = "MT-04-003"
    case cacheNotEvictable = "MT-04-004"
    case writeCapReached = "MT-04-005"
    case precopyInProgress = "MT-04-006"
    // NAS
    case nasNotMounted = "MT-05-001"
    case nasCredentialInvalid = "MT-05-002"
    case nasReadOnly = "MT-05-003"
    case uploadInterrupted = "MT-05-004"
    case targetExists = "MT-05-010"
    // 媒体库
    case itemMissing = "MT-06-001"
    case fingerprintUnrecognized = "MT-06-002"
    // 下载
    case torrentInvalid = "MT-10-001"
    case migrateTargetConflict = "MT-10-002"
    case migrateSuspended = "MT-10-003"
    // AI
    case modelNotLoaded = "MT-11-001"
    case modelInsufficientMemory = "MT-11-002"
    case modelOutputInvalid = "MT-11-003"
    // 资源发现
    case adapterMissing = "MT-12-001"
    case siteRejected = "MT-12-002"
    // 运维
    case preflightUnrecoverable = "MT-14-001"

    public var retryable: Bool {
        switch self {
        case .dependencyUnavailable, .timeout, .rateLimited,
             .uploadInterrupted, .nasNotMounted,
             .migrateSuspended, .modelInsufficientMemory,
             .modelOutputInvalid, .siteRejected, .precopyInProgress:
            return true
        default:
            return false
        }
    }
}

// MARK: - JSON 策略

public enum MTJSONCoding {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(MTISO8601.string(from: date))
        }
        e.outputFormatting = [.withoutEscapingSlashes]
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            guard let date = MTISO8601.date(from: s) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "非法时间格式: \(s)")
            }
            return date
        }
        return d
    }
}

public enum MTISO8601 {
    private static var formatter: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    public static func string(from date: Date) -> String { formatter.string(from: date) }
    public static func date(from string: String) -> Date? { formatter.date(from: string) }
}

// MARK: - 通用 JSON 值（事件负载 / 适配器参数）

public enum MTJSON: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([MTJSON])
    case object([String: MTJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let v = try? c.decode(Bool.self) { self = .bool(v); return }
        if let v = try? c.decode(Double.self) { self = .number(v); return }
        if let v = try? c.decode(String.self) { self = .string(v); return }
        if let v = try? c.decode([MTJSON].self) { self = .array(v); return }
        if let v = try? c.decode([String: MTJSON].self) { self = .object(v); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "无法识别的 JSON 值")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    public subscript(key: String) -> MTJSON? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }

    public var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    public var doubleValue: Double? { if case .number(let v) = self { return v }; return nil }
    public var intValue: Int? { if case .number(let v) = self { return Int(v) }; return nil }
    public var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }
}
