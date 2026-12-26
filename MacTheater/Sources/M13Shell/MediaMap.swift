// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: MediaMap.swift · 责任: NAS + 已授权本地目录的媒体文件名地图
// （数据模型、0600 原子存储、搜索评分/置信度、7 天刷新策略、防并发调度与有界扫描器）。
// 不保存账号、密码或任何凭据：地图只含 host 与文件名/目录 URI。
import ContractKit
import CoreKit
import CryptoKit
import Foundation

public struct MediaMap: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable, CaseIterable {
        case nas, local
        public var label: String { self == .nas ? "NAS" : "本地目录" }
    }
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case video, audio, image, subtitle, other
        public var label: String {
            switch self {
            case .video: "视频"; case .audio: "音频"; case .image: "图片"; case .subtitle: "字幕"; case .other: "其他"
            }
        }
        /// 同名同类排序：视频优先于字幕/其他，便于「播放 X」先看到正片。
        var rank: Int {
            switch self {
            case .video: 0; case .audio: 1; case .image: 2; case .subtitle: 3; case .other: 4
            }
        }
    }
    public struct Folder: Codable, Equatable, Hashable, Sendable {
        public let id: String
        public let title: String
        public init(id: String, title: String) { self.id = id; self.title = title }
    }
    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let source: Source
        /// NAS 共享名；本地条目为空串。
        public let share: String
        /// NAS: `share/已授权根相对路径`（与 CinemaNASChoice.rows label 一致）；本地：授权目录绝对路径。
        public let grantLabel: String
        /// NAS: 授权根 smb URI；本地：授权根 file URI（与页面 rootURI 一致）。
        public let rootURI: String
        /// 文件 URI：NAS 为 smb://…，本地为解析符号链接后的 file://…。
        public let path: String
        public let name: String
        /// 授权根 → 文件父目录（含授权根）的目录 id/title 列表；FileBrowser.restore 用 `dropFirst()`。
        public let chain: [Folder]
        public let kind: Kind
        public let sizeBytes: Int64

        public init(id: String, source: Source, share: String, grantLabel: String, rootURI: String,
                    path: String, name: String, chain: [Folder], kind: Kind, sizeBytes: Int64) {
            self.id = id; self.source = source; self.share = share; self.grantLabel = grantLabel
            self.rootURI = rootURI; self.path = path; self.name = name; self.chain = chain
            self.kind = kind; self.sizeBytes = sizeBytes
        }

        /// 供提示与搜索结果显示的可读位置（不含账号/密码）。本地条目用 rootURI 的真实路径
        /// （grant="/" 展开为 home / Volumes 时也不会出现 "//Volumes" 这类重复斜杠）。
        public var location: String {
            let tail = chain.dropFirst().map(\.title) + [name]
            if source == .local, let rootPath = URL(string: rootURI)?.path {
                let base = rootPath.count > 1 && rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
                let prefix = base == "/" ? "" : base
                return "本地目录 · " + prefix + "/" + tail.joined(separator: "/")
            }
            return source.label + " · " + ([grantLabel] + tail).joined(separator: "/")
        }
    }

    /// 1.5.0.20 首发（schema=1）时 grant `/` 会全盘乱序扫进 /Applications/QQ.app；schema=2 改为
    /// 展开 home + /Volumes、媒体优先。schema=3 把地图存储预算扩到 2 GiB，并提高扫描上限。
    /// 旧 schema 的图 load() 直接视为无图 → 启动/登录立刻重扫，不让截断旧图继续用满 7 天。
    public static let schemaVersion = 3
    public var schema: Int
    public var host: String
    public var generatedAt: Date
    public var truncated: Bool
    public var entries: [Entry]

    public init(schema: Int = MediaMap.schemaVersion, host: String, generatedAt: Date,
                truncated: Bool, entries: [Entry]) {
        self.schema = schema; self.host = host; self.generatedAt = generatedAt
        self.truncated = truncated; self.entries = entries
    }

    public var videoEntries: [Entry] { entries.filter { $0.kind == .video } }
    public func count(_ source: Source) -> Int { entries.filter { $0.source == source }.count }

    /// 替换某个 NAS share 的全部条目，保留其它 share 与本地条目。host 变化时旧 NAS 条目一律作废。
    public func replacingNAS(share: String, entries new: [Entry], truncated: Bool, host: String, at: Date) -> MediaMap {
        var kept = entries
        if !self.host.isEmpty, self.host != host { kept.removeAll { $0.source == .nas } }
        kept.removeAll { $0.source == .nas && $0.share == share }
        kept.append(contentsOf: new)
        return MediaMap(host: host, generatedAt: at, truncated: truncated, entries: MediaMap.sorted(kept))
    }

    /// 替换全部本地目录条目，保留 NAS 条目。
    public func replacingLocal(entries new: [Entry], truncated: Bool, at: Date, host fallbackHost: String) -> MediaMap {
        var kept = entries.filter { $0.source != .local }
        kept.append(contentsOf: new)
        return MediaMap(host: host.isEmpty ? fallbackHost : host, generatedAt: at,
                        truncated: truncated, entries: MediaMap.sorted(kept))
    }

    public static func sorted(_ entries: [Entry]) -> [Entry] {
        entries.sorted {
            if $0.source != $1.source { return $0.source == .nas }
            if $0.share != $1.share { return $0.share < $1.share }
            if $0.grantLabel != $1.grantLabel { return $0.grantLabel < $1.grantLabel }
            if $0.path != $1.path { return $0.path < $1.path }
            return $0.id < $1.id
        }
    }

    /// 单条地图 JSON 的粗估体积，扫描时用来在真正编码前停在 2 GiB 预算内。
    public static func estimatedBytes(for entry: Entry) -> Int {
        entry.path.utf8.count + entry.name.utf8.count + entry.grantLabel.utf8.count
            + entry.rootURI.utf8.count + entry.share.utf8.count + 320
    }

    public static func estimatedBytes(for entries: [Entry]) -> Int {
        entries.reduce(0) { $0 + estimatedBytes(for: $1) }
    }

    /// 超出存储预算时按「其他 → 图片 → 字幕 → 音频 → 视频」丢掉低优先级条目，尽量保住可播放媒体。
    public func fitted(toBudget budget: Int) -> MediaMap {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(self), data.count > budget else { return self }
        var kept = entries
        var truncatedFit = truncated
        let dropOrder: [Kind] = [.other, .image, .subtitle, .audio, .video]
        while data.count > budget, !kept.isEmpty {
            truncatedFit = true
            let overflow = data.count - budget
            let perEntry = max(1, data.count / kept.count)
            let drop = max(1, overflow / perEntry)
            var removed = 0
            for kind in dropOrder where removed < drop {
                var index = kept.count - 1
                while index >= 0, removed < drop {
                    if kept[index].kind == kind {
                        kept.remove(at: index)
                        removed += 1
                    }
                    index -= 1
                }
            }
            if removed == 0 { kept.removeLast() }
            let candidate = MediaMap(schema: schema, host: host, generatedAt: generatedAt,
                                     truncated: truncatedFit, entries: kept)
            guard let next = try? encoder.encode(candidate) else { break }
            data = next
        }
        return MediaMap(schema: schema, host: host, generatedAt: generatedAt,
                        truncated: truncatedFit, entries: kept)
    }

    /// 稳定 id：source + 路径 SHA-256 前 8 字节（16 hex）。地图刷新后同一路径 id 不变。
    public static func entryID(source: Source, path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return source.rawValue + "-" + hex
    }

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "wmv", "flv", "webm", "ts", "m2ts", "mts", "mpg", "mpeg",
        "rmvb", "rm", "3gp", "vob", "ogv", "divx", "asf", "f4v", "iso", "m2v", "dat",
    ]
    private static let audioExtensions: Set<String> = [
        "mp3", "flac", "wav", "m4a", "aac", "ogg", "oga", "wma", "ape", "opus", "alac", "aif", "aiff",
        "dts", "ac3", "eac3", "mka", "cue",
    ]
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "bmp", "tif", "tiff", "heic", "heif", "avif", "raw", "psd",
    ]
    private static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup", "idx", "smi"]
    public static let mediaExtensions: Set<String> =
        videoExtensions.union(audioExtensions).union(imageExtensions).union(subtitleExtensions)

    public static func kind(forName name: String) -> Kind {
        let ext = (name as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if imageExtensions.contains(ext) { return .image }
        if subtitleExtensions.contains(ext) { return .subtitle }
        return .other
    }

    /// 隐藏文件/系统缩略图/回收站与 NAS 元数据目录：同时用于跳过目录与文件。
    public static func isIgnoredName(_ name: String) -> Bool {
        if name.hasPrefix(".") { return true }
        let lower = name.lowercased()
        return ["thumbs.db", "ehthumbs.db", "desktop.ini", "@eadir", "#recycle", "@recycle", "@recycle.bin",
                "$recycle.bin", "system volume information", "lost+found", ".fseventsd"].contains(lower)
    }
}

// MARK: - 存储（0600 原子写；人类可读摘要 nas-media-map.md）

public struct MediaMapStore: Sendable {
    /// 地图 JSON 存储预算：2 GiB。load/save 都按这个上限执行。
    public static let storageBudgetBytes = 2 * 1024 * 1024 * 1024
    public static let maxLoadBytes = storageBudgetBytes
    /// 摘要 Markdown 最多列出的条目数。1.5.0.33：不再在 2 万条处截断（24,026 条时曾只列 20,000 并
    /// 被误认为“地图截断”）；上限与 2 GB 存储预算对应的最大文件数一致，由存储预算最终约束。
    public static let summaryListLimit = storageBudgetBytes / 1_024

    public let fileURL: URL
    public let summaryURL: URL
    public let directoryURL: URL

    /// `MTConfigPath.fileURL` 的同级目录：开发 = MacTheater-Development，正式 = MacTheater。
    public static var defaultFileURL: URL {
        MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("ai/nas-media-map.json")
    }
    public static var defaultSummaryURL: URL {
        MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("ai/nas-media-map.md")
    }

    public init(fileURL: URL = MediaMapStore.defaultFileURL) {
        self.fileURL = fileURL
        self.summaryURL = fileURL.deletingPathExtension().appendingPathExtension("md")
        self.directoryURL = fileURL.deletingLastPathComponent()
    }

    public func fileByteCount() -> Int {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        return max(0, values?.fileSize ?? 0)
    }

    /// 缺失/损坏/版本不符都视为没有地图（不抛错，调用方可补生成）。
    public func load() -> MediaMap? {
        guard let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
              data.count <= Self.maxLoadBytes,
              let map = try? JSONDecoder().decode(MediaMap.self, from: data),
              map.schema == MediaMap.schemaVersion else { return nil }
        return map
    }

    public func save(_ map: MediaMap) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
        let fitted = map.fitted(toBudget: Self.storageBudgetBytes)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(fitted)
        guard data.count <= Self.storageBudgetBytes else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try Self.atomicWrite(data, to: fileURL)
        let summary = Self.summaryMarkdown(fitted)
        try? Self.atomicWrite(Data(summary.utf8), to: summaryURL)
    }

    /// 与本地授权记录相同的做法：同目录临时文件 0600 → 原子替换 → 再确认 0600。
    static func atomicWrite(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".media-map-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// 人类可读摘要（所有文件名/视频名，简表）；供用户直接打开查看，不含凭据。
    public static func summaryMarkdown(_ map: MediaMap, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        var lines: [String] = []
        lines.append("# MacTheater 媒体地图（NAS + 已授权本地目录）")
        lines.append("")
        lines.append("- 生成时间：\(formatter.string(from: map.generatedAt))")
        lines.append("- 主机：\(map.host.isEmpty ? "（未连接 NAS）" : map.host)")
        lines.append("- 总条目：\(map.entries.count)（其中视频 \(map.videoEntries.count)）")
        lines.append("- 来源：NAS \(map.count(.nas)) 条 · 本地目录 \(map.count(.local)) 条")
        lines.append("- 截断：\(map.truncated ? "是（扫描未完整：可能达到文件数/深度/时长/2 GB 存储上限，或某个 NAS 共享/目录读取失败、超时；未收录全部文件）" : "否")")
        lines.append("- 存储预算：2 GB。")
        lines.append("- 说明：首次授权自动生成，此后每周自动更新；也可在管理页面手动收集。AI 用 search_media / play_media 使用这张地图。")
        lines.append("- 本文件与同名 JSON 只含文件名与位置，不含账号、密码或令牌。")
        lines.append("")
        var listed = 0
        for kind in MediaMap.Kind.allCases {
            let rows = map.entries.filter { $0.kind == kind }
            guard !rows.isEmpty else { continue }
            lines.append("## \(kind.label)（\(rows.count)）")
            lines.append("")
            for entry in rows {
                if listed >= Self.summaryListLimit {
                    lines.append("- （摘要只列出前 \(Self.summaryListLimit) 条；完整路径在同名 JSON 地图里）")
                    listed = Self.summaryListLimit + 1
                    break
                }
                lines.append("- \(entry.name) — \(entry.location)")
                listed += 1
            }
            lines.append("")
            if listed > Self.summaryListLimit { break }
        }
        if map.entries.isEmpty {
            lines.append("（地图为空：还没有已授权的 NAS 目录或本地目录，或扫描未发现文件。）")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 搜索评分与置信度

public enum MediaMapSearch {
    public enum Confidence: String, Codable, Sendable, CaseIterable {
        case high = "高", medium = "中", low = "低"
    }
    public struct Hit: Equatable, Sendable {
        public let entry: MediaMap.Entry
        public let score: Double
        public let confidence: Confidence
        public let reason: String
    }

    public static let highThreshold = 0.80
    public static let mediumThreshold = 0.55
    public static let includeThreshold = 0.38

    private static let multiPrefixes: [String] = [
        "请帮我播放", "请帮我放", "请帮我打开", "请帮我找", "请帮我", "帮我播放", "帮我放", "帮我打开", "帮我找",
        "我想看", "我要看", "我想听", "我要听", "想看", "想听", "播放一下", "播放", "打开一下", "打开",
        "看一下", "放一下", "播一下", "来一首", "来一个", "找一下", "找一找", "搜一下", "搜索", "查找",
        "请放", "请看", "请播", "请找", "请搜",
    ]
    private static let singlePrefixes: [Character] = ["放", "看", "播", "听", "找", "搜"]
    private static let suffixParticles: [String] = ["吧", "呗", "呀", "啊", "谢谢", "好吗", "可以吗", "行吗", "一下"]
    private static let quoteCharacters = CharacterSet(charactersIn: " \t\r\n\"'“”‘’「」『』《》〈〉【】[]()（）")

    /// 查询规范化：小写/全半角/变音折叠 → 去常见命令前后缀 → 去媒体扩展名 → 去标点空白。
    /// 比较键只保留字母与数字（含中文），因此「败犬女主太多了！」与「败犬 女主 太多了」等价。
    public static func normalizeQuery(_ raw: String) -> String {
        normalize(raw, bareVerb: false)
    }

    /// `bareVerb`：语音里常见「放流浪地球」「看某电影」没有空格。单字动词（放/看/播/听/找/搜）
    /// 仅在 bareVerb 时无条件去掉；搜索会用普通键与 bare 键各评一次取高分（避免误伤「看不见的客人」）。
    static func normalizeQuery(_ raw: String, bareVerb: Bool) -> String {
        normalize(raw, bareVerb: bareVerb)
    }

    private static func normalize(_ raw: String, bareVerb: Bool) -> String {
        var text = raw.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(quoteCharacters))
        for _ in 0..<3 {
            guard let first = text.first else { break }
            if let prefix = multiPrefixes.first(where: { text.hasPrefix($0) }), text.count > prefix.count {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(quoteCharacters))
                continue
            }
            if singlePrefixes.contains(first), text.count > 1 {
                let rest = text.dropFirst()
                let next = rest.first
                let separated = next.map { $0.isWhitespace || $0.isPunctuation || $0.isSymbol } ?? false
                if bareVerb || separated {
                    text = String(rest).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(quoteCharacters))
                    continue
                }
            }
            break
        }
        for suffix in suffixParticles where text.count > suffix.count + 1 && text.hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count)); break
        }
        // 去扩展名（.mkv / .mp4 / .srt…）；只去已知媒体扩展名，避免把片名里的点当扩展名。
        let ext = (text as NSString).pathExtension.lowercased()
        if !ext.isEmpty, MediaMap.mediaExtensions.contains(ext) {
            let stem = (text as NSString).deletingPathExtension
            if !stem.isEmpty { text = stem }
        }
        return comparisonKey(text)
    }

    /// 只保留字母/数字（中文属于字母）；大小写、空白、标点、连字符全部忽略。
    public static func comparisonKey(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func bigrams(_ key: String) -> [String: Int] {
        let chars = Array(key)
        guard chars.count >= 2 else { return [:] }
        var out: [String: Int] = [:]
        for i in 0..<(chars.count - 1) { out[String(chars[i...i + 1]), default: 0] += 1 }
        return out
    }

    /// Dice 系数（字符二元组）；用于同音/错字/近似名的保守候选。
    static func dice(_ a: String, _ b: String) -> Double {
        let x = bigrams(a), y = bigrams(b)
        let total = x.values.reduce(0, +) + y.values.reduce(0, +)
        guard total > 0 else { return 0 }
        var common = 0
        for (k, v) in x { common += min(v, y[k] ?? 0) }
        return 2.0 * Double(common) / Double(total)
    }

    public static func confidence(for score: Double) -> Confidence? {
        if score >= highThreshold { return .high }
        if score >= mediumThreshold { return .medium }
        if score >= includeThreshold { return .low }
        return nil
    }

    /// 单次直接命中评分；nil 表示不直接命中，交由近似相似度。
    private static func directScore(q: String, name n: String, stem s: String, dir d: String) -> (score: Double, reason: String)? {
        if q == s || q == n { return (1.0, "文件名完全一致") }
        if (s.hasPrefix(q) || n.hasPrefix(q)), q.count >= 2 { return (0.94, "文件名前缀一致") }
        if (s.contains(q) || n.contains(q)), q.count >= 2 { return (0.88, "文件名包含关键词") }
        if s.count >= 2, q.hasPrefix(s) || q.hasSuffix(s) { return (0.84, "文件名与关键词首尾一致") }
        if s.count >= 2, q.contains(s) { return (0.72, "文件名是关键词的一部分") }
        if q.count >= 2, !d.isEmpty, d.contains(q) { return (0.60, "目录名匹配") }
        return nil
    }

    public static func search(_ query: String, in entries: [MediaMap.Entry], limit: Int = 5) -> [Hit] {
        let primary = normalizeQuery(query)
        let bare = normalizeQuery(query, bareVerb: true)
        var keys = [primary]
        if bare != primary, !bare.isEmpty { keys.append(bare) }
        keys.removeAll { $0.isEmpty }
        guard !keys.isEmpty, limit > 0 else { return [] }
        var scored: [Hit] = []
        scored.reserveCapacity(min(limit * 4, entries.count))
        for entry in entries {
            let n = comparisonKey(entry.name)
            let stemRaw = (entry.name as NSString).deletingPathExtension
            let s = comparisonKey(stemRaw)
            let dirs = entry.chain.dropFirst().map(\.title).joined(separator: "/")
            let d = comparisonKey(dirs)
            var direct: (score: Double, reason: String)?
            for q in keys {
                if let candidate = directScore(q: q, name: n, stem: s, dir: d),
                   candidate.score > (direct?.score ?? 0) { direct = candidate }
            }
            var score = direct?.score ?? 0
            var reason = direct?.reason ?? ""
            if direct == nil {
                var similarity = 0.0
                for q in keys { similarity = max(similarity, dice(q, s), dice(q, n)) }
                score = similarity >= 0.25 ? min(0.76, 0.30 + 0.46 * similarity) : 0
                if score > 0 { reason = "近似匹配（相似度 \(Int((similarity * 100).rounded()))%）" }
            }
            guard score >= includeThreshold, let confidence = confidence(for: score) else { continue }
            scored.append(Hit(entry: entry, score: score, confidence: confidence, reason: reason))
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.kind.rank != rhs.entry.kind.rank { return lhs.entry.kind.rank < rhs.entry.kind.rank }
            if lhs.entry.name != rhs.entry.name { return lhs.entry.name.localizedStandardCompare(rhs.entry.name) == .orderedAscending }
            return lhs.entry.path < rhs.entry.path
        }.prefix(limit).map { $0 }
    }

    public static func hitCount(_ hits: [Hit], _ confidence: Confidence) -> Int {
        hits.filter { $0.confidence == confidence }.count
    }

    /// 搜索工具返回文本（≤ ~5000 字节）：明确标注高/中/低置信度；本地没有高置信度时
    /// 明确提示「本地没有高置信度，去 browser_search」。
    public static func report(query: String, map: MediaMap?, hits: [Hit], now: Date = Date()) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let map else {
            return "媒体地图尚未生成（还没有已授权的 NAS 目录或本地目录）。本地没有高置信度，去 browser_search {\"query\":\(jsonString(trimmed))} 搜索 B 站。"
                + "\n如刚完成授权，可稍等几秒后重试 get_media_map。"
        }
        let ageDays = max(0, Int(now.timeIntervalSince(map.generatedAt) / 86_400))
        let staleNote = MediaMapRefreshPolicy.needsRefresh(generatedAt: map.generatedAt, now: now)
            ? "（地图已过期 \(ageDays) 天，正在按每周计划刷新；过期条目请重新 search_media）" : ""
        var lines = ["媒体地图搜索「\(trimmed)」：\(hits.count) 个候选。地图更新于 \(shortDate(map.generatedAt))\(staleNote)。"]
        if hits.isEmpty {
            lines.append("没有匹配的文件。本地没有高置信度，去 browser_search {\"query\":\(jsonString(trimmed))} 搜索 B 站；不要编造 play_media 的 id。")
            return clip(lines.joined(separator: "\n"))
        }
        for (index, hit) in hits.enumerated() {
            let entry = hit.entry
            lines.append("\(index + 1). [\(hit.confidence.rawValue)置信度] \(entry.name)")
            lines.append("   id: \(entry.id)")
            lines.append("   类型：\(entry.kind.rawValue)（\(entry.kind.label)）· 来源：\(entry.source.label)")
            lines.append("   位置：\(entry.location)")
            lines.append("   命中：\(hit.reason)（分数 \(String(format: "%.2f", hit.score))）")
        }
        let high = hitCount(hits, .high)
        if high == 0 {
            lines.append("本地没有高置信度候选。中/低置信度仅供参考，不要用 play_media 硬播；请用 browser_search {\"query\":\(jsonString(trimmed))} 去 B 站搜索。")
        } else {
            let first = hits.first { $0.confidence == .high }!
            lines.append("高置信度候选 \(high) 个：可直接 play_media {\"id\":\"\(first.entry.id)\"}，随后用 get_playback_state 回读确认。")
        }
        return clip(lines.joined(separator: "\n"))
    }

    /// `search_nas_files` 的一条合并命中：同一文件保留最高分，并记下贡献该分数的候选词。
    public struct NASHit: Equatable, Sendable {
        public let entry: MediaMap.Entry
        public let score: Double
        public let confidence: Confidence
        public let reason: String
        public let matchedQuery: String
    }

    public static let nasDefaultLimit = 12
    public static let nasMaxLimit = 20

    /// 只搜 `source=nas` 的地图条目。每个候选词单独打分，同一文件取最高分后合并去重。
    public static func searchNAS(queries: [String], in entries: [MediaMap.Entry],
                                 kind: MediaMap.Kind? = nil, limit: Int = nasDefaultLimit) -> [NASHit] {
        let cap = min(max(limit, 1), nasMaxLimit)
        let nas = entries.filter { $0.source == .nas && (kind == nil || $0.kind == kind) }
        guard !nas.isEmpty, cap > 0 else { return [] }
        let perQuery = min(nas.count, max(cap * 4, 40))
        var best: [String: NASHit] = [:]
        for query in queries {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            for hit in search(trimmed, in: nas, limit: perQuery) {
                if let existing = best[hit.entry.id], existing.score >= hit.score { continue }
                best[hit.entry.id] = NASHit(entry: hit.entry, score: hit.score, confidence: hit.confidence,
                                            reason: hit.reason, matchedQuery: trimmed)
            }
        }
        return best.values.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.kind.rank != rhs.entry.kind.rank { return lhs.entry.kind.rank < rhs.entry.kind.rank }
            if lhs.entry.name != rhs.entry.name { return lhs.entry.name.localizedStandardCompare(rhs.entry.name) == .orderedAscending }
            return lhs.entry.path < rhs.entry.path
        }.prefix(cap).map { $0 }
    }

    /// NAS 模糊搜索返回文本（≤ 8 KiB）。空图、NAS 0 条、截断都要说清楚，不把「没搜到」说成「盘上没有」。
    public static func nasReport(queries: [String], kind: String, map: MediaMap?, hits: [NASHit],
                                 now: Date = Date()) -> String {
        let shown = queries.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let queryText = shown.map { "「\($0)」" }.joined(separator: "、")
        guard let map else {
            return "媒体地图尚未生成（还没有已授权的 NAS 目录或本地目录）。search_nas_files 只能搜已收录的 NAS 文件名；请先登录并授权 NAS 目录，稍等地图生成后再查。不要把这说成 NAS 上没有这些文件。"
        }
        var lines: [String] = []
        let ageDays = max(0, Int(now.timeIntervalSince(map.generatedAt) / 86_400))
        let staleNote = MediaMapRefreshPolicy.needsRefresh(generatedAt: map.generatedAt, now: now)
            ? "（地图已过期 \(ageDays) 天，正在按每周计划刷新）" : ""
        lines.append("NAS 文件搜索 \(queryText)：\(hits.count) 个候选。类型过滤：\(kind)。地图更新于 \(shortDate(map.generatedAt))\(staleNote)。")
        lines.append("范围：只搜地图里的 NAS 文件名/目录名，不搜文件内容，也不含本地目录。NAS 条目 \(map.count(.nas)) 条。")
        if map.count(.nas) == 0 {
            if map.host.isEmpty {
                lines.append("NAS 条目为 0：当前未连接 NAS。请先在「网络与 NAS」登录并授权目录，不要把这说成盘上没有文件。")
            } else {
                lines.append("NAS 条目为 0：主机 \(map.host) 已记录，但地图里还没有 NAS 文件。可能尚未授权目录、授权尚未恢复，或扫描未完成。请确认已授权后稍等再查，不要把这说成盘上没有文件。")
            }
        }
        if map.truncated {
            lines.append("截断：是（达到文件数/深度/时长上限，未收录全部文件）。没搜到不等于 NAS 上没有。")
        } else {
            lines.append("截断：否")
        }
        if hits.isEmpty {
            if map.count(.nas) == 0 {
                lines.append("当前没有可返回的 NAS 候选。不要编造 play_media 的 id。")
            } else if map.truncated {
                lines.append("已收录的 NAS 文件名里没有匹配。地图已截断，不能据此说 NAS 上没有。可换候选词再搜；不要编造 id。")
            } else {
                lines.append("已收录的 NAS 文件名里没有匹配。可换候选词再搜；不要编造 play_media 的 id。")
            }
            return clip(lines.joined(separator: "\n"), maxBytes: 8_000)
        }
        for (index, hit) in hits.enumerated() {
            let entry = hit.entry
            lines.append("\(index + 1). [\(hit.confidence.rawValue)置信度] \(entry.name)")
            lines.append("   id: \(entry.id)")
            lines.append("   类型：\(entry.kind.rawValue)（\(entry.kind.label)）· 来源：NAS")
            lines.append("   位置：\(entry.location)")
            lines.append("   命中：\(hit.reason)（分数 \(String(format: "%.2f", hit.score))；候选词 \(hit.matchedQuery)）")
            if entry.kind == .video || entry.kind == .audio {
                lines.append("   下一步：若选中且为视频/音频，可 play_media {\"id\":\"\(entry.id)\"}，随后 get_playback_state 回读。")
            } else {
                lines.append("   下一步：这不是视频/音频，只汇报文件名和位置，不要 play_media，也不要打开文件内容。")
            }
        }
        lines.append("从上面结果里挑选。只有视频/音频才 play_media；图片、字幕、文档等只汇报位置。")
        return clip(lines.joined(separator: "\n"), maxBytes: 8_000)
    }

    public static func jsonString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let array = String(data: data, encoding: .utf8), array.count >= 2 else { return "\"\"" }
        return String(array.dropFirst().dropLast())
    }

    public static func shortDate(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    public static func clip(_ text: String, maxBytes: Int = 5_000) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var out = "", count = 0
        for ch in text {
            let n = String(ch).utf8.count
            if count + n > maxBytes - 32 { break }
            out.append(ch); count += n
        }
        return out + "\n…（内容过长，已截断）"
    }
}

// MARK: - 7 天刷新策略与防并发调度（纯逻辑，可单测）

public enum MediaMapRefreshPolicy {
    /// 每周刷新：地图 generatedAt 超过 7 天视为过期；缺地图同样需要生成。
    public static let defaultMaxAge: TimeInterval = 7 * 24 * 60 * 60

    public static func needsRefresh(generatedAt: Date?, now: Date,
                                    maxAge: TimeInterval = MediaMapRefreshPolicy.defaultMaxAge) -> Bool {
        guard let generatedAt else { return true }
        guard maxAge > 0 else { return true }
        return now.timeIntervalSince(generatedAt) >= maxAge
    }

    public static func nextRefreshDate(generatedAt: Date,
                                       maxAge: TimeInterval = MediaMapRefreshPolicy.defaultMaxAge) -> Date {
        generatedAt.addingTimeInterval(maxAge)
    }

    public static func secondsUntilRefresh(generatedAt: Date?, now: Date,
                                           maxAge: TimeInterval = MediaMapRefreshPolicy.defaultMaxAge) -> TimeInterval {
        guard let generatedAt else { return 0 }
        return max(0, nextRefreshDate(generatedAt: generatedAt, maxAge: maxAge).timeIntervalSince(now))
    }
}

/// 同一个 key（`all` / `local` / `nas:<share>`）的刷新不并发；期间的重复请求合并成一次尾随重跑。
public struct MediaMapRefreshScheduler: Sendable {
    public enum Decision: Equatable, Sendable { case start, coalesced }
    private var running: Set<String> = []
    private var queued: Set<String> = []

    public init() {}
    public var inFlight: Set<String> { running }
    public var pending: Set<String> { queued }

    public mutating func request(_ key: String) -> Decision {
        if running.contains(key) { queued.insert(key); return .coalesced }
        running.insert(key)
        return .start
    }

    /// 当前扫描结束：有排队请求时重新占用并返回 true（调用方再扫一次），否则释放。
    public mutating func finish(_ key: String) -> Bool {
        running.remove(key)
        if queued.remove(key) != nil { running.insert(key); return true }
        return false
    }
}

// MARK: - 有界扫描器

public struct MediaMapScanLimits: Sendable, Equatable {
    /// 2 GiB / 约 1 KiB 每条，作为默认文件数上限；真正停扫还看存储预算。
    public static let budgetMaxFiles = MediaMapStore.storageBudgetBytes / 1_024
    public var maxFiles: Int
    public var maxDepth: Int
    public var maxDuration: TimeInterval
    public var pageSize: Int
    public var maxPagesPerDirectory: Int
    public var maxStorageBytes: Int
    public init(maxFiles: Int = MediaMapScanLimits.budgetMaxFiles, maxDepth: Int = 24,
                maxDuration: TimeInterval = 1_800, pageSize: Int = 200,
                maxPagesPerDirectory: Int = 1_000,
                maxStorageBytes: Int = MediaMapStore.storageBudgetBytes) {
        self.maxFiles = maxFiles; self.maxDepth = maxDepth; self.maxDuration = maxDuration
        self.pageSize = pageSize; self.maxPagesPerDirectory = maxPagesPerDirectory
        self.maxStorageBytes = maxStorageBytes
    }
    public static let `default` = MediaMapScanLimits()

    public func remaining(usedFiles: Int, usedBytes: Int, elapsed: TimeInterval) -> MediaMapScanLimits {
        var copy = self
        copy.maxFiles = max(0, maxFiles - usedFiles)
        copy.maxStorageBytes = max(0, maxStorageBytes - usedBytes)
        copy.maxDuration = max(0, maxDuration - elapsed)
        return copy
    }
}

public typealias MediaMapScanProgressHandler = @Sendable (_ files: Int, _ detail: String) -> Void

public struct MediaMapScanRoot: Sendable, Equatable {
    /// 远端共享名（写入地图条目，与界面共享列表一致）。
    public let share: String
    /// M05 `/browse` 的 `share` 参数：必须是配置名 `ui-…`，不能用远端共享名。
    public let browseShare: String
    public let grantLabel: String
    public let rootURI: String
    public let endpoint: MTServiceEndpoint
    public init(share: String, grantLabel: String, rootURI: String, endpoint: MTServiceEndpoint,
                browseShare: String? = nil) {
        self.share = share
        if let browseShare, !browseShare.isEmpty { self.browseShare = browseShare }
        else { self.browseShare = share }
        self.grantLabel = grantLabel; self.rootURI = rootURI; self.endpoint = endpoint
    }
}

public struct MediaMapScanResult: Sendable, Equatable {
    public var entries: [MediaMap.Entry] = []
    public var truncated = false
    public var roots = 0
    /// 1.5.0.33：截断/未完整的原因（诊断日志用；为空且 truncated=true 表示旧版本未记录原因）。
    public var truncationReasons: [String] = []
    public init(entries: [MediaMap.Entry] = [], truncated: Bool = false, roots: Int = 0,
                truncationReasons: [String] = []) {
        self.entries = entries; self.truncated = truncated; self.roots = roots
        self.truncationReasons = truncationReasons
    }
}

/// NAS `/browse` 分页递归扫描（只读）。失败/超限/超时只置 `truncated`，不影响授权、不抛错。
public enum MediaMapNASScanner {
    private static let rootTitle = "文件列表"

    static func browseRoute(share: String, uri: String, page: Int) -> String {
        var route = URLComponents(); route.path = "/browse"
        route.queryItems = [URLQueryItem(name: "share", value: share),
                            URLQueryItem(name: "path", value: uri),
                            URLQueryItem(name: "page", value: String(page))]
        guard let encoded = route.string else { return "/browse" }
        return encoded.replacingOccurrences(of: "+", with: "%2B")
    }

    public static func scan(root: MediaMapScanRoot, limits: MediaMapScanLimits = .default,
                            now: @escaping @Sendable () -> Date = { Date() },
                            progress: MediaMapScanProgressHandler? = nil) async -> MediaMapScanResult {
        if limits.maxFiles <= 0 || limits.maxStorageBytes <= 0 || limits.maxDuration <= 0 {
            return MediaMapScanResult(truncated: true, roots: 0, truncationReasons: ["limits.zero"])
        }
        // 1.5.1：NAS 大目录的一页 browse 可能超过 5s；单个页失败不再整张地图停在 ~30MB。
        // 10s×重试 1 次，外层 scanNAS 还会在 share 被用户切换后重新 select + 重扫（见 MediaMapCenter）。
        let client = MTServiceClient(endpoint: root.endpoint, timeout: 10, maxRetries: 1)
        let deadline = now().addingTimeInterval(limits.maxDuration)
        let rootFolder = MediaMap.Folder(id: root.rootURI, title: rootTitle)
        var stack: [(uri: String, depth: Int, chain: [MediaMap.Folder])] = [(root.rootURI, 0, [rootFolder])]
        var entries: [MediaMap.Entry] = []
        var seen = Set<String>()
        var truncated = false
        var stopped = false
        var usedBytes = 0
        var reasons: [String] = []
        while let frame = stack.popLast(), !stopped {
            if now() >= deadline { truncated = true; reasons.append("timeout"); break }
            var page = 1
            while true {
                if now() >= deadline { truncated = true; stopped = true; reasons.append("timeout"); break }
                let route = browseRoute(share: root.browseShare, uri: frame.uri, page: page)
                let rows: [MTBrowseEntry]
                do { rows = try await client.get(route, as: [MTBrowseEntry].self) }
                catch {
                    let code = (error as? MTError)?.code ?? (error as? MTError)?.message ?? "unknown"
                    truncated = true; stopped = true
                    reasons.append("browse-failed:\(root.share):p\(page):\(code)")
                    break
                }
                for row in rows {
                    if MediaMap.isIgnoredName(row.name) || !row.readable || row.path.isEmpty { continue }
                    if row.isDir {
                        if frame.depth < limits.maxDepth {
                            stack.append((row.path, frame.depth + 1,
                                          frame.chain + [MediaMap.Folder(id: row.path, title: row.name)]))
                        } else { truncated = true; reasons.append("depth") }
                    } else {
                        guard seen.insert(row.path).inserted else { continue }
                        if entries.count >= limits.maxFiles { truncated = true; stopped = true; reasons.append("max-files"); break }
                        let entry = MediaMap.Entry(
                            id: MediaMap.entryID(source: .nas, path: row.path), source: .nas,
                            share: root.share, grantLabel: root.grantLabel, rootURI: root.rootURI,
                            path: row.path, name: row.name, chain: frame.chain,
                            kind: MediaMap.kind(forName: row.name), sizeBytes: max(0, row.sizeBytes))
                        let nextBytes = usedBytes + MediaMap.estimatedBytes(for: entry)
                        if nextBytes > limits.maxStorageBytes { truncated = true; stopped = true; reasons.append("storage"); break }
                        entries.append(entry)
                        usedBytes = nextBytes
                        if entries.count == 1 || entries.count % 25 == 0 {
                            progress?(entries.count, root.share + " · " + row.name)
                        }
                    }
                }
                if stopped { break }
                if rows.count < limits.pageSize { break }
                page += 1
                if page > limits.maxPagesPerDirectory { truncated = true; stopped = true; reasons.append("pages"); break }
            }
        }
        progress?(entries.count, root.share)
        return MediaMapScanResult(entries: MediaMap.sorted(entries), truncated: truncated, roots: 1,
                                  truncationReasons: Array(Set(reasons)).sorted())
    }
}

/// 已授权本地目录扫描（只读）：只进入 `canRead` 确认的解析后路径；跳过隐藏/系统项；
/// 符号链接解析后逃出授权范围的条目不收录；带访问集合防环；数量/深度/时长有界。
///
/// 1.5.0.21 修复：`/`（全部本地文件）不再从根目录乱序全盘扫——展开为当前用户主目录 + `/Volumes`，
/// 跳过 `/Applications`、`/System`、`/Library`、`/private` 与 .app/.bundle/.photoslibrary 等包；
/// 目录按用户媒体目录优先排序；文件按「先 video/audio，再 subtitle/图片/其他」分两队列收集，
/// 存储预算 2 GB，图片/杂项不会先把可播放媒体挤掉。普通具体 grant 仍按原语义扫描（不套用系统目录排除）。
public enum MediaMapLocalScanner {
    public struct Root: Sendable, Equatable {
        public let scanPath: String
        public let rootURI: String
        public let grant: String
        public let restricted: Bool
    }

    /// 展开后的扫描根（`/` → 用户主目录 + /Volumes；普通 grant 各自成一个根）。
    /// rootURI 必须等于 `CinemaLocalFilePageFactory.make(rootPath:)` 的 startURI。
    public static func roots(grants: [String], homePath: String? = nil, volumesPath: String? = nil) -> [Root] {
        var out: [Root] = []
        var seen = Set<String>()
        let fm = FileManager.default
        func add(_ path: String, rootURI: String, grant: String, restricted: Bool) {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard resolved.hasPrefix("/"), !resolved.utf8.contains(0), resolved != "/",
                  seen.insert(resolved).inserted else { return }
            out.append(Root(scanPath: resolved, rootURI: rootURI, grant: grant, restricted: restricted))
        }
        if grants.contains(where: { $0 == "/" }) {
            let rawHome = homePath ?? fm.homeDirectoryForCurrentUser.path
            let home = URL(fileURLWithPath: rawHome).resolvingSymlinksInPath().path
            if home.hasPrefix("/"), home != "/" {
                add(home, rootURI: URL(fileURLWithPath: home).absoluteString, grant: "/", restricted: true)
            }
            let volumes = volumesPath ?? "/Volumes"
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: volumes, isDirectory: &isDir), isDir.boolValue {
                add(volumes, rootURI: URL(fileURLWithPath: volumes).absoluteString, grant: "/", restricted: true)
            }
        }
        for grant in grants where grant != "/" {
            guard grant.hasPrefix("/"), !grant.utf8.contains(0) else { continue }
            add(grant, rootURI: URL(fileURLWithPath: grant).absoluteString, grant: grant, restricted: false)
        }
        return out
    }

    /// 展开根内要跳过的系统/应用目录（仅 restricted 根生效；普通具体 grant 不受影响）。
    private static let expandedDenyDirectories: Set<String> = [
        "library", "applications", "system", "private", "usr", "bin", "sbin", "opt", "cores", "dev",
        "network", "net", "home", "tmp", "var", "etc", "run", "mnt", "recovery", "lost+found",
        "node_modules", "$recycle.bin",
    ]
    private static let packageSuffixes: [String] = [
        ".app", ".appex", ".framework", ".bundle", ".plugin", ".kext", ".photoslibrary", ".tvlibrary",
        ".musiclibrary", ".imovielibrary", ".aplibrary", ".fcpbundle", ".fcplibrary", ".sparsebundle",
        ".xcodeproj", ".xcworkspace", ".playground", ".rtfd", ".pkg", ".mpkg", ".pages", ".numbers",
        ".keynote", ".band", ".dsym",
    ]
    /// 用户媒体目录优先（中英文），其余目录按名字排序。
    private static let priorityDirectories: Set<String> = [
        "movies", "movie", "videos", "video", "downloads", "download", "desktop", "documents", "document",
        "影片", "电影", "视频", "下载", "桌面", "文稿", "文档", "music", "音乐", "pictures", "photos",
        "图片", "照片", "media", "媒体",
    ]

    static func directoryPriority(_ name: String) -> Int {
        let lower = name.lowercased()
        if priorityDirectories.contains(lower) { return 2 }
        for token in ["movie", "video", "film", "影片", "电影", "视频", "下载", "music", "音乐", "picture", "photo", "图片", "照片"]
        where lower.contains(token) { return 1 }
        return 0
    }

    private static func isExpandedSkippedDirectory(_ name: String) -> Bool {
        let lower = name.lowercased()
        if expandedDenyDirectories.contains(lower) { return true }
        return packageSuffixes.contains { lower.hasSuffix($0) }
    }

    public static func scan(grants: [String], limits: MediaMapScanLimits = .default,
                            canRead: @escaping @Sendable (String) -> Bool,
                            homePath: String? = nil, volumesPath: String? = nil,
                            now: @escaping @Sendable () -> Date = { Date() },
                            progress: MediaMapScanProgressHandler? = nil) -> MediaMapScanResult {
        if limits.maxFiles <= 0 || limits.maxStorageBytes <= 0 || limits.maxDuration <= 0 {
            return MediaMapScanResult(truncated: true, truncationReasons: ["limits.zero"])
        }
        let deadline = now().addingTimeInterval(limits.maxDuration)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        let fm = FileManager.default
        let roots = Self.roots(grants: grants, homePath: homePath, volumesPath: volumesPath)
        var result = MediaMapScanResult()
        var seenDirs = Set<String>()
        var seenFiles = Set<String>()
        var media: [MediaMap.Entry] = []   // 先收 video/audio，保证不被图片/杂项挤掉
        var other: [MediaMap.Entry] = []   // 再补 subtitle/image/other
        var truncated = false
        var stopped = false
        var otherOverflow = false
        var usedBytes = 0
        var collected = 0
        var reasons: [String] = []

        for root in roots where !stopped {
            let rootFolder = MediaMap.Folder(id: root.rootURI, title: "本地文件")
            let rootURL = URL(fileURLWithPath: root.scanPath)
            // 展开根（home / Volumes）从家目录起算多 4 层：用户影片常在 ~/项目/… 较深处；
            // 仍是有限深度（默认 12），普通具体 grant 的 maxDepth 语义不变。
            let depthLimit = root.restricted ? limits.maxDepth + 4 : limits.maxDepth
            var stack: [(url: URL, depth: Int, chain: [MediaMap.Folder])] = [(rootURL, 0, [rootFolder])]
            result.roots += 1
            while let frame = stack.popLast(), !stopped {
                if now() >= deadline { truncated = true; reasons.append("timeout"); break }
                guard seenDirs.insert(frame.url.path).inserted else { continue }
                guard let children = try? fm.contentsOfDirectory(at: frame.url, includingPropertiesForKeys: keys,
                                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                var dirs: [(url: URL, name: String, priority: Int)] = []
                for child in children {
                    if now() >= deadline { truncated = true; stopped = true; reasons.append("timeout"); break }
                    let name = child.lastPathComponent
                    if MediaMap.isIgnoredName(name) { continue }
                    let resolved = child.resolvingSymlinksInPath()
                    let resolvedPath = resolved.path
                    guard resolvedPath.hasPrefix("/"), !resolvedPath.utf8.contains(0), canRead(resolvedPath) else { continue }
                    if root.restricted {
                        // 展开根只收实际位于根内的路径：/Volumes/Macintosh HD -> / 等链接逃逸直接跳过。
                        guard resolvedPath == root.scanPath || resolvedPath.hasPrefix(root.scanPath + "/") else { continue }
                    }
                    guard let values = try? resolved.resourceValues(forKeys: Set(keys)) else { continue }
                    if values.isDirectory == true {
                        if root.restricted, Self.isExpandedSkippedDirectory(name) { continue }
                        guard frame.depth < depthLimit else { truncated = true; reasons.append("depth"); continue }
                        dirs.append((resolved, name, Self.directoryPriority(name)))
                    } else if values.isRegularFile == true {
                        guard seenFiles.insert(resolved.absoluteString).inserted else { continue }
                        let kind = MediaMap.kind(forName: name)
                        let entry = MediaMap.Entry(
                            id: MediaMap.entryID(source: .local, path: resolved.absoluteString), source: .local,
                            share: "", grantLabel: root.grant, rootURI: root.rootURI,
                            path: resolved.absoluteString, name: name, chain: frame.chain,
                            kind: kind, sizeBytes: Int64(max(0, values.fileSize ?? 0)))
                        let nextBytes = usedBytes + MediaMap.estimatedBytes(for: entry)
                        if nextBytes > limits.maxStorageBytes { truncated = true; stopped = true; reasons.append("storage"); break }
                        if kind == .video || kind == .audio {
                            if media.count < limits.maxFiles { media.append(entry); usedBytes = nextBytes; collected += 1 }
                            else { truncated = true; stopped = true; reasons.append("max-files"); break }
                        } else if other.count < limits.maxFiles {
                            other.append(entry); usedBytes = nextBytes; collected += 1
                        } else {
                            otherOverflow = true; truncated = true; reasons.append("max-files")
                        }
                        if collected == 1 || collected % 25 == 0 { progress?(collected, name) }
                    }
                }
                if stopped { break }
                // 先访问高优先级目录（stack popLast 取最后入栈的）。
                for dir in dirs.sorted(by: { lhs, rhs in
                    if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }).reversed() {
                    stack.append((dir.url, frame.depth + 1,
                                  frame.chain + [MediaMap.Folder(id: dir.url.absoluteString, title: dir.name)]))
                }
            }
        }
        let remaining = max(0, limits.maxFiles - media.count)
        var merged = media
        merged.append(contentsOf: other.prefix(remaining))
        if other.count > remaining || otherOverflow { truncated = true; reasons.append("max-files") }
        result.entries = MediaMap.sorted(merged)
        result.truncated = truncated
        result.truncationReasons = Array(Set(reasons)).sorted()
        progress?(result.entries.count, "本地目录")
        return result
    }
}

// MARK: - 工具文本：get_media_map

public enum MediaMapSummary {
    public static let textLimit = 6_000

    /// `get_media_map` 的返回文本：状态 / 生成时间 / 总数 / 视频数 / 截断 / 视频文件名摘要 / 如何搜索播放。
    public static func text(map: MediaMap?, now: Date = Date(), maxVideoLines: Int = 80) -> String {
        guard let map else {
            return [
                "媒体地图：尚未生成（没有已授权的 NAS 目录或本地目录）。",
                "生成方式：首次授权 NAS 共享或本地目录后会自动生成；也可在管理页面手动收集，或在「网络与 NAS」/「本地文件」重新授权以触发。",
                "说明：首次授权自动生成，此后每周自动更新（地图 generatedAt 超过 7 天会自动刷新）。存储预算 2 GB。",
                "用法：授权完成后用 search_media {\"query\":\"片名\"} 查本地；本地没有高置信度才用 browser_search 去 B 站。",
            ].joined(separator: "\n")
        }
        let f = MediaMapSearch.shortDate
        var lines: [String] = []
        lines.append("媒体地图：已生成")
        lines.append("生成时间：\(f(map.generatedAt))（\(max(0, Int(now.timeIntervalSince(map.generatedAt) / 86_400))) 天前）")
        lines.append("主机：\(map.host.isEmpty ? "未连接 NAS" : map.host)")
        lines.append("总条目：\(map.entries.count) · 视频：\(map.videoEntries.count)")
        lines.append("来源：NAS \(map.count(.nas)) 条 / 本地目录 \(map.count(.local)) 条")
        if map.count(.nas) == 0 {
            if map.host.isEmpty {
                lines.append("NAS 条目为 0：当前未连接 NAS。请先在「网络与 NAS」登录并授权目录，不要把这说成盘上没有文件。")
            } else {
                lines.append("NAS 条目为 0：主机 \(map.host) 已记录，但地图里还没有 NAS 文件。可能尚未授权目录、授权尚未恢复，或扫描未完成。请确认已授权后稍等再查，不要把这说成盘上没有文件。")
            }
        }
        lines.append("分类：" + MediaMap.Kind.allCases.map { kind in "\(kind.label) \(map.entries.filter { $0.kind == kind }.count)" }.joined(separator: " · "))
        lines.append("截断：\(map.truncated ? "是（扫描未完整：可能达到文件数/深度/时长/2 GB 存储上限，或某个 NAS 共享/目录读取失败、超时；未收录全部文件）" : "否")")
        lines.append("刷新：首次授权自动生成，此后每周自动更新（7 天过期自动刷新）；也可在管理页面手动收集。存储预算 2 GB。")
        lines.append("用法：播放先 search_media {\"query\":\"片名\"} → 高置信度才 play_media {\"id\":\"…\"} → get_playback_state 回读；本地没有高置信度再用 browser_search 去 B 站。在 NAS 找文件（含非视频）用 search_nas_files {\"queries\":[\"片名\",\"别名\"]}，从返回结果里选；视频/音频才 play_media，其他文件只汇报位置。")
        let videos = map.videoEntries
        if videos.isEmpty {
            lines.append("视频文件名摘要：暂无视频文件。")
        } else {
            lines.append("视频文件名摘要（最多列 \(maxVideoLines) 个）：")
            for entry in videos.prefix(maxVideoLines) {
                lines.append("- \(entry.name)［\(entry.source.label)］")
            }
            if videos.count > maxVideoLines { lines.append("（还有 \(videos.count - maxVideoLines) 个视频未列出；请用 search_media 查询）") }
        }
        return MediaMapSearch.clip(lines.joined(separator: "\n"), maxBytes: textLimit)
    }
}

// MARK: - 播放错误（可读中文；不泄露文件路径以外的内容）

public enum MediaPlaybackError: Error, LocalizedError, Equatable, Sendable {
    case mapMissing
    case entryNotFound(String)
    case sourceMismatch
    case unplayable(String)
    case unauthorized(String)
    case notConnected(String)
    case stale(String)
    case openingFailed(String)
    case unconfirmed(String)
    case busy

    public var errorDescription: String? {
        switch self {
        case .mapMissing:
            "还没有媒体地图：请先在「网络与 NAS」或「本地文件」授权目录（首次授权会自动生成），再试 search_media；没有高置信度时用 browser_search。"
        case .entryNotFound(let id):
            "媒体地图里没有 id「\(id)」（地图可能已更新）；请重新 search_media，不要猜 id。"
        case .sourceMismatch:
            "地图条目的来源与播放路径不匹配，请重新 search_media。"
        case .unplayable(let what):
            "不是可播放的视频/音频：\(what)。请改用 video/audio 条目。"
        case .unauthorized(let what):
            "授权已失效或目录未授权：\(what)。请重新 search_media 或到授权页确认；不会自动扩权。"
        case .notConnected(let what):
            "NAS 未连接或共享不可用：\(what)。请到「网络与 NAS」重新连接后重试。"
        case .stale(let what):
            "媒体地图/目录已变化：\(what)。请重新 search_media。"
        case .openingFailed(let what):
            "无法打开媒体页：\(what)。"
        case .unconfirmed(let what):
            "已发起播放但未回读到播放器：\(what)。请用 get_playback_state 确认。"
        case .busy:
            "影院正在切换页面，稍后重试。"
        }
    }
}
