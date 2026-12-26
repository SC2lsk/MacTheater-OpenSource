// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

struct ArchiveStability: Sendable {
    private struct Key: Hashable { let task: String; let path: [String] }
    private struct Sample { let item: LocalArchive.Item; let since: ContinuousClock.Instant }
    private var samples: [Key: Sample] = [:]
    mutating func observe(task: String, item: LocalArchive.Item, now: ContinuousClock.Instant = .now) -> Bool {
        let key = Key(task: task, path: item.path)
        if let last = samples[key], last.item == item { return last.since.duration(to: now) >= .seconds(30) }
        samples[key] = Sample(item: item, since: now)
        return false
    }
    mutating func retain(_ live: [String: Set<[String]>]) {
        samples = samples.filter { live[$0.key.task]?.contains($0.key.path) == true }
    }
}

enum ArchiveMatcher {
    struct Plan: Sendable {
        let folder: [String]?
        let reason: String
    }
    private struct Title: Hashable {
        let title: String
        let number: Int
        let episode: Int?
        var folder: Title { Title(title: title, number: number, episode: episode == nil ? nil : 0) }
    }
    private struct Media {
        let title: Title
        let language: String?
    }
    private static func normalize(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: #"[ ._\-]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
    private static func parse(_ file: String) -> Media? {
        let name = file as NSString
        let ext = name.pathExtension.lowercased()
        var stem = name.deletingPathExtension
        var language: String?
        if ["srt", "ass", "vtt"].contains(ext) {
            let lang = (stem as NSString).pathExtension.lowercased()
            guard ["zh", "chs", "cht", "en", "ja", "zh-hans", "zh-hant"].contains(lang) else { return nil }
            language = lang; stem = (stem as NSString).deletingPathExtension
        } else if !["mkv", "mp4", "m4v", "mov", "avi"].contains(ext) { return nil }
        stem = stem.replacingOccurrences(of: #"(?i)(?:[ ._-](?:2160p|1080p|720p|4k|web-dl|bluray|hevc|x26[45]|hdr))+$"#, with: "", options: .regularExpression)
        if let parts = captures(#"^(.+?)[ ._-]+S(\d{1,2})E(\d{1,3})$"#, stem),
           let season = Int(parts[1]), let episode = Int(parts[2]), episode > 0, !normalize(parts[0]).isEmpty {
            return Media(title: Title(title: normalize(parts[0]), number: season, episode: episode), language: language)
        }
        guard let movie = movieTitle(stem) else { return nil }
        return Media(title: movie, language: language)
    }
    private static func movieTitle(_ name: String) -> Title? {
        guard let parts = captures(#"^(.+?)[ ._-]+\(?(19\d{2}|20\d{2})\)?$"#, name),
              let year = Int(parts[1]), !normalize(parts[0]).isEmpty else { return nil }
        return Title(title: normalize(parts[0]), number: year, episode: nil)
    }
    private static func folderKey(_ path: [String]) -> Title? {
        guard let last = path.last else { return nil }
        if path.count >= 2, let match = captures(#"^(?:season[ ._-]*|s)(\d{1,2})$"#, last), let n = Int(match[0]) {
            return Title(title: normalize(path[path.count - 2]), number: n, episode: 0)
        }
        return movieTitle(last)
    }
    static func plans(names: [String], folders: [[String]]) -> [Plan] {
        var index: [Title: [[String]]] = [:]
        for folder in folders {
            if let key = folderKey(folder) { index[key, default: []].append(folder) }
        }
        let media = names.map(parse)
        let groups = Dictionary(grouping: media.compactMap { $0 }, by: \.title)
        return media.map { item in
            guard let item else { return Plan(folder: nil, reason: "缺少年份、季集或语言信息") }
            let group = groups[item.title] ?? []
            let videos = group.filter { $0.language == nil }
            guard videos.count == 1 else { return Plan(folder: nil, reason: videos.isEmpty ? "没有对应影片" : "存在多个影片版本") }
            if let language = item.language, group.filter({ $0.language == language }).count > 1 {
                return Plan(folder: nil, reason: "同语言字幕不唯一")
            }
            let matches = index[item.title.folder] ?? []
            guard matches.count == 1 else { return Plan(folder: nil, reason: matches.isEmpty ? "未匹配到目录" : "多个目录符合条件") }
            return Plan(folder: matches[0], reason: item.title.episode == nil ? "片名和年份唯一匹配" : "剧名和季目录唯一匹配")
        }
    }
}
