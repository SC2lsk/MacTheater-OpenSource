// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M05 · 文件: NASNetworkVolumeLaunchProbe.swift · 责任: 新版本首次启动的两级网络卷预授权探测
import CoreKit
import Foundation

/// 新版本首次启动的 NAS 网络卷预授权探测。
///
/// 目标：新版本首次正常启动、首页已显示后，用只读 `FileManager` 访问打开“首个已挂载的非本地卷”
/// 的卷根（第 1 级）以及其中前几个子目录（第 2 级），让 macOS 的「访问网络卷上的文件」TCC 弹窗
/// 提前出现。只列目录：不读取文件内容、不写文件、不挂载、不导航、不打开 NAS 页面或登录 sheet、
/// 不改路由；无网络卷时不标记版本，下次启动再试。日志只记录层级、计数与错误类别，
/// 不记录卷名、共享名或路径。
public enum NASNetworkVolumeLaunchProbe {
    /// in-app 网络卷说明的同意标记（与 `CinemaNASHome` 共用；语义保持不变）。
    public static let consentKey = "nas.networkVolume.consented"
    /// 已在该 `CFBundleVersion` 完成启动探测的版本标记；只有找到非本地卷并尝试后才写入。
    public static let probedVersionKey = "nas.networkVolume.probedVersion"
    /// 第 2 级默认最多列出的子目录数。
    public static let defaultMaxLevel2Directories = 3

    /// 列目录返回的一项；`isDirectory` 应来自 `.isDirectoryKey`（不读取目录内容）。
    public struct Entry: Equatable, Sendable {
        public let url: URL
        public let isDirectory: Bool

        public init(url: URL, isDirectory: Bool) {
            self.url = url
            self.isDirectory = isDirectory
        }
    }

    /// 一次探测的计数/错误类别结果；不含卷名、共享名或路径，可安全写入日志。
    public struct Result: Equatable, Sendable {
        /// 找到首个非本地卷并已尝试列其根目录（无论第 1 级成功与否）。
        public let attempted: Bool
        /// 第 1 级列卷根是否成功。
        public let level1Succeeded: Bool
        /// 第 1 级返回的条目数（失败为 0）。
        public let level1EntryCount: Int
        /// 第 2 级实际尝试列出的子目录数（受 `maxLevel2Directories` 限制）。
        public let level2Attempted: Int
        /// 第 2 级成功列出的子目录数。
        public let level2Succeeded: Int
        /// 第 1 级首个失败的类别（`NSError.domain#code`），无失败为 nil。
        public let level1Failure: String?
        /// 第 2 级首个失败的类别（`NSError.domain#code`），无失败为 nil。
        public let level2Failure: String?

        public init(attempted: Bool, level1Succeeded: Bool, level1EntryCount: Int,
                    level2Attempted: Int, level2Succeeded: Int,
                    level1Failure: String?, level2Failure: String?) {
            self.attempted = attempted
            self.level1Succeeded = level1Succeeded
            self.level1EntryCount = level1EntryCount
            self.level2Attempted = level2Attempted
            self.level2Succeeded = level2Succeeded
            self.level1Failure = level1Failure
            self.level2Failure = level2Failure
        }

        /// 找到非本地卷并尝试后记录当前版本；没有非本地卷（`attempted == false`）不记录，下次启动再试。
        public var recordsProbedVersion: Bool { attempted }

        /// 安全日志字段：只有层级、计数与错误类别（`NSError.domain#code`）；绝不含卷名/共享名/路径。
        /// 第 2 级尝试/成功数拆成两个独立整数字段，字段值中不出现 `/` 等路径分隔符。
        public var logFields: [String: String] {
            [
                "attempted": attempted ? "true" : "false",
                "level1": level1Succeeded ? "ok" : "failed",
                "level1Entries": String(level1EntryCount),
                "level2Attempted": String(level2Attempted),
                "level2Succeeded": String(level2Succeeded),
                "error": [level1Failure, level2Failure].compactMap { $0 }.first ?? "none",
            ]
        }
    }

    /// 版本门控：已同意 in-app 说明、当前版本非空、且该版本尚未探测过 → 才探测。
    /// 已同意说明的用户不会重复看到 in-app 弹窗，但每个新版本首次启动仍探测一次。
    public static func shouldProbe(consented: Bool, probedVersion: String?, currentVersion: String) -> Bool {
        guard consented else { return false }
        let current = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !current.isEmpty else { return false }
        let probed = probedVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        return probed != current
    }

    /// 两级探测纯逻辑（供测试注入卷列表、是否本地判定与列目录闭包）。
    ///
    /// 顺序：在卷列表中找到**首个** `isLocal == false` 的卷 → 第 1 级列其根目录 → 取第 1 级返回条目中
    /// 前 `maxLevel2Directories` 个目录 → 第 2 级逐个列这些子目录。第 1/2 级失败均容错（`try?` 语义），
    /// 不抛出；第 1 级失败时不再做第 2 级。只选首个非本地卷，不会回退到后续卷。
    public static func probe(
        volumes: [URL],
        isLocal: (URL) -> Bool,
        maxLevel2Directories: Int = defaultMaxLevel2Directories,
        listDirectory: (URL) throws -> [Entry]
    ) -> Result {
        guard let volume = volumes.first(where: { !isLocal($0) }) else {
            return Result(attempted: false, level1Succeeded: false, level1EntryCount: 0,
                          level2Attempted: 0, level2Succeeded: 0,
                          level1Failure: nil, level2Failure: nil)
        }
        var level1Entries: [Entry] = []
        var level1Failure: String?
        do { level1Entries = try listDirectory(volume) }
        catch { level1Failure = errorCategory(error) }

        let cap = max(0, maxLevel2Directories)
        let secondLevelDirectories: [URL] = level1Failure == nil
            ? level1Entries.filter(\.isDirectory).prefix(cap).map(\.url)
            : []
        var level2Attempted = 0
        var level2Succeeded = 0
        var level2Failure: String?
        for directory in secondLevelDirectories {
            level2Attempted += 1
            do {
                _ = try listDirectory(directory)
                level2Succeeded += 1
            } catch {
                // 单个子目录失败不阻断其余子目录；只保留首个错误类别。
                if level2Failure == nil { level2Failure = errorCategory(error) }
            }
        }
        return Result(attempted: true, level1Succeeded: level1Failure == nil,
                      level1EntryCount: level1Entries.count,
                      level2Attempted: level2Attempted, level2Succeeded: level2Succeeded,
                      level1Failure: level1Failure, level2Failure: level2Failure)
    }

    /// 生产实现：读取当前挂载卷（`.skipHiddenVolumes`）与 `.volumeIsLocalKey`；仅对首个非本地卷做
    /// 两级只读列目录（`.skipsHiddenFiles`，不读取文件内容、不写文件）。找到非本地卷并尝试后写
    /// `nas.launchProbe.result` 日志；没有非本地卷写 `nas.launchProbe.skipped`（不记卷名/路径）。
    ///
    /// 无法判定 `volumeIsLocal` 的卷按本地卷跳过（与 1.2.0 启动预授权探测的保守语义一致）。
    public static func probeMountedNetworkVolumes(
        fileManager: FileManager = .default,
        maxLevel2Directories: Int = defaultMaxLevel2Directories
    ) -> Result {
        let urls = fileManager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey],
                                                 options: [.skipHiddenVolumes]) ?? []
        let result = probe(volumes: urls, isLocal: { url in
            (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
        }, maxLevel2Directories: maxLevel2Directories, listDirectory: { url in
            let entries = try fileManager.contentsOfDirectory(at: url,
                includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            return entries.map { entry in
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                return Entry(url: entry, isDirectory: isDirectory)
            }
        })
        if result.attempted {
            MTLog.info("nas.launchProbe.result", result.logFields)
        } else {
            MTLog.info("nas.launchProbe.skipped", ["reason": "noNetworkVolume"])
        }
        return result
    }

    /// 错误类别只含 `NSError.domain#code`，不含 `localizedDescription`（可能带路径）。
    private static func errorCategory(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code)"
    }
}
