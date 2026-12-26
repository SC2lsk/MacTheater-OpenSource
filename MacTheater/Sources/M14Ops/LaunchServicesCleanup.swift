// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: LaunchServicesCleanup.swift · 责任: 新版本首次启动清理旧版本 LaunchServices 登记

import CoreKit
import Foundation

/// 1.5.0.31：清理 MacTheater 旧版本在 LaunchServices 里的登记。
///
/// 所有正式版本共用 `com.mactheater.cinema`，所有开发快照共用
/// `com.mactheater.cinema.development`。系统里一旦累积多个副本，`NSWorkspace.urlForApplication`、
/// AppleScript 的 `tell application "MacTheater"` 或“授权后退出并重新打开”会命中旧副本
/// （1.5.0.30 的 AI 会话实测命中 1005.7 / 1.0.20 快照，并把旧客户端拉起）。
///
/// 每次发版后靠人工 `lsregister` 清理不可持续：新版本首次启动时自动执行一次——注销除当前 app
/// 外的全部同名旧登记（含路径已不存在的幽灵记录），重新登记当前 app。只改 LaunchServices
/// 登记；不删除任何 .app、源码、回退包或用户数据。
public enum LaunchServicesCleanup {
    /// 需要治理的 bundle id（正式 + 开发）。不碰其它 `com.mactheater.*` 测试/假应用。
    public static let targetBundleIDs: Set<String> = [
        "com.mactheater.cinema",
        "com.mactheater.cinema.development",
    ]

    /// macOS 自带的 LaunchServices 注册工具（对固定系统路径调用，不接受外部输入）。
    public static let lsregisterPath =
        "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    public struct Record: Equatable, Sendable {
        public let identifier: String
        public let path: String

        public init(identifier: String, path: String) {
            self.identifier = identifier
            self.path = path
        }
    }

    /// 解析 `lsregister -dump`：bundle 块之间用一整行 `-----` 分隔；每块取第一处 `path:`
    /// 与第一处 `identifier:`（块首的 `bundle id:` 只是显示名，不能当 bundle identifier）。
    /// 只返回 `targetBundleIDs` 的块，按（identifier，规范化 path）去重。
    public static func records(inDump dump: String) -> [Record] {
        var result: [Record] = []
        var seen = Set<String>()
        var path: String?
        var identifier: String?

        func flush() {
            defer { path = nil; identifier = nil }
            guard let identifier, let path, targetBundleIDs.contains(identifier) else { return }
            let key = identifier + "\u{0}" + canonicalPath(path)
            guard seen.insert(key).inserted else { return }
            result.append(Record(identifier: identifier, path: path))
        }

        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("-----") {
                flush()
            } else if path == nil, line.hasPrefix("path:") {
                path = dumpPathField(String(line.dropFirst(5)))
            } else if identifier == nil, line.hasPrefix("identifier:") {
                identifier = String(line.dropFirst(11)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        flush()
        return result
    }

    /// 目标 bundle id 的 bundle 块总数（不去重）。同一路径可能对应多条 LS 记录，清理进度必须看
    /// 块数而不是去重后的路径数（1.5.0.33：否则只剩 1 条路径 + 2 个块时第一轮就会误判无进展）。
    public static func targetBlockCount(inDump dump: String) -> Int {
        var count = 0
        var identifier: String?
        func flush() {
            if let identifier, targetBundleIDs.contains(identifier) { count += 1 }
            identifier = nil
        }
        for line in dump.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("-----") {
                flush()
            } else if identifier == nil, line.hasPrefix("identifier:") {
                identifier = String(line.dropFirst(11)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        flush()
        return count
    }

    /// 除当前 app 之外、需要 `lsregister -u` 的旧登记路径。按规范化路径去重并保留首次出现顺序；
    /// 不要求路径存在（幽灵记录也清理——实测 `-u` 对不存在路径返回 0 并移除记录）。
    public static func stalePaths(inDump dump: String, keeping currentAppPath: String) -> [String] {
        let keep = canonicalPath(currentAppPath)
        var seen = Set<String>()
        var result: [String] = []
        for record in records(inDump: dump) {
            let key = canonicalPath(record.path)
            guard !key.isEmpty, key != keep, seen.insert(key).inserted else { continue }
            result.append(record.path)
        }
        return result
    }

    /// 版本 / 安装路径门控：新 build 或新安装路径才需要清理；同一 build 同一路径只做一次。
    /// 空 build / 空路径返回 false（没有可写的版本标记时不做无意义的清理）。
    public static func needsCleanup(lastBuild: String?, lastPath: String?, currentBuild: String,
                                    currentPath: String) -> Bool {
        let build = currentBuild.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = canonicalPath(currentPath)
        guard !build.isEmpty, !path.isEmpty else { return false }
        if (lastBuild ?? "").trimmingCharacters(in: .whitespacesAndNewlines) != build { return true }
        return canonicalPath(lastPath ?? "") != path
    }

    /// 当前 LaunchServices 解析是否已经只指向当前 app。`resolved` 是各目标 bundle id 的
    /// `NSWorkspace.urlForApplication` 结果（含 nil）。同一 build 已有 marker 时也要复查：
    /// 如果旧副本被 Spotlight/挂载等重新登记回来了，就在本次启动再次清理。
    public static func resolutionsNeedCleanup(resolved: [String: String?],
                                              currentBundleID: String,
                                              currentAppPath: String) -> Bool {
        let current = canonicalPath(currentAppPath)
        guard let own = resolved[currentBundleID] ?? nil, canonicalPath(own) == current else { return true }
        for (identifier, path) in resolved where identifier != currentBundleID {
            if let path, canonicalPath(path) != current { return true }
        }
        return false
    }

    /// 当前包的 build token：`CFBundleShortVersionString#CFBundleVersion[#devN]`。
    /// 开发快照额外带 `MTDevelopmentRevision`，保证 1.5.0.30 → 1.5.0.31 也会触发一次。
    public static func buildToken(info: [String: Any]) -> String? {
        func text(_ key: String) -> String {
            if let value = info[key] as? String { return value.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let value = info[key] as? NSNumber { return value.stringValue }
            return ""
        }
        let short = text("CFBundleShortVersionString")
        let build = text("CFBundleVersion")
        let revision = text("MTDevelopmentRevision")
        var parts = [short, build]
        if !revision.isEmpty { parts.append("dev" + revision) }
        let token = parts.filter { !$0.isEmpty }.joined(separator: "#")
        return token.isEmpty ? nil : token
    }

    /// 比较用的规范化路径：标准化、展开符号链接、小写（默认 APFS 不区分大小写）。
    public static func canonicalPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }

    /// `path: /a/b.app (0x1234)` → `/a/b.app`。
    private static func dumpPathField(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let suffix = value.range(of: " (0x", options: .backwards) {
            value = String(value[..<suffix.lowerBound])
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
