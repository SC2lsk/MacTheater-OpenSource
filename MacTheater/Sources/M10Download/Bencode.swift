// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Bencode.swift · 责任: 严格、有上限的 bencode 编解码（供 .torrent / tracker / BEP9 使用）
//
// 设计要点：
// - 解析器直接工作在字节上，并记录每个值在原始 Data 中的区间；
//   metainfo 的 infohash 必须是对 info 字典的**原始字节**做 SHA1，不能重编码。
// - 输入、字符串、集合、深度均有上限，恶意 torrent 不会导致内存/栈失控。

import Foundation

/// bencode 值。字典在 Swift 中无序；编码时按 key 的 UTF-8 字节序排序（规范要求）。
public enum BencodeValue: Equatable, Sendable {
    case integer(Int64)
    case string(Data)
    case list([BencodeValue])
    case dictionary([String: BencodeValue])

    public var integerValue: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }

    public var stringValue: String? {
        if case .string(let data) = self { return String(data: data, encoding: .utf8) }
        return nil
    }

    public var dataValue: Data? {
        if case .string(let data) = self { return data }
        return nil
    }

    public var listValue: [BencodeValue]? {
        if case .list(let list) = self { return list }
        return nil
    }

    public var dictionaryValue: [String: BencodeValue]? {
        if case .dictionary(let dict) = self { return dict }
        return nil
    }
}

public enum BencodeError: Error, LocalizedError, Sendable, Equatable {
    case unexpectedEnd
    case trailingBytes
    case invalidInteger
    case invalidLengthPrefix
    case lengthTooLarge
    case invalidDictionaryKey
    case depthLimitExceeded
    case sizeLimitExceeded
    case collectionTooLarge

    public var errorDescription: String? {
        switch self {
        case .unexpectedEnd: return "bencode 数据意外结束"
        case .trailingBytes: return "bencode 数据后存在多余字节"
        case .invalidInteger: return "bencode 整数格式非法"
        case .invalidLengthPrefix: return "bencode 字符串长度前缀非法"
        case .lengthTooLarge: return "bencode 字符串长度超限"
        case .invalidDictionaryKey: return "bencode 字典键不是合法 UTF-8 字符串"
        case .depthLimitExceeded: return "bencode 嵌套深度超限"
        case .sizeLimitExceeded: return "bencode 输入超限"
        case .collectionTooLarge: return "bencode 集合元素数量超限"
        }
    }
}

/// 顶层字典 + 每个直接子值的原始字节区间。`.torrent` 的 info 原始字节由这里取出。
public struct BencodeDocument: Sendable {
    public let value: BencodeValue
    public let entries: [String: BencodeValue]
    private let ranges: [String: Range<Int>]
    private let bytes: [UInt8]

    init(value: BencodeValue, entries: [String: BencodeValue], ranges: [String: Range<Int>], bytes: [UInt8]) {
        self.value = value
        self.entries = entries
        self.ranges = ranges
        self.bytes = bytes
    }

    /// 顶层键对应的**原始**字节（未重编码）。
    public func rawValue(forKey key: String) -> Data? {
        guard let range = ranges[key], range.lowerBound >= 0, range.upperBound <= bytes.count else { return nil }
        return Data(bytes[range])
    }

    public func rawRange(forKey key: String) -> Range<Int>? { ranges[key] }
}

public enum Bencode {
    public static let maxDepth = 32
    public static let maxInputBytes = 32 << 20          // 32 MiB
    public static let maxStringBytes = 16 << 20         // 16 MiB（BEP9 metadata 上限 8 MiB，留余量）
    public static let maxCollectionEntries = 1_000_000
    public static let maxDictionaryKeys = 100_000

    // MARK: - 解码

    public static func decode(_ data: Data) throws -> BencodeValue {
        let (value, consumed) = try decodePrefix(data)
        guard consumed == data.count else { throw BencodeError.trailingBytes }
        return value
    }

    /// 解析一个 bencode 值，返回 (值, 消费的字节数)。BEP9 的扩展消息需要一个 bencode 前缀 + 尾部原始数据。
    public static func decodePrefix(_ data: Data) throws -> (BencodeValue, Int) {
        guard data.count <= maxInputBytes else { throw BencodeError.sizeLimitExceeded }
        var parser = Parser(bytes: [UInt8](data))
        let value = try parser.parseValue(depth: 0)
        return (value, parser.index)
    }

    /// 解析顶层字典，并记录每个直接子值的原始字节区间。
    public static func decodeDictionary(_ data: Data) throws -> BencodeDocument {
        guard data.count <= maxInputBytes else { throw BencodeError.sizeLimitExceeded }
        let bytes = [UInt8](data)
        var parser = Parser(bytes: bytes)
        guard parser.peek() == UInt8(ascii: "d") else { throw BencodeError.unexpectedEnd }
        parser.index += 1
        var entries: [String: BencodeValue] = [:]
        var ranges: [String: Range<Int>] = [:]
        while true {
            guard let byte = parser.peek() else { throw BencodeError.unexpectedEnd }
            if byte == UInt8(ascii: "e") { parser.index += 1; break }
            let keyData = try parser.parseString()
            guard let key = String(data: keyData, encoding: .utf8) else { throw BencodeError.invalidDictionaryKey }
            let start = parser.index
            let value = try parser.parseValue(depth: 1)
            entries[key] = value
            ranges[key] = start..<parser.index
            if entries.count > maxDictionaryKeys { throw BencodeError.collectionTooLarge }
        }
        guard parser.index == bytes.count else { throw BencodeError.trailingBytes }
        return BencodeDocument(value: .dictionary(entries), entries: entries,
                               ranges: ranges, bytes: bytes)
    }

    // MARK: - 编码

    public static func encode(_ value: BencodeValue) -> Data {
        var output = [UInt8]()
        output.reserveCapacity(256)
        append(value, to: &output)
        return Data(output)
    }

    public static func encodeDictionary(_ dictionary: [String: BencodeValue]) -> Data {
        encode(.dictionary(dictionary))
    }

    private static func append(_ value: BencodeValue, to output: inout [UInt8]) {
        switch value {
        case .integer(let number):
            output.append(UInt8(ascii: "i"))
            output.append(contentsOf: Array(String(number).utf8))
            output.append(UInt8(ascii: "e"))
        case .string(let data):
            output.append(contentsOf: Array(String(data.count).utf8))
            output.append(UInt8(ascii: ":"))
            output.append(contentsOf: data)
        case .list(let list):
            output.append(UInt8(ascii: "l"))
            for element in list { append(element, to: &output) }
            output.append(UInt8(ascii: "e"))
        case .dictionary(let dict):
            output.append(UInt8(ascii: "d"))
            let keys = dict.keys.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            for key in keys {
                append(.string(Data(key.utf8)), to: &output)
                append(dict[key] ?? .integer(0), to: &output)
            }
            output.append(UInt8(ascii: "e"))
        }
    }
}

// MARK: - 解析器

struct Parser {
    let bytes: [UInt8]
    var index = 0

    func peek() -> UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func parseValue(depth: Int) throws -> BencodeValue {
        guard depth <= Bencode.maxDepth else { throw BencodeError.depthLimitExceeded }
        guard let byte = peek() else { throw BencodeError.unexpectedEnd }
        switch byte {
        case UInt8(ascii: "i"):
            return .integer(try parseInteger())
        case UInt8(ascii: "l"):
            index += 1
            var list: [BencodeValue] = []
            while true {
                guard let next = peek() else { throw BencodeError.unexpectedEnd }
                if next == UInt8(ascii: "e") { index += 1; break }
                list.append(try parseValue(depth: depth + 1))
                if list.count > Bencode.maxCollectionEntries { throw BencodeError.collectionTooLarge }
            }
            return .list(list)
        case UInt8(ascii: "d"):
            index += 1
            var dict: [String: BencodeValue] = [:]
            while true {
                guard let next = peek() else { throw BencodeError.unexpectedEnd }
                if next == UInt8(ascii: "e") { index += 1; break }
                let keyData = try parseString()
                guard let key = String(data: keyData, encoding: .utf8) else {
                    throw BencodeError.invalidDictionaryKey
                }
                dict[key] = try parseValue(depth: depth + 1)
                if dict.count > Bencode.maxDictionaryKeys { throw BencodeError.collectionTooLarge }
            }
            return .dictionary(dict)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .string(try parseString())
        default:
            throw BencodeError.invalidLengthPrefix
        }
    }

    mutating func parseInteger() throws -> Int64 {
        index += 1 // 'i'
        var negative = false
        guard let first = peek() else { throw BencodeError.unexpectedEnd }
        if first == UInt8(ascii: "-") {
            negative = true
            index += 1
        }
        var digits: [UInt8] = []
        while let byte = peek(), byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
            digits.append(byte)
            index += 1
            if digits.count > 20 { throw BencodeError.invalidInteger }
        }
        guard peek() == UInt8(ascii: "e") else { throw BencodeError.invalidInteger }
        index += 1
        guard !digits.isEmpty else { throw BencodeError.invalidInteger }
        if digits.count > 1 && digits[0] == UInt8(ascii: "0") { throw BencodeError.invalidInteger }
        if negative && digits == [UInt8(ascii: "0")] { throw BencodeError.invalidInteger }
        guard let magnitude = Int64(String(decoding: digits, as: UTF8.self)) else {
            throw BencodeError.invalidInteger
        }
        return negative ? -magnitude : magnitude
    }

    mutating func parseString() throws -> Data {
        var length: Int = 0
        var digitCount = 0
        while let byte = peek(), byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
            length = length * 10 + Int(byte - UInt8(ascii: "0"))
            if length > Bencode.maxStringBytes { throw BencodeError.lengthTooLarge }
            digitCount += 1
            if digitCount > 9 { throw BencodeError.lengthTooLarge }
            index += 1
        }
        guard digitCount > 0, peek() == UInt8(ascii: ":") else { throw BencodeError.invalidLengthPrefix }
        if digitCount > 1 && bytes[index - digitCount] == UInt8(ascii: "0") {
            throw BencodeError.invalidLengthPrefix
        }
        index += 1
        guard length <= bytes.count - index else { throw BencodeError.unexpectedEnd }
        let result = Data(bytes[index..<(index + length)])
        index += length
        return result
    }
}
