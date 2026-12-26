// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp/GameMode · 文件: GameCandidateScanner.swift
// 责任: T122 子集——扫描 /Applications 与 ~/Applications 的候选 .app。
// 只做候选：不跟随符号链接、去重、有上限、可取消、权限失败可提示；最终添加仍走 RegisteredGame 签名检查。
import Foundation

struct GameCandidate: Equatable, Sendable, Identifiable {
    let url: URL
    let name: String
    let bundleID: String
    var id: String { url.standardizedFileURL.path }
}

struct GameCandidateScan: Equatable, Sendable {
    var candidates: [GameCandidate] = []
    var skippedSymlinks = 0
    var skippedInvalid = 0
    var unreadable: [URL] = []
    var truncated = false
    var cancelled = false
}

/// 跨 Task 的取消标志：GameLibrary 从 UI 点「取消扫描」时置位，detached 扫描轮询它。
final class GameCandidateScanCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

enum GameCandidateScanner {
    /// 只读这两个常见目录；不递归、不接受任意路径、不启动任何应用。
    static var defaultRoots: [URL] {
        var roots = [URL(fileURLWithPath: "/Applications", isDirectory: true)]
        let homeApplications = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        if homeApplications.standardizedFileURL.path != roots[0].standardizedFileURL.path { roots.append(homeApplications) }
        return roots
    }

    static func scan(roots: [URL] = defaultRoots, limit: Int = 200,
                     isCancelled: () -> Bool = { false }) -> GameCandidateScan {
        var result = GameCandidateScan()
        guard limit > 0 else { result.truncated = true; return result }
        let fileManager = FileManager.default
        let ownBundle = Bundle.main.bundleIdentifier
        var seenPaths = Set<String>(), seenBundles = Set<String>()

        rootsLoop: for root in roots {
            if isCancelled() { result.cancelled = true; break }
            let entries: [URL]
            do {
                entries = try fileManager.contentsOfDirectory(
                    at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey], options: [])
            } catch CocoaError.fileReadNoSuchFile {
                continue // 目录不存在（常见于 ~/Applications）：静默跳过
            } catch {
                result.unreadable.append(root) // 权限失败等：交给 UI 提示，不吞掉
                continue
            }
            let sorted = entries.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            for entry in sorted {
                if isCancelled() { result.cancelled = true; break rootsLoop }
                if result.candidates.count >= limit { result.truncated = true; break rootsLoop }
                let filename = entry.lastPathComponent
                guard !filename.hasPrefix("."), entry.pathExtension.lowercased() == "app" else { continue }
                let values: URLResourceValues
                do {
                    values = try entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                } catch {
                    result.skippedInvalid += 1
                    continue
                }
                // 不跟随符号链接：候选必须是真实目录里的 .app，不把链接目标带进应用列表。
                if values.isSymbolicLink == true {
                    result.skippedSymlinks += 1
                    continue
                }
                guard values.isDirectory == true else { result.skippedInvalid += 1; continue }
                let url = entry.resolvingSymlinksInPath().standardizedFileURL
                guard seenPaths.insert(url.path).inserted else { continue }
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, !id.isEmpty,
                      bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
                      let exe = bundle.executableURL?.resolvingSymlinksInPath(),
                      exe.path.hasPrefix(url.path + "/Contents/MacOS/"),
                      fileManager.isExecutableFile(atPath: exe.path) else {
                    result.skippedInvalid += 1
                    continue
                }
                if id == ownBundle || id == "com.mactheater.cinema" { result.skippedInvalid += 1; continue }
                // 同一 Bundle ID 在多个根目录出现时只留第一个（根顺序 /Applications 优先）。
                guard seenBundles.insert(id).inserted else { continue }
                let rawName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmed.isEmpty ? url.deletingPathExtension().lastPathComponent : trimmed
                result.candidates.append(GameCandidate(url: url, name: name, bundleID: id))
            }
        }
        result.candidates.sort {
            let ordered = $0.name.localizedStandardCompare($1.name)
            if ordered == .orderedSame { return $0.url.path < $1.url.path }
            return ordered == .orderedAscending
        }
        return result
    }

    /// 权限失败时的用户提示（不泄露其它目录内容）。
    static func permissionHint(unreadable: [URL]) -> String? {
        guard !unreadable.isEmpty else { return nil }
        return "有 \(unreadable.count) 个应用目录无法读取，请检查文件夹访问权限（系统设置 → 隐私与安全性 → 文件与文件夹）。仍可用「添加游戏」手动选择应用。"
    }
}
