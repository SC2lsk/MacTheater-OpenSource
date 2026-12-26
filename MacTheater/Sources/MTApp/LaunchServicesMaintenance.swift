// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: LaunchServicesMaintenance.swift · 责任: 新版本首次启动自动清理旧版 LaunchServices 登记

import AppKit
import CoreKit
import Foundation
import M14Ops

/// 1.5.0.31：新版本首次启动时自动清理旧版本在 LaunchServices 里的登记。
///
/// 旧正式版 / 开发快照共用 bundle id；系统里累积的旧副本会让 `urlForApplication`、AppleScript
/// 的 “MacTheater”、授权后“退出并重新打开”解析到旧版本（1.5.0.30 会话实测 AI 的 `osascript`
/// 拉起了 1005.7 快照）。以往每次发版都要人工跑 `lsregister`；这里在**每个新 build 第一次
/// 启动**（以及安装路径变了）时自动做一次，并写 `launchservices-maintenance.json` 记录本次
/// build，之后同 build 启动直接跳过。只清 LaunchServices 登记；不删除版本目录、回退包或用户数据。
enum LaunchServicesMaintenance {
    static let markerName = "launchservices-maintenance.json"

    private struct Marker: Codable, Equatable {
        let build: String
        let path: String
        let cleanedAt: String
        let removed: Int
        let failed: Int
        let remaining: Int
    }

    struct Outcome: Sendable, Equatable {
        let skipped: Bool
        let removed: Int
        let failed: Int
        /// 清理后仍能解析到的旧路径数；-1 表示无法读取 dump，未做判断。
        let remaining: Int
        let registered: Bool
        let build: String
        let passes: Int

        var logFields: [String: String] {
            [
                "skipped": skipped ? "true" : "false",
                "removed": String(removed),
                "failed": String(failed),
                "remaining": String(remaining),
                "registered": registered ? "true" : "false",
                "build": build,
                "passes": String(passes),
            ]
        }
    }

    /// 从 UI 启动入口调用（已取得本进程的 UI presence 之后）。先判断 marker 是否要求清理，
    /// 真正的 `lsregister` 工作在专用后台队列执行，不阻塞管理窗口/首页启动。
    static func scheduleIfNeeded() {
        guard let info = Bundle.main.infoDictionary,
              let build = LaunchServicesCleanup.buildToken(info: info) else { return }
        let appPath = Bundle.main.bundleURL.path
        let support = MTConfigPath.fileURL.deletingLastPathComponent()
        // NSWorkspace 查询在主线程（入口本身是 main actor）做；结果与 marker 一起决定是否跑清理。
        // 同一 build 若解析又坏了（旧副本被重新登记），也会再清一次。
        var resolved: [String: String?] = [:]
        for identifier in LaunchServicesCleanup.targetBundleIDs {
            resolved[identifier] = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)?.path
        }
        let resolutionNeedsCleanup = LaunchServicesCleanup.resolutionsNeedCleanup(
            resolved: resolved,
            currentBundleID: Bundle.main.bundleIdentifier ?? "",
            currentAppPath: appPath)
        DispatchQueue.global(qos: .utility).async {
            let outcome = runIfNeeded(build: build, appPath: appPath, support: support,
                                      force: resolutionNeedsCleanup)
            MTLog.info("launchservices.maintenance", outcome.logFields)
            if !outcome.skipped && (outcome.failed > 0 || !outcome.registered || outcome.remaining != 0) {
                MTLog.warn("launchservices.maintenance.incomplete", outcome.logFields)
            }
        }
        // 1.5.0.33：回到前台时再查一次（静默）。系统索引（siriactionsd/Spotlight）可能在运行期
        // 把旧 1.5.0.1 重新登记，导致系统设置录屏列表的名字又变成旧版本；激活时复检并清掉。
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { _ in
            recheckInBackground(reason: "activation")
        }
    }

    /// 后台静默复检（force：忽略 marker 的“已清理过”判断，dump 一次看是否被系统重新登记）。
    /// 只有真的清掉了旧记录/失败时才记日志，避免每次激活都刷屏。
    static func recheckInBackground(reason: String) {
        guard let info = Bundle.main.infoDictionary,
              let build = LaunchServicesCleanup.buildToken(info: info) else { return }
        let appPath = Bundle.main.bundleURL.path
        let support = MTConfigPath.fileURL.deletingLastPathComponent()
        DispatchQueue.global(qos: .utility).async {
            let outcome = runIfNeeded(build: build, appPath: appPath, support: support, force: true)
            if outcome.removed > 0 || outcome.failed > 0 || outcome.remaining != 0 || !outcome.registered {
                MTLog.info("launchservices.maintenance", outcome.logFields.merging(["reason": reason]) { _, new in new })
            }
        }
    }

    /// 1.5.0.33：同步清一次并返回结果。用于「打开系统设置」（录屏授权）之前：TCC 会按
    /// `com.mactheater.cinema.development` 解析应用路径/名称（实测 12:05:52 解析到旧 1.5.0.1），
    /// 所以调用 `CGRequestScreenCaptureAccess()` / 打开系统设置之前必须先确保 LS 只指向当前 app。
    /// 有 marker 也强制 dump 检查一次（最多约 1s）；只有真的还有旧记录才 -u。
    @discardableResult
    static func cleanNow(reason: String) -> Outcome {
        guard let info = Bundle.main.infoDictionary,
              let build = LaunchServicesCleanup.buildToken(info: info) else {
            return Outcome(skipped: true, removed: 0, failed: 0, remaining: 0,
                           registered: false, build: "", passes: 0)
        }
        let outcome = runIfNeeded(build: build, appPath: Bundle.main.bundleURL.path,
                                  support: MTConfigPath.fileURL.deletingLastPathComponent(), force: true)
        MTLog.info("launchservices.maintenance", outcome.logFields.merging(["reason": reason]) { _, new in new })
        return outcome
    }

    /// 同步执行（后台队列或验证脚本调用）。
    ///
    /// 顺序：① 先 `lsregister -f` 当前 app——即使清理还没做完，立刻发生的“退出并重新打开”
    /// 也会优先解析到当前版本；② 反复 dump→逐个 `-u`（包含路径已不存在的幽灵记录，且同一路径
    /// 可能有多条记录，需要多轮才清空）；③ 再 `-f` 当前 app；④ 重新 dump 复核并写版本 marker
    /// （仅当全部成功）。
    @discardableResult
    static func runIfNeeded(build: String, appPath: String, support: URL,
                            force: Bool = false) -> Outcome {
        let markerURL = support.appendingPathComponent(markerName)
        let previous = readMarker(markerURL)
        guard force || LaunchServicesCleanup.needsCleanup(
            lastBuild: previous?.build, lastPath: previous?.path,
            currentBuild: build, currentPath: appPath) else {
            return Outcome(skipped: true, removed: 0, failed: 0, remaining: 0, registered: true,
                           build: build, passes: 0)
        }
        // 1.5.0.33：强制重清失败时不能让旧的成功 marker 留下（否则下次启动可能被 skip 掉、不再重试）。
        // 进入门控后先删 marker；只有本次全部成功才重新写。
        try? FileManager.default.removeItem(at: markerURL)

        let firstRegister = runLSRegister(["-f", appPath])
        var removed = 0
        var failed = 0
        var passes = 0
        var lastBlockCount = Int.max
        // 一批旧登记里同一路径可能有多条 LS 记录（1.5.0.31 实测一次 -u 每路径只去掉一层：
        // 第 1 轮 77 条、第 2 轮 7 条、第 3 轮才清完）。所以反复 dump→-u 直到没有旧路径，
        // 最多 6 轮；每轮有进展才继续，防止空转。进度必须按**块数**（不是去重后的路径数）判断，
        // 否则「1 条路径 2 个块」时第一轮会误判无进展并 break。首轮清不完就不写 marker，下次启动重试。
        for _ in 0..<6 {
            let dump = runLSRegister(["-dump"])
            guard dump.code == 0, !dump.output.isEmpty else { failed += 1; break }
            let stale = LaunchServicesCleanup.stalePaths(inDump: dump.output, keeping: appPath)
            if stale.isEmpty { break }
            let blocks = LaunchServicesCleanup.targetBlockCount(inDump: dump.output)
            if blocks >= lastBlockCount { break } // 上一轮没有减少：留待下次启动重试
            passes += 1
            lastBlockCount = blocks
            for path in stale {
                if runLSRegister(["-u", path]).code == 0 { removed += 1 } else { failed += 1 }
            }
        }
        let finalRegister = runLSRegister(["-f", appPath])
        let afterDump = runLSRegister(["-dump"])
        let remaining = afterDump.code == 0
            ? LaunchServicesCleanup.stalePaths(inDump: afterDump.output, keeping: appPath).count
            : -1
        let registered = firstRegister.code == 0 || finalRegister.code == 0
        let outcome = Outcome(skipped: false, removed: removed, failed: failed,
                              remaining: remaining, registered: registered, build: build, passes: passes)
        if failed == 0, remaining == 0, finalRegister.code == 0 {
            writeMarker(Marker(build: build, path: LaunchServicesCleanup.canonicalPath(appPath),
                               cleanedAt: Date().ISO8601Format(), removed: removed,
                               failed: failed, remaining: remaining), to: markerURL, support: support)
        }
        return outcome
    }

    private struct LSResult {
        let code: Int32
        let output: String
    }

    /// 对固定 system `lsregister` 路径执行一次调用。stdout/stderr 合到同一 pipe，先读完再等退出，
    /// 避免 `-dump` 输出超过 pipe 缓冲造成死锁。
    private static func runLSRegister(_ arguments: [String]) -> LSResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: LaunchServicesCleanup.lsregisterPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return LSResult(code: -1, output: "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return LSResult(code: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    private static func readMarker(_ url: URL) -> Marker? {
        guard let data = try? Data(contentsOf: url),
              let marker = try? JSONDecoder().decode(Marker.self, from: data) else { return nil }
        return marker
    }

    private static func writeMarker(_ marker: Marker, to url: URL, support: URL) {
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(marker)
            try data.write(to: url, options: .atomic)
        } catch {
            MTLog.warn("launchservices.marker.writeFailed", ["error": String(describing: type(of: error))])
        }
    }
}
