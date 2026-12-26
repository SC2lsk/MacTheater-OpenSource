// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserRecents.swift · 责任: 最近访问的本地记录与失败关闭式持久化

import CoreKit
import Foundation

/// 最近访问记录存储。只在内存中排序去重，落盘为单个 JSON 文件。
///
/// - Note: 记录属于本模块数据，不是系统设置；不经过 M14 状态引擎。
struct BrowserRecentsStore: Sendable {
    static let limit = 50
    private static let schemaVersion = 1

    private(set) var visits: [MTBrowserVisit] = []
    private let fileURL: URL?

    /// 创建存储并读取已有记录。
    ///
    /// - Parameter fileURL: 记录文件路径；`nil` 时只保存在内存。
    /// - Returns: 读取完成的存储；文件缺失或损坏时从空列表开始。
    /// - Throws: 无。
    /// - Note: 不创建文件；仅在已有有效文件含旧版留下的 URL 凭据时立即清理。
    init(fileURL: URL?) {
        self.fileURL = fileURL
        let loaded = Self.loadVisits(fileURL)
        visits = loaded.visits
        if loaded.hadCredentials { save() }
    }

    /// 记录一次页面访问。
    ///
    /// - Parameters:
    ///   - url: 页面地址；非 HTTP(S) 或含明确 URL 凭据时忽略。
    ///   - title: 页面标题，空串使用主机名。
    ///   - date: 访问时间。
    /// - Returns: 记录内容是否发生变化。
    /// - Throws: 无。
    /// - Note: 同 URL 去重并移到最前，超过 50 条淘汰最旧。
    mutating func record(_ url: URL, title: String, at date: Date = Date()) -> Bool {
        guard CinemaWebLinks.isSupported(url) else { return false }
        let text = url.absoluteString
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayTitle = trimmedTitle.isEmpty ? (url.host ?? BrowserStrings.Recents.fallbackTitle) : trimmedTitle
        let visit = MTBrowserVisit(url: text, title: displayTitle, visitedAt: date)
        var next = visits.filter { $0.url != text }
        next.insert(visit, at: 0)
        if next.count > Self.limit { next.removeLast(next.count - Self.limit) }
        guard next != visits else { return false }
        visits = next
        return true
    }

    /// 把当前记录原子写回磁盘。
    ///
    /// - Returns: 是否成功写入；`nil` 路径视为成功（仅内存）。
    /// - Throws: 无；失败记录 warn 日志，不影响浏览。
    /// - Note: 先写临时文件再 rename；损坏旧文件不会被静默覆盖成空表以外的东西。
    @discardableResult
    mutating func save() -> Bool {
        guard let fileURL else { return true }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let payload = Payload(version: Self.schemaVersion, visits: visits)
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            MTLog.warn("browser.recents.save.failed", ["reason": "write"])
            return false
        }
    }

    /// 读取记录文件。
    ///
    /// - Parameter fileURL: 记录文件路径。
    /// - Returns: 已过滤的记录及是否需要擦除旧版保存的凭据；文件缺失、损坏或版本不符时为空。
    /// - Throws: 无。
    /// - Note: 不修改损坏或版本未知的文件；超额记录按文件中的原顺序截取。
    private static func loadVisits(_ fileURL: URL?) -> (visits: [MTBrowserVisit], hadCredentials: Bool) {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return ([], false) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(Payload.self, from: data),
              payload.version == schemaVersion else {
            MTLog.warn("browser.recents.load.ignored", ["reason": "format"])
            return ([], false)
        }
        var seen = Set<String>()
        var visits: [MTBrowserVisit] = []
        var hadCredentials = false
        for visit in payload.visits {
            guard let url = URL(string: visit.url) else { continue }
            if url.user != nil || url.password != nil { hadCredentials = true }
            guard visits.count < limit, CinemaWebLinks.isSupported(url), seen.insert(visit.url).inserted else { continue }
            visits.append(visit)
        }
        return (visits, hadCredentials)
    }

    private struct Payload: Codable {
        var version: Int
        var visits: [MTBrowserVisit]
    }
}
