// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserCacheMaintenance.swift · 责任: WebKit HTTP 磁盘缓存一致性维护（异常退出兜底清理、干净退出标记、站内自愈）

import AppKit
import CoreKit
import Foundation

/// WebKit HTTP 磁盘缓存的一致性维护。
///
/// - 1005 根因：雀魂在影院浏览器里残留的 HTTP 磁盘缓存会让游戏引擎不启动。1004.1 的排查发现
///   在“卡住的缓存副本”里，`Build/chs_t-WebGL-release-4.0.51(51).framework.js.gz` 这条记录的
///   元数据写的是 gzip（`Content-Encoding: gzip`、`Content-Length: 98066`），实际 blob 却是
///   已解压的 JavaScript（485785 字节，开头 `\nvar uni…`）。重新下载后 blob 恢复成 98066 字节的
///   gzip，游戏即可进入。说明损坏只在“缓存写入被中断”时产生：响应头与 body 落盘不一致。
/// - 因此本类只做“中断触发”的维护，不扫描缓存内容做启发式判断（不同资源合法地会存已解码
///   body，扫描会误删正常缓存并拖慢每次启动）：
///   1. 进程内第一次创建网页引擎前检查干净退出标记：标记存在 = 上次干净退出，消费标记后本次
///      会话重新从“未确认干净”开始；标记不存在 = 上次异常退出/崩溃/被杀，同步清空 WebKit
///      NetworkCache（HTTP 磁盘缓存）。
///   2. 浏览中途关闭页面/退出浏览器（`WKWebEngine.tearDown` 时仍在加载）、网页进程崩溃、
///      主框架导航失败、显式停止加载时，标记本次会话“缓存可能不完整”：立即清当前网站的
///      HTTP 缓存，并让下次启动整体清理兜底。
///   3. 只有确认没有上述事件的会话，退出时才写干净退出标记。
///
/// - Note: 只清 `NetworkCache`（HTTP 磁盘缓存）。Cookie/localStorage/IndexedDB/Service Worker
///   在 `~/Library/WebKit/<应用身份>/WebsiteData`，本类永不触碰；日志只记数量与字节数，不记网址。
///   同步清理失败只记录、不抛出，缓存维护不能影响浏览器启动。
@MainActor
final class BrowserCacheMaintenance: NSObject {
    /// 一次 HTTP 磁盘缓存清理的统计；只用于日志与自检，不含网址或文件名。
    struct PurgeSummary: Equatable {
        /// 统计到的普通文件数（清理前）。
        var files = 0
        /// 统计到的字节数（清理前）。
        var bytes = 0
        /// 清理后目录仍然存在或删除过程出错；只记录，不抛出。
        var failed = false

        static let none = PurgeSummary()
    }

    /// 干净退出标记文件名；与 `web-links.json` / `recents.json` 同在 Application Support 的 browser 目录。
    static let cleanShutdownMarkerName = "cache-clean-shutdown"

    /// 进程内共享实例：生产代码直接 `WKWebEngine()` 时使用。
    static let shared = BrowserCacheMaintenance()

    /// 干净退出标记路径：`~/Library/Application Support/MacTheater/browser/cache-clean-shutdown`。
    let markerURL: URL
    /// 本进程需要维护的 WebKit HTTP 磁盘缓存目录；只有 NetworkCache，绝不含 WebsiteData。
    let networkCacheDirectories: [URL]

    private let fileManager: FileManager
    private let purgeDirectory: (URL) -> PurgeSummary
    private var didPrepare = false
    private var sessionDirty = false
    private var didWriteCleanMarker = false
    private var didInstallTerminationObserver = false
    private var loadingProbe: (@MainActor () -> Bool)?

    /// 生产初始化：从当前进程身份推导 WebKit 缓存目录；标记与 web-links.json 同目录。
    override init() {
        let appSupport = MTConfigPath.fileURL.deletingLastPathComponent()
        markerURL = appSupport
            .appendingPathComponent("browser", isDirectory: true)
            .appendingPathComponent(Self.cleanShutdownMarkerName, isDirectory: false)
        networkCacheDirectories = Self.defaultNetworkCacheDirectories()
        fileManager = .default
        purgeDirectory = { Self.purgeNetworkCacheDirectory($0, fileManager: .default) }
        super.init()
    }

    /// 测试/隔离构建注入：只操作调用方给的临时目录，不触碰真实 `~/Library` 缓存。
    ///
    /// - Parameters:
    ///   - markerURL: 干净退出标记文件路径。
    ///   - networkCacheDirectories: 假的 NetworkCache 目录列表。
    ///   - fileManager: 文件系统入口。
    ///   - purgeDirectory: 自定义清理闭包；默认用真实文件系统删除传入目录。
    init(markerURL: URL, networkCacheDirectories: [URL],
         fileManager: FileManager = .default,
         purgeDirectory: ((URL) -> PurgeSummary)? = nil) {
        self.markerURL = markerURL
        self.networkCacheDirectories = networkCacheDirectories
        self.fileManager = fileManager
        self.purgeDirectory = purgeDirectory ?? { Self.purgeNetworkCacheDirectory($0, fileManager: fileManager) }
        super.init()
    }

    // MARK: - 路径推导

    /// 推导当前进程的 WebKit HTTP 磁盘缓存目录。
    ///
    /// - Parameters:
    ///   - homeDirectory: 用户主目录；默认当前用户主目录。
    ///   - bundleIdentifier: 应用 bundle identifier；`.app` 内运行时 WebKit 用它命名缓存目录。
    ///   - processName: 进程名；裸二进制运行（安装版历史上的 `MacTheater`）时 WebKit 用它命名。
    /// - Returns: `.../Library/Caches/<身份>/WebKit/NetworkCache` 列表（按身份去重）。
    /// - Throws: 无。
    /// - Note: 只返回 NetworkCache 路径，绝不返回 `~/Library/WebKit/<身份>/WebsiteData`
    ///   （Cookie/localStorage/IndexedDB/Service Worker 所在目录）。
    nonisolated static func defaultNetworkCacheDirectories(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        processName: String = ProcessInfo.processInfo.processName) -> [URL] {
        var identities: [String] = []
        func add(_ value: String?) {
            guard let value else { return }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != ".", trimmed != "..",
                  !identities.contains(trimmed) else { return }
            identities.append(trimmed)
        }
        // 开发包只清自己的 bundle identifier 缓存。进程名仍是 `MacTheater`，若照旧加入会误清
        // 正式安装版（裸二进制）的 `~/Library/Caches/MacTheater/WebKit/NetworkCache`。
        let development = Self.isDevelopmentBundle(bundleIdentifier)
        // WebKit 优先用 bundle identifier；裸二进制没有 identifier 时用进程名。安装版历史上是
        // 单独拷出的 `MacTheater` 可执行文件（进程名 MacTheater），打包后是
        // `com.mactheater.cinema`；正式通道两种身份都维护，迁移前后的坏缓存都能兜底清掉。
        add(bundleIdentifier)
        if !development { add(processName) }
        let caches = homeDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        return identities.map {
            caches.appendingPathComponent($0, isDirectory: true)
                .appendingPathComponent("WebKit", isDirectory: true)
                .appendingPathComponent("NetworkCache", isDirectory: true)
        }
    }

    /// M08 不依赖 MTApp；按宿主 bundle 或开发元数据识别开发包，正式/测试身份保持原逻辑。
    nonisolated static func isDevelopmentBundle(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier == "com.mactheater.cinema.development"
            || (bundleIdentifier == Bundle.main.bundleIdentifier && Bundle.main.infoDictionary?["MTDevelopmentRevision"] != nil)
    }

    // MARK: - 进程生命周期

    /// 进程内第一次创建网页引擎时调用；必须在创建 `WKWebView` 之前。
    ///
    /// - Returns: 本次启动执行的 NetworkCache 清理统计；标记存在时为空（不清理）。
    /// - Throws: 无。
    /// - Note: 标记存在 = 上次干净退出：删除标记、本次会话不清理；标记不存在 = 上次异常退出/
    ///   崩溃/被杀：同步清理 NetworkCache 并记日志。再次调用无副作用。
    @discardableResult
    func prepareForFirstEngine() -> PurgeSummary {
        guard !didPrepare else { return .none }
        didPrepare = true
        installTerminationObserver()
        if fileManager.fileExists(atPath: markerURL.path) {
            // 上次干净退出。消费标记后本次会话又处于“未确认干净”状态，正常退出时重新写入。
            try? fileManager.removeItem(at: markerURL)
            MTLog.info("browser.cache.startup.markerConsumed", [:])
            return .none
        }
        let summary = purgeAllNetworkCache(reason: "uncleanShutdown")
        return summary
    }

    /// “缓存可能不完整”事件的严重程度。
    enum IncompleteSeverity: String, Sendable {
        /// 预期中的加载中断（用户中途导航/刷新/关页面、主框架网络失败）：
        /// 立即清当前站点 HTTP 缓存即可覆盖，不需要下次启动整盘清理。
        case siteOnly
        /// 真正的异常终止（WebContent 进程崩溃、带加载中退出）：无法保证站点清理完成，
        /// 会话标脏，下次启动整体清 NetworkCache 兜底。
        case unclean
    }

    /// 记录一次“HTTP 缓存可能不完整”的事件。
    ///
    /// - Parameters:
    ///   - reason: 事件类别（固定枚举文案，不含网址）；日志里只出现这个类别。
    ///   - severity: 严重程度；只有 `.unclean` 会标脏会话并阻止干净退出标记。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 1005.7 起区分严重程度：普通加载中断只清当前站点（快、不牺牲其它网站缓存）；
    ///   只有异常终止才让下次启动整体清空 NetworkCache。调用方始终应立即清当前站点的
    ///   HTTP 缓存（由 `WKWebEngine` 完成）。
    func markCacheMayBeIncomplete(reason: String, severity: IncompleteSeverity = .unclean) {
        guard severity == .unclean else {
            MTLog.info("browser.cache.siteIncomplete", ["reason": reason])
            return
        }
        guard !sessionDirty else {
            MTLog.debug("browser.cache.sessionDirty.repeated", ["reason": reason])
            return
        }
        sessionDirty = true
        // 启动时通常已消费标记；保险起见再删一次，保证下次启动一定走整体清理。
        try? fileManager.removeItem(at: markerURL)
        MTLog.warn("browser.cache.sessionDirty", ["reason": reason, "severity": severity.rawValue])
    }

    /// 本次会话是否发生过“缓存可能不完整”的事件。
    var isSessionDirty: Bool { sessionDirty }

    /// 干净退出标记当前是否存在（自检/测试用）。
    var hasCleanShutdownMarker: Bool { fileManager.fileExists(atPath: markerURL.path) }

    /// 注册“当前网页是否仍在加载”的探针；应用退出时仍在加载也视为缓存可能不完整。
    ///
    /// - Parameter probe: 由 `WKWebEngine` 注入；引擎释放后闭包内部弱引用会返回 `false`。
    func setLoadingProbe(_ probe: (@MainActor () -> Bool)?) {
        loadingProbe = probe
    }

    /// 应用正常退出入口；测试可直接调用。
    ///
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 退出时网页仍在加载同样算中断：先标脏再跳过干净标记。只有本次会话没有发生
    ///   “缓存可能不完整”的事件时才写干净退出标记。
    func handleWillTerminate() {
        if loadingProbe?() == true {
            markCacheMayBeIncomplete(reason: "terminateWhileLoading")
        }
        guard !sessionDirty else {
            MTLog.warn("browser.cache.cleanMarker.skipped", ["reason": "dirtySession"])
            return
        }
        writeCleanShutdownMarker()
    }

    private func installTerminationObserver() {
        guard !didInstallTerminationObserver else { return }
        didInstallTerminationObserver = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationWillTerminate(_:)),
            name: NSApplication.willTerminateNotification, object: nil)
    }

    @objc private func applicationWillTerminate(_ notification: Notification) {
        handleWillTerminate()
    }

    private func writeCleanShutdownMarker() {
        guard !didWriteCleanMarker else { return }
        do {
            try fileManager.createDirectory(at: markerURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            // 只写时间戳，不含网址、标题或任何页面内容。
            let stamp = ISO8601DateFormatter().string(from: Date())
            try Data("clean shutdown \(stamp)\n".utf8).write(to: markerURL, options: .atomic)
            didWriteCleanMarker = true
            MTLog.info("browser.cache.cleanMarker.written", [:])
        } catch {
            MTLog.warn("browser.cache.cleanMarker.writeFailed", ["reason": "io"])
        }
    }

    // MARK: - 清理

    /// 清空所有候选 NetworkCache 目录。
    ///
    /// - Parameter reason: 触发原因（固定文案，不含网址）。
    /// - Returns: 汇总统计。
    /// - Throws: 无。
    /// - Note: 只清 HTTP 磁盘缓存；日志只有数量/字节/失败标记。
    @discardableResult
    func purgeAllNetworkCache(reason: String) -> PurgeSummary {
        var total = PurgeSummary.none
        for directory in networkCacheDirectories {
            let summary = purgeDirectory(directory)
            total.files += summary.files
            total.bytes += summary.bytes
            total.failed = total.failed || summary.failed
        }
        MTLog.info("browser.cache.networkCache.purged", [
            "reason": reason,
            "files": "\(total.files)",
            "bytes": "\(total.bytes)",
            "failed": total.failed ? "1" : "0",
        ])
        return total
    }

    /// 删除一个 WebKit NetworkCache 目录，返回删除前的文件数与字节数。
    ///
    /// - Parameters:
    ///   - directory: 必须是 `.../WebKit/NetworkCache`；调用方负责不要传 WebsiteData。
    ///   - fileManager: 文件系统入口。
    /// - Returns: 统计结果；清理失败时为 `failed = true`，不抛出。
    /// - Throws: 无。
    /// - Note: 整体删除目录（WebKit 下次启动自动重建）；删除失败时退化为逐条删除，尽量
    ///   不留下“响应头与 body 不一致”的坏条目。只读/被占用等失败必须静默兜底。
    nonisolated static func purgeNetworkCacheDirectory(
        _ directory: URL, fileManager: FileManager = .default) -> PurgeSummary {
        var summary = PurgeSummary.none
        let path = directory.path
        guard fileManager.fileExists(atPath: path) else { return summary }
        // 先统计；日志只报数量与大小，不记录任何文件名或网址。
        if let enumerator = fileManager.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [], errorHandler: { _, _ in false }) {
            while let file = enumerator.nextObject() as? URL {
                let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                summary.files += 1
                summary.bytes += values?.fileSize ?? 0
            }
        }
        do {
            try fileManager.removeItem(at: directory)
        } catch {
            // 有条目被占用/权限不足：退化为逐个删除，再把空目录删掉；仍失败只标 failed。
            if let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil) {
                var entries: [URL] = []
                while let entry = enumerator.nextObject() as? URL { entries.append(entry) }
                for entry in entries.reversed() { try? fileManager.removeItem(at: entry) }
            }
            try? fileManager.removeItem(at: directory)
            if fileManager.fileExists(atPath: path) { summary.failed = true }
        }
        return summary
    }
}
