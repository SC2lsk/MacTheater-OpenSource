// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Types.swift · 责任: 引擎错误、peer 地址、SHA1/hex、piece bitfield 等公共基础类型
//
// 说明：`EngineError` 以顶层名字实现，再在 BTDownloadEngine 内 typealias，
// 从而同时满足任务书里的 `BTDownloadEngine.EngineError` 调用写法。

import ContractKit
import CryptoKit
import Foundation

// MARK: - 错误

public enum M10EngineError: Error, LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case invalidTorrent(String)
    case unsupportedTorrent(String)
    case unsafePath(String)
    case invalidMagnet(String)
    case noTrackersForMagnet(String)
    case trackerFailure(String)
    case networkFailure(String)
    case timedOut(String)
    case protocolViolation(String)
    case storageFailure(String)
    case persistenceFailure(String)
    case taskNotFound(String)
    case notStarted
    case metadataUnavailable(String)
    case featureNotSupported(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let text): return "下载配置非法：\(text)"
        case .invalidTorrent(let text): return "种子文件非法：\(text)"
        case .unsupportedTorrent(let text): return "不支持的种子：\(text)"
        case .unsafePath(let text): return "种子里包含不安全路径：\(text)"
        case .invalidMagnet(let text): return "磁力链接非法：\(text)"
        case .noTrackersForMagnet(let text): return "磁力链接无法使用：\(text)"
        case .trackerFailure(let text): return "Tracker 响应失败：\(text)"
        case .networkFailure(let text): return "网络错误：\(text)"
        case .timedOut(let text): return "超时：\(text)"
        case .protocolViolation(let text): return "BT 协议错误：\(text)"
        case .storageFailure(let text): return "写入下载文件失败：\(text)"
        case .persistenceFailure(let text): return "下载状态持久化失败：\(text)"
        case .taskNotFound(let id): return "下载任务不存在：\(id)"
        case .notStarted: return "下载引擎尚未 start()"
        case .metadataUnavailable(let text): return "无法获取磁力元数据：\(text)"
        case .featureNotSupported(let text): return "本版本不支持：\(text)"
        }
    }

    /// 写入 `MTDownloadTask.error` 的契约错误。
    public var contractError: MTError {
        switch self {
        case .invalidTorrent, .unsupportedTorrent:
            return MTError(code: .torrentInvalid, message: errorDescription ?? "种子非法")
        case .invalidMagnet, .noTrackersForMagnet, .unsafePath, .invalidConfiguration:
            return MTError(code: .badRequest, message: errorDescription ?? "请求非法")
        case .trackerFailure, .networkFailure, .timedOut, .metadataUnavailable:
            return MTError(code: .timeout, message: errorDescription ?? "网络超时")
        case .taskNotFound:
            return MTError(code: .notFound, message: errorDescription ?? "任务不存在")
        case .featureNotSupported:
            return MTError(code: .dependencyUnavailable, message: errorDescription ?? "能力不可用")
        case .protocolViolation, .storageFailure, .persistenceFailure, .notStarted:
            return MTError(code: .internalError, message: errorDescription ?? "内部错误")
        }
    }
}

// MARK: - Peer 地址

public struct PeerAddress: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) throws {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 255, port > 0 else {
            throw M10EngineError.protocolViolation("非法 peer 地址")
        }
        self.host = trimmed
        self.port = port
    }

    /// tracker compact peers 用；调用方已保证输入合法。
    public init(uncheckedHost host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public var isLoopback: Bool {
        host == "127.0.0.1" || host == "::1" || host.lowercased() == "localhost"
    }
}

// MARK: - 哈希 / 编码

public enum M10Hash {
    public static func sha1(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    public static func sha1Hex(_ data: Data) -> String {
        hexString(sha1(data))
    }

    public static func hexString(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var output = [UInt8]()
        output.reserveCapacity(data.count * 2)
        for byte in data {
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    public static func data(fromHex string: String) -> Data? {
        let scalars = Array(string.utf8)
        guard scalars.count % 2 == 0 else { return nil }
        var output = [UInt8]()
        output.reserveCapacity(scalars.count / 2)
        var index = 0
        func nibble(_ value: UInt8) -> UInt8? {
            switch value {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): return value - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): return value - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): return value - UInt8(ascii: "A") + 10
            default: return nil
            }
        }
        while index < scalars.count {
            guard let high = nibble(scalars[index]), let low = nibble(scalars[index + 1]) else { return nil }
            output.append(high << 4 | low)
            index += 2
        }
        return Data(output)
    }

    /// RFC 4648 base32（无填充，大小写不敏感），用于 magnet 的 32 字符 btih。
    public static func data(fromBase32 string: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var lookup = [UInt8: UInt8]()
        for (index, byte) in alphabet.enumerated() { lookup[byte] = UInt8(index) }
        var buffer: UInt32 = 0
        var bits = 0
        var output = [UInt8]()
        for byte in Array(string.uppercased().utf8) where byte != UInt8(ascii: "=") {
            guard let value = lookup[byte] else { return nil }
            buffer = buffer << 5 | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((buffer >> UInt32(bits)) & 0xFF))
            }
        }
        return output.isEmpty ? nil : Data(output)
    }

    /// 每个非保留字符之外的字节都做 %XX（tracker 的 info_hash/peer_id 必须这样编码）。
    public static func percentEncode(_ data: Data) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var output = [UInt8]()
        output.reserveCapacity(data.count * 3)
        for byte in data {
            let unreserved = (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
                || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                || byte == UInt8(ascii: "-") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "~")
            if unreserved {
                output.append(byte)
            } else {
                output.append(UInt8(ascii: "%"))
                output.append(digits[Int(byte >> 4)])
                output.append(digits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    public static func percentDecode(_ string: String) -> String {
        let bytes = Array(string.utf8)
        var output = [UInt8]()
        output.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%"), index + 2 < bytes.count,
               let high = nibbleValue(bytes[index + 1]), let low = nibbleValue(bytes[index + 2]) {
                output.append(high << 4 | low)
                index += 3
            } else if byte == UInt8(ascii: "+") {
                output.append(UInt8(ascii: " "))
                index += 1
            } else {
                output.append(byte)
                index += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func nibbleValue(_ value: UInt8) -> UInt8? {
        switch value {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return value - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return value - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return value - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

// MARK: - Piece bitfield

/// 已完成/对端拥有的 piece 位图。位数固定为 piece 数量（最后字节多余位必须为 0）。
public struct PieceBitfield: Equatable, Sendable {
    private var bytes: [UInt8]
    public let pieceCount: Int

    public init(pieceCount: Int) {
        self.pieceCount = max(0, pieceCount)
        self.bytes = [UInt8](repeating: 0, count: (max(0, pieceCount) + 7) / 8)
    }

    public init?(data: Data, pieceCount: Int) {
        guard pieceCount >= 0 else { return nil }
        let expected = (pieceCount + 7) / 8
        guard data.count == expected else { return nil }
        let raw = [UInt8](data)
        if pieceCount % 8 != 0, let last = raw.last {
            let validMask: UInt8 = 0xFF << UInt8(8 - pieceCount % 8)
            guard last & ~validMask == 0 else { return nil }
        }
        self.pieceCount = pieceCount
        self.bytes = raw
    }

    public var data: Data { Data(bytes) }

    public var completedCount: Int {
        var count = 0
        for index in 0..<pieceCount where self[index] { count += 1 }
        return count
    }

    public var isComplete: Bool { completedCount == pieceCount }

    public subscript(index: Int) -> Bool {
        get {
            guard index >= 0, index < pieceCount else { return false }
            return bytes[index / 8] & (0x80 >> UInt8(index % 8)) != 0
        }
        set {
            guard index >= 0, index < pieceCount else { return }
            let mask: UInt8 = 0x80 >> UInt8(index % 8)
            if newValue { bytes[index / 8] |= mask } else { bytes[index / 8] &= ~mask }
        }
    }

    public mutating func setAll(_ value: Bool) {
        for index in 0..<pieceCount { self[index] = value }
    }

    public func firstCleared(from start: Int = 0) -> Int? {
        guard pieceCount > 0 else { return nil }
        for index in max(0, start)..<pieceCount where !self[index] { return index }
        return nil
    }

    public func hasAny(_ other: PieceBitfield) -> Bool {
        guard other.pieceCount == pieceCount else { return false }
        for index in 0..<pieceCount where other[index] && !self[index] { return true }
        return false
    }
}

// MARK: - 协议常量

enum M10Protocol {
    static let blockSize = 16 * 1024
    static let maxMessageSize = 4 * 1024 * 1024
    static let maxMetadataSize = 8 * 1024 * 1024
    static let maxPeersPerTask = 100
    static let maxInboundConnections = 200
    static let maxTrackers = 32
    static let maxSuffixAttempts = 500
    static let handshakeTimeout: TimeInterval = 10
    static let connectTimeout: TimeInterval = 8
    static let requestWindow = 8
    static let badPieceLimit = 3
    static let announceFloor: TimeInterval = 10
}
