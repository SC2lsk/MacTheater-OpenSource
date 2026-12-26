// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: MediaMapCenter.swift · 责任: 媒体地图刷新编排（首次授权/撤销、进入补刷、
// 7 天周更、防抖与并发合并；NAS + 已授权本地目录共用同一存储与扫描入口）。
import Combine
import CoreKit
import Foundation

public struct MediaMapCollectProgress: Equatable, Sendable {
    public var running: Bool
    public var fraction: Double
    public var message: String
    public var entries: Int
    public var finished: Bool
    public var truncated: Bool
    public var fileBytes: Int

    public init(running: Bool = false, fraction: Double = 0, message: String = "",
                entries: Int = 0, finished: Bool = false, truncated: Bool = false, fileBytes: Int = 0) {
        self.running = running; self.fraction = fraction; self.message = message
        self.entries = entries; self.finished = finished; self.truncated = truncated; self.fileBytes = fileBytes
    }

    public static let idle = MediaMapCollectProgress()
}

@MainActor public final class MediaMapCenter: ObservableObject {
    /// 生产共享实例：CinemaNASHome / CinemaLocalFileAccess 在 init 时注入各自的只读来源。
    public static let shared = MediaMapCenter()

    public let store: MediaMapStore
    /// NAS 当前主机（未登录/未连接返回 nil）。只读。
    public var nasHost: (@MainActor () -> String?)?
    /// 返回某个 share（nil = 所有已知 share）当前已授权的扫描根；nil = NAS 不可用（保留旧地图）。
    public var nasRoots: (@MainActor (String?) async -> [MediaMapScanRoot]?)?
    /// 扫描某个根之前切到对应共享挂载；失败则跳过该根。文件页打开时应返回 false。
    public var nasPrepareRoot: (@MainActor (MediaMapScanRoot) async -> Bool)?
    /// 一轮 NAS 扫描结束后切回用户原来的共享。
    public var nasScanDidFinish: (@MainActor () async -> Void)?
    /// 当前已授权本地目录（nil = 本地文件能力未接线；[] = 没有授权）。
    public var localGrants: (@MainActor () -> [String]?)?
    /// 本地授权判定（M04 规范化/符号链接语义），扫描时对解析后的真实路径再核一次。
    public var localCanRead: (@Sendable (String) -> Bool)?
    /// 测试/宿主日志注入；默认写 MTLog.info。
    public var log: (@MainActor (String, [String: String]) -> Void)?
    /// NAS 文件页打开期间为 true：禁止扫描去切换共享挂载，避免浏览中途掉线。
    public private(set) var nasFilePageOpen = false
    /// 管理页进度条：收集中持续更新，结束时 `finished == true` 且文案含「加载完毕」。
    @Published public private(set) var collectProgress = MediaMapCollectProgress.idle
    private var deferredNASKeys: Set<String> = []
    private var progressSessions = 0
    private var lastSavedEntries = 0
    private var lastSavedTruncated = false
    private var nasDeferredThisScan = false
    private var progressTicker: Task<Void, Never>?

    private var scheduler = MediaMapRefreshScheduler()
    private var debounceTasks: [String: Task<Void, Never>] = [:]
    private var runningTasks: [String: Task<Void, Never>] = [:]
    nonisolated(unsafe) private var weeklyTask: Task<Void, Never>?
    private var weeklyToken = UUID()

    public init(store: MediaMapStore = MediaMapStore()) { self.store = store }
    deinit { weeklyTask?.cancel() }

    // MARK: - 触发器

    /// 登录/重新登录成功：重启 7 天周期 Task；缺失/过期/主机变化，或 NAS 已连接但地图没有 NAS 条目时立刻补刷。
    public func nasConnectionDidChange() {
        ensureFreshOnEntry()
        startWeeklyMaintenance()
    }

    /// 授权/撤销成功后异步刷新该 share（600ms 防抖；同 share 并发合并为一次尾随重跑）。
    public func nasGrantsDidChange(share: String) {
        schedule(key: "nas:" + share, delay: .milliseconds(600))
    }

    /// 本地目录授权/撤销后异步刷新本地条目（保留 NAS 条目）。
    public func localGrantsDidChange() {
        schedule(key: "local", delay: .milliseconds(350))
    }

    /// 文件页打开/关闭时由会话调用。打开期间推迟会切换 NAS 挂载的扫描；关闭后补跑。
    public func setNASFilePageOpen(_ open: Bool) {
        nasFilePageOpen = open
        guard !open, !deferredNASKeys.isEmpty else { return }
        let keys = deferredNASKeys
        deferredNASKeys.removeAll()
        for key in keys.sorted() { schedule(key: key, delay: .milliseconds(150)) }
    }

    /// 应用启动 / 首次进入本地文件 / makeServerPage 等安全时机：过期或缺地图时补刷全量。
    public func ensureFreshOnEntry() {
        let map = store.load()
        // 启动时 NAS 未连接会先写出一张只有本地条目的图（host 为空）；登录后 host 变化要立刻补刷，
        // 不能等 7 天——否则“旧已有授权但还没有 NAS 条目”的地图会一直缺 NAS 文件。
        var hostMismatch = false
        if let currentHost = nasHost?() { hostMismatch = currentHost != (map?.host ?? "") }
        // 地图未过期且主机未变时，若 NAS 已连接但条目为 0，仍要补扫：登录后授权尚未恢复、
        // 或上次全量刷新时 grants 为空，都会写出一张只有本地文件的“新鲜”地图。
        let nasMissing = nasHost?() != nil && (map?.count(.nas) ?? 0) == 0
        if MediaMapRefreshPolicy.needsRefresh(generatedAt: map?.generatedAt, now: Date()) || hostMismatch || nasMissing {
            schedule(key: "all", delay: .milliseconds(150))
        }
    }

    public func stopWeeklyMaintenance() {
        weeklyToken = UUID(); weeklyTask?.cancel(); weeklyTask = nil
    }

    /// 睡到下一次到期时间（generatedAt + 7 天）；到期刷新后再排下一次。失败保留旧地图，
    /// 15 分钟后重试（不把失败时间写进 generatedAt）。
    public func startWeeklyMaintenance() {
        stopWeeklyMaintenance()
        let token = UUID(); weeklyToken = token
        weeklyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.weeklyToken == token {
                let map = self.store.load()
                let now = Date()
                if MediaMapRefreshPolicy.needsRefresh(generatedAt: map?.generatedAt, now: now) {
                    self.logEvent("nas.mediaMap.weekly.refresh", ["reason": map == nil ? "missing" : "expired"])
                    await self.refreshNow(key: "all")
                    let after = self.store.load()
                    if MediaMapRefreshPolicy.needsRefresh(generatedAt: after?.generatedAt, now: Date()) {
                        self.logEvent("nas.mediaMap.weekly.retry", [:])
                        do { try await Task.sleep(for: .seconds(900)) } catch { return }
                        continue
                    }
                }
                guard let fresh = self.store.load() else {
                    do { try await Task.sleep(for: .seconds(900)) } catch { return }
                    continue
                }
                let due = MediaMapRefreshPolicy.nextRefreshDate(generatedAt: fresh.generatedAt)
                let delay = max(1, due.timeIntervalSinceNow + 1)
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    // MARK: - 调度

    /// 等待一次指定 key 的刷新（测试/手动刷新）；若已有同 key 扫描，合并为一次尾随重跑并等待。
    public func refreshNow(key: String = "all") async {
        debounceTasks[key]?.cancel(); debounceTasks[key] = nil
        if let running = runningTasks[key] {
            _ = scheduler.request(key)
            await running.value
            return
        }
        pump(key)
        await runningTasks[key]?.value
    }

    /// 管理页「收集地图」：立刻全量重扫，进度条走到加载完毕。
    public func collectManually() async {
        await refreshNow(key: "all")
    }

    /// 管理页打开时刷新当前地图占用；大图只读文件大小，避免一进页面就解码整张地图。
    public func refreshIdleStatus() {
        guard !collectProgress.running else { return }
        let bytes = store.fileByteCount()
        var entries = lastSavedEntries
        var truncated = lastSavedTruncated
        if bytes > 0, bytes <= 64 * 1024 * 1024, let map = store.load() {
            entries = map.entries.count
            truncated = map.truncated
            lastSavedEntries = entries
            lastSavedTruncated = truncated
        }
        collectProgress = MediaMapCollectProgress(
            running: false,
            fraction: bytes > 0 ? 1 : 0,
            message: bytes > 0 ? (collectProgress.finished ? collectProgress.message : "当前地图已就绪") : "还没有地图，点「收集地图」开始。",
            entries: entries, finished: bytes > 0, truncated: truncated, fileBytes: bytes)
    }

    private func schedule(key: String, delay: Duration) {
        debounceTasks[key]?.cancel()
        debounceTasks[key] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self.debounceTasks[key] = nil
            self.pump(key)
        }
    }

    private func pump(_ key: String) {
        guard scheduler.request(key) == .start else { return }
        runningTasks[key] = Task { @MainActor [weak self] in
            guard let self else { return }
            while true {
                await self.scanOnce(key)
                if !self.scheduler.finish(key) { break }
            }
            self.runningTasks[key] = nil
        }
    }

    // MARK: - 扫描入口（同一入口：share 刷新 / 本地刷新 / 全量周更）

    private func scanOnce(_ key: String) async {
        beginScanProgress(message: "正在收集地图…")
        defer { endScanProgress() }
        nasDeferredThisScan = false
        let now = Date()
        let started = now
        let limits = MediaMapScanLimits.default
        let existing = store.load()
        let host = nasHost?() ?? existing?.host ?? ""
        if key == "local" {
            guard let grants = localGrants?() else { logEvent("nas.mediaMap.local.unavailable", [:]); return }
            publishProgress(fraction: 0.12, message: "正在扫描本地目录…", entries: 0)
            let scan = await scanLocal(grants, limits: limits)
            let base = existing ?? MediaMap(host: host, generatedAt: now, truncated: false, entries: [])
            let updated = base.replacingLocal(entries: scan.entries, truncated: scan.truncated, at: now, host: host)
            publishProgress(fraction: 0.92, message: "正在写入地图…", entries: updated.entries.count)
            save(updated, event: "nas.mediaMap.local.refreshed",
                 fields: ["entries": "\(scan.entries.count)", "truncated": "\(scan.truncated)",
                          "reasons": scan.truncationReasons.joined(separator: ",")])
            return
        }
        if key == "all" {
            var entries: [MediaMap.Entry] = []
            var truncated = false
            var succeeded = false
            var reasons: [String] = []
            if let grants = localGrants?() {
                publishProgress(fraction: 0.1, message: "正在扫描本地目录…", entries: 0)
                let scan = await scanLocal(grants, limits: limits)
                entries += scan.entries; truncated = truncated || scan.truncated; succeeded = true
                reasons += scan.truncationReasons
                publishProgress(fraction: 0.35, message: "本地目录已收录 \(scan.entries.count) 个文件",
                                entries: entries.count)
            } else if let existing {
                entries += existing.entries.filter { $0.source == .local }
            }
            let remaining = limits.remaining(usedFiles: entries.count,
                                             usedBytes: MediaMap.estimatedBytes(for: entries),
                                             elapsed: Date().timeIntervalSince(started))
            if nasFilePageOpen {
                let latestNAS = (store.load() ?? existing)?.entries.filter { $0.source == .nas } ?? []
                entries += latestNAS
                deferredNASKeys.insert("all")
                nasDeferredThisScan = true
                logEvent("nas.mediaMap.nas.deferred", ["reason": "filePage"])
                succeeded = true
            } else if let hostNow = nasHost?(), let roots = await nasRoots?(nil) {
                if nasFilePageOpen {
                    let latestNAS = (store.load() ?? existing)?.entries.filter { $0.source == .nas } ?? []
                    entries += latestNAS
                    deferredNASKeys.insert("all")
                    nasDeferredThisScan = true
                    logEvent("nas.mediaMap.nas.deferred", ["reason": "filePage"])
                } else if roots.isEmpty {
                    // 已连接但当前会话没有目录授权：保留最新 NAS 条目，避免把成功空图写进去。
                    // 用 store 再读一次，避免扫描期间 share 刷新刚写入的 NAS 被这次全量覆盖。
                    // 用户明确撤销某一 share 时走 nas:share 刷新，不走这条保留路径。
                    let latestNAS = (store.load() ?? existing)?.entries.filter { $0.source == .nas } ?? []
                    entries += latestNAS
                    logEvent("nas.mediaMap.nas.emptyGrants", ["kept": "\(latestNAS.count)"])
                } else {
                    publishProgress(fraction: 0.4, message: "正在扫描 NAS…", entries: entries.count)
                    let scan = await scanNAS(roots, limits: remaining)
                    if nasFilePageOpen {
                        // 扫描中途打开文件页：丢掉半截结果，保留旧 NAS，关闭后再扫。
                        let latestNAS = (store.load() ?? existing)?.entries.filter { $0.source == .nas } ?? []
                        entries += latestNAS
                        deferredNASKeys.insert("all")
                        nasDeferredThisScan = true
                        logEvent("nas.mediaMap.nas.deferred", ["reason": "filePage"])
                    } else {
                        entries += scan.entries; truncated = truncated || scan.truncated
                        reasons += scan.truncationReasons
                    }
                }
                succeeded = true
                _ = hostNow
            } else {
                let latestNAS = (store.load() ?? existing)?.entries.filter { $0.source == .nas } ?? []
                entries += latestNAS
                if nasFilePageOpen {
                    deferredNASKeys.insert("all")
                    nasDeferredThisScan = true
                    logEvent("nas.mediaMap.nas.deferred", ["reason": "filePage"])
                    succeeded = true
                }
            }
            guard succeeded else { logEvent("nas.mediaMap.refresh.failed", ["key": key]); return }
            publishProgress(fraction: 0.94, message: "正在写入地图…", entries: entries.count)
            let updated = MediaMap(host: host, generatedAt: now, truncated: truncated, entries: MediaMap.sorted(entries))
            save(updated, event: "nas.mediaMap.refreshed",
                 fields: ["entries": "\(entries.count)", "truncated": "\(truncated)",
                          "reasons": Array(Set(reasons)).sorted().joined(separator: ",")])
            return
        }
        if key.hasPrefix("nas:") {
            let share = String(key.dropFirst(4))
            if nasFilePageOpen {
                deferredNASKeys.insert(key)
                nasDeferredThisScan = true
                logEvent("nas.mediaMap.nas.deferred", ["share": share, "reason": "filePage"])
                return
            }
            guard let hostNow = nasHost?(), let roots = await nasRoots?(share) else {
                if nasFilePageOpen {
                    deferredNASKeys.insert(key)
                    nasDeferredThisScan = true
                    logEvent("nas.mediaMap.nas.deferred", ["share": share, "reason": "filePage"])
                    return
                }
                logEvent("nas.mediaMap.nas.unavailable", ["share": share]); return
            }
            if nasFilePageOpen {
                deferredNASKeys.insert(key)
                nasDeferredThisScan = true
                logEvent("nas.mediaMap.nas.deferred", ["share": share, "reason": "filePage"])
                return
            }
            publishProgress(fraction: 0.2, message: "正在扫描 NAS · \(share)…", entries: existing?.entries.count ?? 0)
            let scan = await scanNAS(roots, limits: limits)
            if nasFilePageOpen {
                deferredNASKeys.insert(key)
                nasDeferredThisScan = true
                logEvent("nas.mediaMap.nas.deferred", ["share": share, "reason": "filePage"])
                return
            }
            let base = existing ?? MediaMap(host: hostNow, generatedAt: now, truncated: false, entries: [])
            let updated = base.replacingNAS(share: share, entries: scan.entries, truncated: scan.truncated,
                                            host: hostNow, at: now)
            publishProgress(fraction: 0.94, message: "正在写入地图…", entries: updated.entries.count)
            save(updated, event: "nas.mediaMap.nas.refreshed",
                 fields: ["share": share, "entries": "\(scan.entries.count)", "truncated": "\(scan.truncated)",
                          "reasons": scan.truncationReasons.joined(separator: ",")])
        }
    }

    private func scanLocal(_ grants: [String], limits: MediaMapScanLimits) async -> MediaMapScanResult {
        guard !grants.isEmpty else { return MediaMapScanResult() }
        let canRead = localCanRead ?? { _ in false }
        return await Task.detached(priority: .utility) {
            MediaMapLocalScanner.scan(grants: grants, limits: limits, canRead: canRead)
        }.value
    }

    private func scanNAS(_ roots: [MediaMapScanRoot], limits: MediaMapScanLimits) async -> MediaMapScanResult {
        guard !roots.isEmpty else { return MediaMapScanResult() }
        var result = MediaMapScanResult()
        var remaining = limits
        let started = Date()
        for (index, root) in roots.enumerated() {
            if nasFilePageOpen {
                result.truncated = true
                result.truncationReasons.append("filePage")
                break
            }
            if remaining.maxFiles <= 0 || remaining.maxStorageBytes <= 0 || remaining.maxDuration <= 0 {
                result.truncated = true
                result.truncationReasons.append("limits.zero")
                break
            }
            if let prepare = nasPrepareRoot {
                guard await prepare(root) else {
                    result.truncated = true
                    result.truncationReasons.append("prepare-failed:\(root.share)")
                    if nasFilePageOpen { break }
                    continue
                }
            }
            if nasFilePageOpen {
                result.truncated = true
                result.truncationReasons.append("filePage")
                break
            }
            let base = 0.4 + 0.5 * Double(index) / Double(max(roots.count, 1))
            publishProgress(fraction: base, message: "正在扫描 NAS · \(root.share)…",
                            entries: result.entries.count)
            var one = await MediaMapNASScanner.scan(root: root, limits: remaining)
            // 1.5.1：地图扫描时用户切换 share / 授权，会让正在 browse 的 share 暂时 unmounted，
            // 旧逻辑直接 truncated 并停在 ~30MB（例如日志中的 browse-failed:<share>）。
            // 现在遇到 browse-failed / timeout 就重新 select 该 share（nasPrepareRoot）并重扫该根；
            // 不把重试前的半截条目并入，避免重复。重试 2 次仍失败才保留原因、继续下一根。
            var retries = 0
            while one.truncated, retries < 2, !nasFilePageOpen,
                  one.truncationReasons.contains(where: { $0.hasPrefix("browse-failed") || $0 == "timeout" }) {
                retries += 1
                logEvent("nas.mediaMap.nas.retry", ["share": root.share, "attempt": "\(retries)"])
                if let prepare = nasPrepareRoot { guard await prepare(root) else { break } }
                try? await Task.sleep(for: .milliseconds(500))
                if nasFilePageOpen { break }
                remaining = limits.remaining(usedFiles: result.entries.count,
                                             usedBytes: MediaMap.estimatedBytes(for: result.entries),
                                             elapsed: Date().timeIntervalSince(started))
                publishProgress(fraction: base, message: "正在重试 NAS · \(root.share)…", entries: result.entries.count)
                one = await MediaMapNASScanner.scan(root: root, limits: remaining)
            }
            result.entries += one.entries
            result.truncated = result.truncated || one.truncated
            result.truncationReasons += one.truncationReasons
            result.roots += one.roots
            remaining = limits.remaining(usedFiles: result.entries.count,
                                         usedBytes: MediaMap.estimatedBytes(for: result.entries),
                                         elapsed: Date().timeIntervalSince(started))
        }
        await nasScanDidFinish?()
        result.entries = MediaMap.sorted(result.entries)
        result.truncationReasons = Array(Set(result.truncationReasons)).sorted()
        return result
    }

    private func save(_ map: MediaMap, event: String, fields: [String: String]) {
        do {
            let fitted = map.fitted(toBudget: MediaMapStore.storageBudgetBytes)
            try store.save(fitted)
            lastSavedEntries = fitted.entries.count
            lastSavedTruncated = fitted.truncated
            logEvent(event, fields)
        } catch { logEvent("nas.mediaMap.save.failed", ["error": error.localizedDescription]) }
    }

    private func beginScanProgress(message: String) {
        progressSessions += 1
        collectProgress.running = true
        collectProgress.finished = false
        collectProgress.fraction = max(collectProgress.fraction, 0.02)
        collectProgress.message = message
        collectProgress.fileBytes = store.fileByteCount()
        startProgressTicker()
    }

    private func endScanProgress() {
        progressSessions = max(0, progressSessions - 1)
        guard progressSessions == 0 else { return }
        progressTicker?.cancel(); progressTicker = nil
        let bytes = store.fileByteCount()
        var message = "加载完毕"
        if nasDeferredThisScan {
            message = "加载完毕（NAS 文件页打开中，关闭后会继续扫描 NAS）"
        } else if lastSavedTruncated {
            message = "加载完毕（已达上限，地图已截断）"
        }
        collectProgress = MediaMapCollectProgress(
            running: false, fraction: 1, message: message, entries: lastSavedEntries,
            finished: true, truncated: lastSavedTruncated, fileBytes: bytes)
    }

    private func publishProgress(fraction: Double, message: String, entries: Int) {
        collectProgress.running = true
        collectProgress.finished = false
        collectProgress.fraction = min(0.96, max(collectProgress.fraction, fraction))
        collectProgress.message = message
        collectProgress.entries = entries
    }

    private func startProgressTicker() {
        guard progressTicker == nil else { return }
        progressTicker = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.collectProgress.running {
                if self.collectProgress.fraction < 0.9 {
                    self.collectProgress.fraction = min(0.9, self.collectProgress.fraction + 0.01)
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func logEvent(_ event: String, _ fields: [String: String]) {
        if let log { log(event, fields) } else { MTLog.info(event, fields) }
    }
}
