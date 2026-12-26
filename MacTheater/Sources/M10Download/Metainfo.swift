// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Metainfo.swift · 责任: .torrent 元数据解析、infohash、文件布局、磁力链接（BEP9 的 info 字典同路径）
//
// 安全约定：所有落盘路径在解析阶段就拒绝 `..`、绝对路径、空组件等；引擎再做一次
// canonical path 前缀校验，避免符号链接逃逸。

import Foundation

// MARK: - 文件条目

public struct TorrentFileEntry: Equatable, Sendable {
    /// 相对于单文件根 / 多文件根目录的路径组件；单文件种子的 path 恒为 [name]。
    public let path: [String]
    public let length: Int64

    public init(path: [String], length: Int64) {
        self.path = path
        self.length = length
    }
}

// MARK: - 元数据

public struct TorrentMetainfo: Sendable, Equatable {
    /// 20 字节 info 字典的 SHA1。
    public let infoHash: Data
    public let infoHashHex: String
    public let name: String
    public let pieceLength: Int
    public let pieceHashes: [Data]
    public let totalLength: Int64
    public let files: [TorrentFileEntry]
    public let isMultiFile: Bool
    public let announceURLs: [URL]
    /// 仅用于提示：本版本不实现 UDP tracker / DHT。
    public let unsupportedTrackerURLs: [String]
    public let isPrivate: Bool
    public let creator: String?
    public let comment: String?
    public let creationDate: Date?
    /// 仅备注：DHT / UDP tracker 在本版本未实现，不应用其能力。
    public static let dhtEnabled = false
    public static let udpTrackerEnabled = false
    /// info 字典的原始字节（BEP9 做种时按 16 KiB 切片发送）。
    public let rawInfo: Data
    /// 完整种子原始字节（加入任务时持久化用；来自磁力时为 nil）。
    public let rawTorrent: Data?

    public var pieceCount: Int { pieceHashes.count }

    public func pieceLength(at index: Int) -> Int {
        guard index >= 0, index < pieceCount else { return 0 }
        if index == pieceCount - 1 {
            let remainder = Int(totalLength - Int64(index) * Int64(pieceLength))
            return min(pieceLength, remainder)
        }
        return pieceLength
    }

    /// 单文件种子的目标文件名；多文件种子为根目录名。
    public var storageBaseName: String { name }

    // MARK: 初始化

    public init(torrentData: Data, fallbackName: String? = nil) throws {
        guard !torrentData.isEmpty else { throw M10EngineError.invalidTorrent("空文件") }
        let document: BencodeDocument
        do {
            document = try Bencode.decodeDictionary(torrentData)
        } catch {
            throw M10EngineError.invalidTorrent("bencode 解析失败：\(error.localizedDescription)")
        }
        guard document.value.dictionaryValue != nil else {
            throw M10EngineError.invalidTorrent("顶层不是字典")
        }
        guard let rawInfo = document.rawValue(forKey: "info"),
              let infoDict = document.entries["info"]?.dictionaryValue else {
            throw M10EngineError.invalidTorrent("缺少 info 字典")
        }
        var trackers: [URL] = []
        var unsupported: [String] = []
        Self.collectTrackers(document.entries, into: &trackers, unsupported: &unsupported)
        let creationDate: Date?
        if let seconds = document.entries["creation date"]?.integerValue, seconds > 0, seconds < 4_102_444_800 {
            creationDate = Date(timeIntervalSince1970: TimeInterval(seconds))
        } else {
            creationDate = nil
        }
        try self.init(rawInfo: rawInfo, infoDict: infoDict,
                      announceURLs: trackers, unsupportedTrackerURLs: unsupported,
                      fallbackName: fallbackName, rawTorrent: torrentData,
                      creator: document.entries["created by"]?.stringValue,
                      comment: document.entries["comment"]?.stringValue,
                      creationDate: creationDate)
    }

    /// 仅从 BEP9 的 info 原始字节构造（磁力链接取回 metadata 后）。
    public init(infoDict data: Data, fallbackName: String? = nil, announceURLs: [URL] = []) throws {
        let document: BencodeDocument
        do {
            document = try Bencode.decodeDictionary(data)
        } catch {
            throw M10EngineError.invalidTorrent("info 字典 bencode 非法：\(error.localizedDescription)")
        }
        guard let dictionary = document.value.dictionaryValue else {
            throw M10EngineError.invalidTorrent("info 不是字典")
        }
        try self.init(rawInfo: data, infoDict: dictionary,
                      announceURLs: announceURLs, unsupportedTrackerURLs: [],
                      fallbackName: fallbackName, rawTorrent: nil,
                      creator: nil, comment: nil, creationDate: nil)
    }

    private init(rawInfo: Data, infoDict: [String: BencodeValue],
                 announceURLs: [URL], unsupportedTrackerURLs: [String],
                 fallbackName: String?, rawTorrent: Data?,
                 creator: String?, comment: String?, creationDate: Date?) throws {
        // v2-only 种子（无 pieces/length/files）明确拒绝，不假装支持。
        if infoDict["pieces"] == nil, infoDict["length"] == nil, infoDict["files"] == nil {
            throw M10EngineError.unsupportedTorrent("缺少 v1 的 pieces/length/files 字段（可能是纯 BitTorrent v2 种子）")
        }
        guard let piecesData = infoDict["pieces"]?.dataValue, !piecesData.isEmpty else {
            throw M10EngineError.invalidTorrent("缺少 pieces 字段")
        }
        guard let pieceLengthValue = infoDict["piece length"]?.integerValue,
              pieceLengthValue > 0, pieceLengthValue <= 64 * 1024 * 1024 else {
            throw M10EngineError.invalidTorrent("piece length 非法")
        }
        let pieceLength = Int(pieceLengthValue)

        var name: String
        if let rawName = infoDict["name"]?.stringValue, Self.isValidBaseName(rawName) {
            name = rawName
        } else if let fallbackName, Self.isValidBaseName(fallbackName) {
            name = fallbackName
        } else {
            throw M10EngineError.invalidTorrent("缺少合法 name 字段")
        }
        if name.utf8.count > 1024 { throw M10EngineError.unsafePath("name 过长") }

        var files: [TorrentFileEntry] = []
        var total: Int64 = 0
        var isMulti = false

        if let length = infoDict["length"]?.integerValue {
            guard length > 0 else { throw M10EngineError.invalidTorrent("单文件 length 必须为正") }
            total = length
            files = [TorrentFileEntry(path: [name], length: length)]
        } else if let fileValues = infoDict["files"]?.listValue {
            isMulti = true
            guard !fileValues.isEmpty else { throw M10EngineError.invalidTorrent("files 为空") }
            guard fileValues.count <= 100_000 else { throw M10EngineError.invalidTorrent("文件数超限") }
            var seenPaths = Set<String>()
            for fileValue in fileValues {
                guard let fileDict = fileValue.dictionaryValue,
                      let length = fileDict["length"]?.integerValue, length >= 0 else {
                    throw M10EngineError.invalidTorrent("文件条目缺少合法 length")
                }
                guard let pathValues = fileDict["path"]?.listValue, !pathValues.isEmpty else {
                    throw M10EngineError.invalidTorrent("文件条目缺少 path")
                }
                var components: [String] = []
                for pathValue in pathValues {
                    guard let component = pathValue.stringValue,
                          Self.isValidPathComponent(component) else {
                        throw M10EngineError.unsafePath("多文件种子包含不安全路径组件")
                    }
                    components.append(component)
                }
                guard components.count <= 32 else { throw M10EngineError.unsafePath("路径层级过深") }
                let joined = components.joined(separator: "/")
                guard seenPaths.insert(joined).inserted else {
                    throw M10EngineError.invalidTorrent("文件路径重复：\(joined)")
                }
                files.append(TorrentFileEntry(path: components, length: length))
                let (sum, overflow) = total.addingReportingOverflow(length)
                guard !overflow, sum <= Int64.max / 2 else {
                    throw M10EngineError.invalidTorrent("总长度溢出")
                }
                total = sum
            }
        } else {
            throw M10EngineError.invalidTorrent("缺少 length/files")
        }
        guard total > 0, total <= Int64(Int.max / 2) else {
            throw M10EngineError.invalidTorrent("总长度非法")
        }
        let pieceCount = (total + Int64(pieceLength) - 1) / Int64(pieceLength)
        guard pieceCount > 0, pieceCount <= 1_000_000 else {
            throw M10EngineError.invalidTorrent("piece 数量超限")
        }
        guard piecesData.count % 20 == 0,
              piecesData.count / 20 == Int(pieceCount) else {
            throw M10EngineError.invalidTorrent("pieces 长度与内容长度不匹配")
        }
        var hashes: [Data] = []
        hashes.reserveCapacity(Int(pieceCount))
        var offset = 0
        while offset < piecesData.count {
            hashes.append(piecesData.subdata(in: offset..<(offset + 20)))
            offset += 20
        }

        var privateFlag = false
        if let privateValue = infoDict["private"]?.integerValue { privateFlag = privateValue == 1 }

        self.infoHash = M10Hash.sha1(rawInfo)
        self.infoHashHex = M10Hash.hexString(infoHash)
        self.rawInfo = rawInfo
        self.name = name
        self.pieceLength = pieceLength
        self.pieceHashes = hashes
        self.totalLength = total
        self.files = files
        self.isMultiFile = isMulti
        self.announceURLs = announceURLs
        self.unsupportedTrackerURLs = unsupportedTrackerURLs
        self.isPrivate = privateFlag
        self.rawTorrent = rawTorrent
        self.creator = creator
        self.comment = comment
        self.creationDate = creationDate
    }

    // MARK: 校验辅助

    static func isValidBaseName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 1024 else { return false }
        if value == "." || value == ".." { return false }
        if value.contains("/") || value.contains("\\") || value.utf8.contains(0) { return false }
        return true
    }

    static func isValidPathComponent(_ value: String) -> Bool {
        // isValidBaseName 已拒绝空串、"."、".."、"/"、NUL；路径分隔符不能出现在组件里。
        isValidBaseName(value)
    }

    private static func collectTrackers(_ entries: [String: BencodeValue],
                                        into trackers: inout [URL],
                                        unsupported: inout [String]) {
        func append(_ string: String) {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 2048 else { return }
            guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { return }
            if scheme == "http" || scheme == "https" {
                guard url.host?.isEmpty == false else { return }
                if !trackers.contains(url) { trackers.append(url) }
            } else if scheme == "udp" {
                if !unsupported.contains(trimmed) { unsupported.append(trimmed) }
            }
        }
        if let tiers = entries["announce-list"]?.listValue {
            for tier in tiers {
                guard let urls = tier.listValue else { continue }
                for urlValue in urls {
                    if let string = urlValue.stringValue { append(string) }
                }
            }
        }
        if let announce = entries["announce"]?.stringValue { append(announce) }
        if trackers.count > M10Protocol.maxTrackers {
            trackers = Array(trackers.prefix(M10Protocol.maxTrackers))
        }
    }
}

// MARK: - 磁力链接

public struct MagnetLink: Sendable, Equatable {
    public let infoHash: Data
    public let infoHashHex: String
    public let displayName: String?
    /// 仅 http(s)；udp tracker 记入 unsupportedTrackers。
    public let trackers: [URL]
    public let unsupportedTrackers: [String]
    public let rawURI: String

    public init(uri: String) throws {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:?") else {
            throw M10EngineError.invalidMagnet("不是 magnet:? 链接")
        }
        rawURI = trimmed
        let queryPart = String(trimmed.dropFirst("magnet:?".count))
        var infoHash: Data?
        var displayName: String?
        var trackers: [URL] = []
        var unsupported: [String] = []
        for pair in queryPart.split(separator: "&", omittingEmptySubsequences: true) {
            guard let equals = pair.firstIndex(of: "=") else { continue }
            let key = M10Hash.percentDecode(String(pair[pair.startIndex..<equals]))
            let rawValue = String(pair[pair.index(after: equals)...])
            let value = M10Hash.percentDecode(rawValue)
            switch key {
            case "xt":
                guard value.lowercased().hasPrefix("urn:btih:") else {
                    if value.lowercased().hasPrefix("urn:btmh:") {
                        throw M10EngineError.unsupportedTorrent("磁力链接是 BitTorrent v2（btmh），本版本只支持 v1（btih）")
                    }
                    continue
                }
                let hashText = String(value.dropFirst("urn:btih:".count))
                if let parsed = Self.parseInfoHash(hashText) { infoHash = parsed }
            case "dn":
                let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, name.utf8.count <= 1024 { displayName = name }
            case "tr":
                let trackerText = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trackerText.isEmpty, trackerText.utf8.count <= 2048,
                      let url = URL(string: trackerText), let scheme = url.scheme?.lowercased() else { continue }
                if scheme == "http" || scheme == "https" {
                    if trackers.count < M10Protocol.maxTrackers, !trackers.contains(url) { trackers.append(url) }
                } else if scheme == "udp" {
                    if !unsupported.contains(trackerText) { unsupported.append(trackerText) }
                }
            default:
                continue
            }
        }
        guard let hash = infoHash else {
            throw M10EngineError.invalidMagnet("缺少 xt=urn:btih: 信息哈希")
        }
        self.infoHash = hash
        self.infoHashHex = M10Hash.hexString(hash)
        self.displayName = displayName
        self.trackers = trackers
        self.unsupportedTrackers = unsupported
    }

    static func parseInfoHash(_ text: String) -> Data? {
        if text.count == 40, let data = M10Hash.data(fromHex: text), data.count == 20 { return data }
        if text.count == 32, let data = M10Hash.data(fromBase32: text), data.count == 20 { return data }
        return nil
    }

    /// 需要 tracker 才能发现 peer；DHT 未实现，必须给出明确错误而不是伪造能力。
    public func validateForDownload() throws {
        guard !trackers.isEmpty else {
            if !unsupportedTrackers.isEmpty {
                throw M10EngineError.featureNotSupported("磁力链接只包含 UDP tracker，本版本未实现 UDP tracker（DHT 也未启用）")
            }
            throw M10EngineError.noTrackersForMagnet("磁力链接未包含 HTTP(S) tracker；本版本 DHT 未启用，无法发现 peer")
        }
    }
}
