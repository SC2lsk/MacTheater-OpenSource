// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Snapshot.swift · 责任: 快照数据模型 / 规范化 digest / ULID

import ContractKit
import CryptoKit
import Foundation

/// 主机指纹。序列号只以 sha256 形式出现，快照中不存原始序列号。
public struct MTHostFingerprint: Codable, Sendable, Equatable {
    /// 产品名，例如 MacBook Neo。
    public let model: String
    /// 机型标识，例如 Mac17,5。
    public let modelId: String
    /// 系统版本，例如 `27.0 (26A428)`。
    public let macOS: String
    /// `sha256:<hex>`，由设备序列号派生。
    public let serialHash: String
    /// 芯片型号。
    public let cpu: String

    public init(model: String, modelId: String, macOS: String, serialHash: String, cpu: String) {
        self.model = model
        self.modelId = modelId
        self.macOS = macOS
        self.serialHash = serialHash
        self.cpu = cpu
    }
}

/// 快照 profile，用于区分注册表版本。
public struct MTStateProfile: Codable, Sendable, Equatable {
    public let name: String
    public let manifestVersion: Int

    public init(name: String = MTStateRegistry.profileName, manifestVersion: Int = MTStateRegistry.manifestVersion) {
        self.name = name
        self.manifestVersion = manifestVersion
    }
}

/// 类型化快照值。只允许标量、数组、对象，禁止命令与路径类型。
public enum MTStateValue: Codable, Sendable, Equatable {
    case bool(Bool)
    case int(Int64)
    case string(String)
    case object([String: MTStateValue])
    case array([MTStateValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Int64.self) {
            self = .int(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([MTStateValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: MTStateValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的状态值类型")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        }
    }

    /// 便于 CLI 展示的简短字符串。
    public var displayString: String {
        switch self {
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .string(let value): return value
        case .object(let value): return "{" + value.keys.sorted().joined(separator: ",") + "}"
        case .array(let value): return "[\(value.count)]"
        }
    }
}

/// 单键的采集状态。
public enum MTStateStatus: String, Codable, Sendable {
    /// 读到值。
    case ok
    /// 系统未设置该键（不是读取失败）。
    case unset
    /// 读取失败；不中断整批。
    case skipped
    /// C 类键只登记，不采集内容。
    case unsupported
}

/// 快照中的一个键值记录。
public struct MTStateRecord: Codable, Sendable, Equatable {
    public var type: MTStateValueType
    public var value: MTStateValue?
    public var `class`: MTStateClass
    public var source: String?
    public var status: MTStateStatus
    public var reason: String?

    public init(
        type: MTStateValueType,
        value: MTStateValue?,
        stateClass: MTStateClass,
        source: String? = nil,
        status: MTStateStatus = .ok,
        reason: String? = nil
    ) {
        self.type = type
        self.value = value
        self.`class` = stateClass
        self.source = source
        self.status = status
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case type, value, `class`, source, status, reason
    }

    /// 用于 diff 的语义比较：忽略 source，避免换读法造成假漂移。
    public func semanticallyEquals(_ other: MTStateRecord) -> Bool {
        type == other.type && `class` == other.`class` && status == other.status
            && value == other.value && reason == other.reason
    }

    /// 便于 `show` 与日志的人读摘要。
    public var summary: String {
        switch status {
        case .unsupported: return "unsupported"
        case .skipped: return "skipped"
        case .unset: return "unset"
        case .ok: return value?.displayString ?? "ok"
        }
    }
}

/// 采集耗时与规模，不参与 digest。
public struct MTStateMetrics: Codable, Sendable, Equatable {
    public var captureMs: Int
    public var keys: Int
    public var skipped: Int
    public var unsupported: Int

    public init(captureMs: Int, keys: Int, skipped: Int, unsupported: Int) {
        self.captureMs = captureMs
        self.keys = keys
        self.skipped = skipped
        self.unsupported = unsupported
    }
}

/// 不可变快照。
public struct MTStateSnapshot: Codable, Sendable, Equatable {
    public var schema: Int
    public var id: String
    public var seq: Int
    public var stage: String
    public var parent: String?
    public var createdAt: Date
    public var host: MTHostFingerprint
    public var profile: MTStateProfile
    public var note: String?
    public var values: [String: MTStateRecord]
    public var metrics: MTStateMetrics?
    /// 跨机型导入时被跳过的键；不参与语义 digest。
    public var importSkipped: [String]?
    /// 语义 digest：只覆盖 host.serialHash + profile + values。
    public var digest: String
    /// 文件级完整性：覆盖除自身外的全部字段；用于“改一字节即失败”。
    public var fileDigest: String?

    public init(
        schema: Int = 1,
        id: String,
        seq: Int,
        stage: String,
        parent: String? = nil,
        createdAt: Date = Date(),
        host: MTHostFingerprint,
        profile: MTStateProfile = MTStateProfile(),
        note: String? = nil,
        values: [String: MTStateRecord],
        metrics: MTStateMetrics? = nil,
        importSkipped: [String]? = nil,
        digest: String = "",
        fileDigest: String? = nil
    ) {
        self.schema = schema
        self.id = id
        self.seq = seq
        self.stage = stage
        self.parent = parent
        self.createdAt = createdAt
        self.host = host
        self.profile = profile
        self.note = note
        self.values = values
        self.metrics = metrics
        self.importSkipped = importSkipped
        self.digest = digest
        self.fileDigest = fileDigest
    }

    /// 重算并写回 digest。
    public mutating func seal() {
        digest = MTStateCanonical.digest(host: host, profile: profile, values: values)
    }

    /// 重新计算 digest，用于加载时校验。
    public func recomputedDigest() -> String {
        MTStateCanonical.digest(host: host, profile: profile, values: values)
    }

    /// 重算文件级完整性 digest（覆盖除 `fileDigest` 外的全部字段）。
    ///
    /// - Returns: `sha256:<hex>`。
    /// - Throws: 编码失败。
    /// - Note: 用排序键、无空白的规范编码，保证同一快照字节稳定。
    public func computedFileDigest() throws -> String {
        var copy = self
        copy.fileDigest = nil
        let encoder = MTJSONCoding.encoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(copy)
        let hash = SHA256.hash(data: data)
        return "sha256:" + hash.map { String(format: "%02x", $0) }.joined()
    }

    /// 校验结构版本、语义 digest 与文件级完整性。
    ///
    /// - Throws: `MT-14-002`：版本不支持、语义 digest 不符或文件完整性不符。
    public func verify() throws {
        guard schema == 1 else {
            throw MTError(
                code: "MT-14-002", message: "快照版本不支持", retryable: false,
                detail: "schema=\(schema)")
        }
        guard digest == recomputedDigest() else {
            throw MTError(
                code: "MT-14-002", message: "快照 digest 不匹配，文件可能已损坏", retryable: false,
                detail: "id=\(id)")
        }
        if let fileDigest, fileDigest != (try computedFileDigest()) {
            throw MTError(
                code: "MT-14-002", message: "快照文件完整性校验失败", retryable: false,
                detail: "id=\(id)")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schema, id, seq, stage, parent, createdAt, host, profile, note, values, metrics, importSkipped, digest, fileDigest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        id = try container.decode(String.self, forKey: .id)
        seq = try container.decode(Int.self, forKey: .seq)
        stage = try container.decode(String.self, forKey: .stage)
        parent = try container.decodeIfPresent(String.self, forKey: .parent)
        let created = try container.decode(String.self, forKey: .createdAt)
        guard let date = MTISO8601.date(from: created) else {
            throw DecodingError.dataCorruptedError(
                forKey: .createdAt, in: container, debugDescription: "非法 createdAt: \(created)")
        }
        createdAt = date
        host = try container.decode(MTHostFingerprint.self, forKey: .host)
        profile = try container.decode(MTStateProfile.self, forKey: .profile)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        values = try container.decode([String: MTStateRecord].self, forKey: .values)
        metrics = try container.decodeIfPresent(MTStateMetrics.self, forKey: .metrics)
        importSkipped = try container.decodeIfPresent([String].self, forKey: .importSkipped)
        digest = try container.decode(String.self, forKey: .digest)
        fileDigest = try container.decodeIfPresent(String.self, forKey: .fileDigest)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(id, forKey: .id)
        try container.encode(seq, forKey: .seq)
        try container.encode(stage, forKey: .stage)
        try container.encodeIfPresent(parent, forKey: .parent)
        try container.encode(MTISO8601.string(from: createdAt), forKey: .createdAt)
        try container.encode(host, forKey: .host)
        try container.encode(profile, forKey: .profile)
        try container.encodeIfPresent(note, forKey: .note)
        try container.encode(values, forKey: .values)
        try container.encodeIfPresent(metrics, forKey: .metrics)
        try container.encodeIfPresent(importSkipped, forKey: .importSkipped)
        try container.encode(digest, forKey: .digest)
        try container.encodeIfPresent(fileDigest, forKey: .fileDigest)
    }
}

/// 规范化 JSON 与 digest 计算。
///
/// digest 只覆盖 `host.serialHash + profile + values`，不含 seq/createdAt/note，
/// 因此同一台机器重复采集得到相同 digest。
public enum MTStateCanonical {
    /// 计算快照 digest。
    public static func digest(
        host: MTHostFingerprint,
        profile: MTStateProfile,
        values: [String: MTStateRecord]
    ) -> String {
        let payload = payload(host: host, profile: profile, values: values)
        let hash = SHA256.hash(data: Data(payload.utf8))
        return "sha256:" + hash.map { String(format: "%02x", $0) }.joined()
    }

    /// 生成参与 digest 的规范字符串；公开以便测试复算。
    public static func payload(
        host: MTHostFingerprint,
        profile: MTStateProfile,
        values: [String: MTStateRecord]
    ) -> String {
        var out = "{\"host\":{\"serialHash\":"
        out += quote(host.serialHash)
        out += "},\"profile\":{\"manifestVersion\":\(profile.manifestVersion),\"name\":"
        out += quote(profile.name)
        out += "},\"values\":{"
        let names = values.keys.sorted()
        for (index, name) in names.enumerated() {
            if index > 0 { out += "," }
            out += quote(name)
            out += ":"
            out += encodeRecord(values[name])
        }
        out += "}}"
        return out
    }

    private static func encodeRecord(_ record: MTStateRecord?) -> String {
        guard let record else { return "null" }
        var fields: [String] = []
        fields.append("\"class\":" + quote(record.`class`.rawValue))
        fields.append("\"type\":" + quote(record.type.rawValue))
        fields.append("\"status\":" + quote(record.status.rawValue))
        if let value = record.value {
            fields.append("\"value\":" + encode(value))
        }
        if let reason = record.reason {
            fields.append("\"reason\":" + quote(reason))
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func encode(_ value: MTStateValue) -> String {
        switch value {
        case .bool(let flag):
            return flag ? "true" : "false"
        case .int(let number):
            return String(number)
        case .string(let text):
            return quote(text)
        case .array(let items):
            return "[" + items.map(encode).joined(separator: ",") + "]"
        case .object(let object):
            let keys = object.keys.sorted()
            let body = keys.map { quote($0) + ":" + encode(object[$0] ?? .string("")) }.joined(separator: ",")
            return "{" + body + "}"
        }
    }

    /// JSON 字符串转义；非 ASCII 保留 UTF-8，保证跨平台稳定。
    public static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"":
                out += "\\\""
            case "\\":
                out += "\\\\"
            case "\n":
                out += "\\n"
            case "\r":
                out += "\\r"
            case "\t":
                out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }
}

/// ULID 生成器（26 字符 Crockford Base32，时间前缀可排序）。
public enum MTULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// 生成一个 ULID。
    ///
    /// - Parameter date: 时间前缀来源，默认当前时间。
    /// - Returns: 26 字符、可字典序排序的标识。
    /// - Note: 线程安全；只使用系统随机源。
    public static func generate(at date: Date = Date()) -> String {
        var millis = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        var characters = [Character](repeating: "0", count: 26)
        for index in (0..<10).reversed() {
            characters[index] = alphabet[Int(millis & 31)]
            millis >>= 5
        }
        var generator = SystemRandomNumberGenerator()
        for index in 10..<26 {
            characters[index] = alphabet[Int.random(in: 0..<32, using: &generator)]
        }
        return String(characters)
    }
}
