// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: PeerWire.swift · 责任: BitTorrent peer wire 协议编解码（handshake / 消息 / BEP10 / BEP9）
//
// 上限：单条消息 4 MiB，metadata 8 MiB；所有长度前缀在解码阶段校验，不信任对端。

import Foundation

// MARK: - 握手

public struct PeerHandshake: Equatable, Sendable {
    public static let protocolString = "BitTorrent protocol"
    public static let length = 68
    /// BEP10 扩展协议：reserved[5] bit 0x10。
    public static let extendedReservedFlag: UInt8 = 0x10

    public var infoHash: Data
    public var peerID: Data
    public var reserved: [UInt8]

    public init(infoHash: Data, peerID: Data, reserved: [UInt8]? = nil) throws {
        guard infoHash.count == 20 else { throw M10EngineError.protocolViolation("info_hash 必须 20 字节") }
        guard peerID.count == 20 else { throw M10EngineError.protocolViolation("peer_id 必须 20 字节") }
        self.infoHash = infoHash
        self.peerID = peerID
        if let reserved {
            guard reserved.count == 8 else { throw M10EngineError.protocolViolation("reserved 必须 8 字节") }
            self.reserved = reserved
        } else {
            var flags = [UInt8](repeating: 0, count: 8)
            flags[5] |= Self.extendedReservedFlag
            self.reserved = flags
        }
    }

    public var supportsExtended: Bool { reserved[5] & Self.extendedReservedFlag != 0 }

    public func encoded() -> Data {
        var data = Data()
        data.reserveCapacity(Self.length)
        data.append(UInt8(Self.protocolString.utf8.count))
        data.append(contentsOf: Self.protocolString.utf8)
        data.append(contentsOf: reserved)
        data.append(infoHash)
        data.append(peerID)
        return data
    }

    public static func decode(_ data: Data) throws -> PeerHandshake {
        guard data.count == length else {
            throw M10EngineError.protocolViolation("握手长度应为 68，实际 \(data.count)")
        }
        let bytes = [UInt8](data)
        guard bytes[0] == UInt8(protocolString.utf8.count) else {
            throw M10EngineError.protocolViolation("握手协议长度非法")
        }
        let protocolBytes = Array(protocolString.utf8)
        guard Array(bytes[1..<20]) == protocolBytes else {
            throw M10EngineError.protocolViolation("对端不是 BitTorrent 协议")
        }
        let reserved = Array(bytes[20..<28])
        let infoHash = Data(bytes[28..<48])
        let peerID = Data(bytes[48..<68])
        return try PeerHandshake(infoHash: infoHash, peerID: peerID, reserved: reserved)
    }
}

// MARK: - 消息

public enum PeerMessage: Equatable, Sendable {
    case keepAlive
    case choke
    case unchoke
    case interested
    case notInterested
    case have(index: Int)
    case bitfield(Data)
    case request(index: Int, begin: Int, length: Int)
    case piece(index: Int, begin: Int, block: Data)
    case cancel(index: Int, begin: Int, length: Int)
    case port(UInt16)
    case extended(id: UInt8, payload: Data)
    case unknown(id: UInt8, payload: Data)
}

public enum PeerWireCodec {
    public static let maxMessageLength = M10Protocol.maxMessageSize

    public static func encode(_ message: PeerMessage) -> Data {
        switch message {
        case .keepAlive:
            return Data([0, 0, 0, 0])
        case .choke:
            return framed(Data([0]))
        case .unchoke:
            return framed(Data([1]))
        case .interested:
            return framed(Data([2]))
        case .notInterested:
            return framed(Data([3]))
        case .have(let index):
            var payload = simple(id: 4)
            appendUInt32(UInt32(clamping: index), to: &payload)
            return framed(payload)
        case .bitfield(let data):
            var payload = Data([5])
            payload.append(data)
            return framed(payload)
        case .request(let index, let begin, let length):
            var payload = simple(id: 6)
            appendUInt32(UInt32(clamping: index), to: &payload)
            appendUInt32(UInt32(clamping: begin), to: &payload)
            appendUInt32(UInt32(clamping: length), to: &payload)
            return framed(payload)
        case .piece(let index, let begin, let block):
            var payload = simple(id: 7)
            appendUInt32(UInt32(clamping: index), to: &payload)
            appendUInt32(UInt32(clamping: begin), to: &payload)
            payload.append(block)
            return framed(payload)
        case .cancel(let index, let begin, let length):
            var payload = simple(id: 8)
            appendUInt32(UInt32(clamping: index), to: &payload)
            appendUInt32(UInt32(clamping: begin), to: &payload)
            appendUInt32(UInt32(clamping: length), to: &payload)
            return framed(payload)
        case .port(let port):
            var payload = simple(id: 9)
            payload.append(UInt8(port >> 8))
            payload.append(UInt8(port & 0xFF))
            return framed(payload)
        case .extended(let id, let payload):
            var body = Data([20, id])
            body.append(payload)
            return framed(body)
        case .unknown(let id, let payload):
            var body = Data([id])
            body.append(payload)
            return framed(body)
        }
    }

    /// 解析一条完整消息（不含长度前缀）。payload 至少 1 字节。
    public static func decode(_ payload: Data) throws -> PeerMessage {
        guard let first = payload.first else {
            throw M10EngineError.protocolViolation("空消息")
        }
        let bytes = [UInt8](payload)
        switch first {
        case 0: return .choke
        case 1: return .unchoke
        case 2: return .interested
        case 3: return .notInterested
        case 4:
            guard bytes.count == 5 else { throw M10EngineError.protocolViolation("have 长度非法") }
            return .have(index: Int(readUInt32(bytes, 1)))
        case 5:
            guard bytes.count >= 2 else { throw M10EngineError.protocolViolation("bitfield 为空") }
            return .bitfield(Data(bytes[1...]))
        case 6, 8:
            guard bytes.count == 13 else { throw M10EngineError.protocolViolation("request/cancel 长度非法") }
            let index = Int(readUInt32(bytes, 1))
            let begin = Int(readUInt32(bytes, 5))
            let length = Int(readUInt32(bytes, 9))
            return first == 6 ? .request(index: index, begin: begin, length: length)
                              : .cancel(index: index, begin: begin, length: length)
        case 7:
            guard bytes.count >= 9 else { throw M10EngineError.protocolViolation("piece 长度非法") }
            return .piece(index: Int(readUInt32(bytes, 1)),
                          begin: Int(readUInt32(bytes, 5)),
                          block: Data(bytes[9...]))
        case 9:
            guard bytes.count == 3 else { throw M10EngineError.protocolViolation("port 长度非法") }
            return .port(UInt16(bytes[1]) << 8 | UInt16(bytes[2]))
        case 20:
            guard bytes.count >= 2 else { throw M10EngineError.protocolViolation("extended 消息为空") }
            return .extended(id: bytes[1], payload: Data(bytes[2...]))
        default:
            return .unknown(id: first, payload: Data(bytes[1...]))
        }
    }

    // MARK: 私有

    private static func simple(id: UInt8) -> Data {
        Data([id])
    }

    private static func framed(_ payload: Data) -> Data {
        var data = Data()
        data.reserveCapacity(payload.count + 4)
        appendUInt32(UInt32(payload.count), to: &data)
        data.append(payload)
        return data
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }
}

// MARK: - BEP10 扩展握手

public struct PeerExtendedHandshake: Sendable, Equatable {
    public var utMetadataID: UInt8?
    public var metadataSize: Int?
    public var clientVersion: String?
    public var raw: Data

    public init?(payload: Data) {
        guard let document = try? Bencode.decodeDictionary(payload),
              let dict = document.value.dictionaryValue else { return nil }
        raw = payload
        if let extensions = dict["m"]?.dictionaryValue,
           let id = extensions["ut_metadata"]?.integerValue, id > 0, id <= 255 {
            utMetadataID = UInt8(id)
        }
        if let size = dict["metadata_size"]?.integerValue, size > 0,
           size <= Int64(M10Protocol.maxMetadataSize) {
            metadataSize = Int(size)
        }
        clientVersion = dict["v"]?.stringValue
    }

    public static func encode(utMetadataID: UInt8 = 1, metadataSize: Int?, client: String = "MacTheater/1.0") -> Data {
        let map: [String: BencodeValue] = ["ut_metadata": .integer(Int64(utMetadataID))]
        var dict: [String: BencodeValue] = [
            "m": .dictionary(map),
            "v": .string(Data(client.utf8)),
            "reqq": .integer(64),
        ]
        if let metadataSize, metadataSize > 0 { dict["metadata_size"] = .integer(Int64(metadataSize)) }
        return Bencode.encodeDictionary(dict)
    }
}

// MARK: - BEP9 ut_metadata 消息

public enum UTMetaMessageType: Int64, Sendable {
    case request = 0
    case data = 1
    case reject = 2
}

public struct UTMetaMessage: Sendable, Equatable {
    public let messageType: UTMetaMessageType
    public let piece: Int
    public let totalSize: Int?
    public let data: Data?

    public init(messageType: UTMetaMessageType, piece: Int, totalSize: Int? = nil, data: Data? = nil) {
        self.messageType = messageType
        self.piece = piece
        self.totalSize = totalSize
        self.data = data
    }

    public static let metadataPieceSize = 16 * 1024

    public func encoded() -> Data {
        var dict: [String: BencodeValue] = [
            "msg_type": .integer(messageType.rawValue),
            "piece": .integer(Int64(piece)),
        ]
        if let totalSize { dict["total_size"] = .integer(Int64(totalSize)) }
        var payload = Bencode.encodeDictionary(dict)
        if let data { payload.append(data) }
        return payload
    }

    /// payload 是 extended(20) 消息中扩展 id 之后的字节。
    public static func decode(payload: Data, metadataSizeLimit: Int = 8 * 1024 * 1024) throws -> UTMetaMessage {
        let prefix: BencodeValue
        let consumed: Int
        do {
            (prefix, consumed) = try Bencode.decodePrefix(payload)
        } catch {
            throw M10EngineError.protocolViolation("ut_metadata 前缀非法：\(error.localizedDescription)")
        }
        guard let dict = prefix.dictionaryValue,
              let typeRaw = dict["msg_type"]?.integerValue,
              let type = UTMetaMessageType(rawValue: typeRaw),
              let pieceValue = dict["piece"]?.integerValue,
              pieceValue >= 0, pieceValue <= 1_000_000 else {
            throw M10EngineError.protocolViolation("ut_metadata 字段非法")
        }
        let totalSize = dict["total_size"]?.integerValue.map { Int(clamping: $0) }
        if type == .data {
            guard consumed < payload.count, payload.count - consumed <= metadataSizeLimit else {
                throw M10EngineError.protocolViolation("ut_metadata 数据长度非法")
            }
            return UTMetaMessage(messageType: type, piece: Int(pieceValue),
                                 totalSize: totalSize,
                                 data: payload.subdata(in: consumed..<payload.count))
        }
        return UTMetaMessage(messageType: type, piece: Int(pieceValue), totalSize: totalSize)
    }
}
