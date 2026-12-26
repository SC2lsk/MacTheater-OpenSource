// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · HTTP 缓存一致性维护的隔离测试（仅隔离构建开启）。
//
// 覆盖 1005 根因：雀魂在影院里因“下载/写入被中断”留下的 HTTP 缓存坏条目卡死。
// - 1004.1 证据：`Build/chs_t-WebGL-release-4.0.51(51).framework.js.gz` 的元数据声明
//   gzip（Content-Encoding: gzip / Content-Length: 98066），实际 blob 是已解压的 JS
//   （485785 字节、开头 "\nvar uni"）；重新下载成 98066 字节的 gzip 后游戏可进入。
// - 本测试用真实临时目录构造同样的“元数据与 body 不一致”条目，验证中断后的清理路径能把它清掉；
//   不做内容启发式扫描。所有目录都在工程 .test-artifacts 下的临时目录，不触碰真实 ~/Library 缓存。

#if M08_ISOLATED_TESTS
import AppKit
@testable import CoreKit
import Foundation
import Testing

@testable import M08Browser

// MARK: - 夹具

@MainActor
private func makeTempRoot() throws -> URL {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".test-artifacts", isDirectory: true)
        .appendingPathComponent("cache-maintenance-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// 假 WebKit 目录：`Library/Caches/MacTheater/WebKit/NetworkCache`（HTTP 磁盘缓存）
/// + `Library/Caches/MacTheater/WebKit/HSTS`（同目录的其它 WebKit 状态）
/// + `Library/WebKit/MacTheater/WebsiteData`（Cookie/localStorage，绝不能删）。
@MainActor
private func makeFakeWebKitHierarchy(in root: URL) throws -> (cache: URL, hsts: URL, websiteData: URL) {
    let webKitCaches = root.appendingPathComponent("Library/Caches/MacTheater/WebKit", isDirectory: true)
    let networkCache = webKitCaches.appendingPathComponent("NetworkCache", isDirectory: true)
    // 与真实 WebKit NetworkCache 一致的目录形状：Version 17/Records/<记录哈希>/Resource/<资源哈希>[-blob]。
    let record = networkCache.appendingPathComponent(
        "Version 17/Records/4546323A8560981A153EFD9062BC58ED35F02894/Resource", isDirectory: true)
    try FileManager.default.createDirectory(at: record, withIntermediateDirectories: true)

    // 1004.1 查到的坏条目（真实记录 4546323A…/D4DB2FCF…）：元数据声明 gzip，
    // blob 却是已解压的 JS，两者不一致。
    let resourceName = "D4DB2FCFEE3B9081D159FB37E05CA19CC9A6EEA8"
    let metadata = """
    maj-soul.com
    Resource
    https://game.maj-soul.com/1/Build/chs_t-WebGL-release-4.0.51(51).framework.js.gz
    application/x-gzip
    HTTP/2.0
    Content-Type
    application/x-gzip
    Content-Encoding
    gzip
    Content-Length
    98066
    ETag
    "27B0D98BABCDEF0123456789ABCDEF01"
    """
    try Data(metadata.utf8).write(to: record.appendingPathComponent(resourceName))
    var body = Data("\nvar unityInstance = null; // 已解压的 JS，与 gzip 声明不一致\n".utf8)
    body.append(Data(repeating: 0x20, count: 485_785 - body.count))
    try body.write(to: record.appendingPathComponent(resourceName + "-blob"))

    // 一个正常的缓存条目：清理是整目录删除，不依赖内容判断。
    try Data("normal-metadata".utf8).write(to: record.appendingPathComponent("FEDCBA9876543210"))
    try Data("normal-blob".utf8).write(to: record.appendingPathComponent("FEDCBA9876543210-blob"))

    let hsts = webKitCaches.appendingPathComponent("HSTS", isDirectory: true)
    try FileManager.default.createDirectory(at: hsts, withIntermediateDirectories: true)
    try Data("hsts-state".utf8).write(to: hsts.appendingPathComponent("state"))

    let websiteData = root.appendingPathComponent("Library/WebKit/MacTheater/WebsiteData", isDirectory: true)
    try FileManager.default.createDirectory(at: websiteData, withIntermediateDirectories: true)
    try Data("cookie-db".utf8).write(to: websiteData.appendingPathComponent("Cookies.binarycookies"))
    try Data("localstorage".utf8).write(to: websiteData.appendingPathComponent("LocalStorage.db"))
    return (networkCache, hsts, websiteData)
}

@MainActor
private func makeMarkerURL(in root: URL) -> URL {
    root.appendingPathComponent("Application Support/MacTheater/browser/cache-clean-shutdown")
}

@MainActor
private func waitUntil(_ predicate: @MainActor () -> Bool,
                       timeout: Duration = .seconds(15)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(40))
    }
    return predicate()
}

// MARK: - 启动：异常退出兜底清理

@Test(.timeLimit(.minutes(2))) @MainActor func uncleanStartupPurgesNetworkCacheOnly() throws {
    let root = try makeTempRoot()
    let hierarchy = try makeFakeWebKitHierarchy(in: root)
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [hierarchy.cache])
    #expect(!maintenance.hasCleanShutdownMarker)
    let summary = maintenance.prepareForFirstEngine()
    // 坏条目与正常条目都被清掉（整目录），日志上只有数量/字节。
    #expect(summary.files >= 4)
    #expect(summary.bytes >= 485_785)
    #expect(!summary.failed)
    #expect(!FileManager.default.fileExists(atPath: hierarchy.cache.path))
    // HTTP 缓存之外的数据一个都不能动：HSTS 同级目录、Cookie/localStorage/WebsiteData。
    #expect(FileManager.default.fileExists(atPath: hierarchy.hsts.appendingPathComponent("state").path))
    #expect(FileManager.default.fileExists(
        atPath: hierarchy.websiteData.appendingPathComponent("Cookies.binarycookies").path))
    #expect(FileManager.default.fileExists(
        atPath: hierarchy.websiteData.appendingPathComponent("LocalStorage.db").path))
    #expect(!maintenance.hasCleanShutdownMarker)
}

@Test(.timeLimit(.minutes(2))) @MainActor func cleanStartupConsumesMarkerWithoutPurge() throws {
    let root = try makeTempRoot()
    let hierarchy = try makeFakeWebKitHierarchy(in: root)
    let marker = makeMarkerURL(in: root)
    try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data("clean shutdown".utf8).write(to: marker)
    let maintenance = BrowserCacheMaintenance(markerURL: marker,
                                              networkCacheDirectories: [hierarchy.cache])
    #expect(maintenance.hasCleanShutdownMarker)
    let summary = maintenance.prepareForFirstEngine()
    // 上次干净退出：不清理，只消费标记（本次会话重新从“未确认干净”开始）。
    #expect(summary == .none)
    #expect(!maintenance.hasCleanShutdownMarker)
    #expect(FileManager.default.fileExists(atPath: hierarchy.cache.path))
    #expect(FileManager.default.fileExists(
        atPath: hierarchy.cache.appendingPathComponent("Version 17/Records").path))
}

@Test(.timeLimit(.minutes(2))) @MainActor func prepareIsIdempotentWithinProcess() throws {
    let root = try makeTempRoot()
    let cache = root.appendingPathComponent("NetworkCache", isDirectory: true)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [cache])
    let first = maintenance.prepareForFirstEngine()
    #expect(first.files == 0)
    #expect(first.failed == false)
    // 同一进程第二次建引擎（例如关闭网页后重建）不再清理，避免每次切页都拖慢。
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    try Data("later".utf8).write(to: cache.appendingPathComponent("entry"))
    #expect(maintenance.prepareForFirstEngine() == .none)
    #expect(FileManager.default.fileExists(atPath: cache.appendingPathComponent("entry").path))
}

// MARK: - 干净退出标记

@Test(.timeLimit(.minutes(2))) @MainActor func cleanSessionWritesCleanShutdownMarker() throws {
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [])
    _ = maintenance.prepareForFirstEngine()
    #expect(!maintenance.hasCleanShutdownMarker)
    maintenance.handleWillTerminate()
    #expect(maintenance.hasCleanShutdownMarker)
    // 写的是纯时间戳，不含网址；再调用一次不重复写、不抛。
    let text = try String(contentsOf: maintenance.markerURL, encoding: .utf8)
    #expect(text.contains("clean shutdown"))
    maintenance.handleWillTerminate()
}

@Test(.timeLimit(.minutes(2))) @MainActor func dirtySessionSkipsCleanShutdownMarker() throws {
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [])
    _ = maintenance.prepareForFirstEngine()
    maintenance.markCacheMayBeIncomplete(reason: "testLoadedInterrupted")
    #expect(maintenance.isSessionDirty)
    maintenance.handleWillTerminate()
    #expect(!maintenance.hasCleanShutdownMarker)
}

@Test(.timeLimit(.minutes(2))) @MainActor func terminatingWhileLoadingSkipsCleanMarker() throws {
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [])
    _ = maintenance.prepareForFirstEngine()
    maintenance.setLoadingProbe { true }
    maintenance.handleWillTerminate()
    #expect(maintenance.isSessionDirty)
    #expect(!maintenance.hasCleanShutdownMarker)
}

// MARK: - 清理失败

@Test(.timeLimit(.minutes(2))) @MainActor func purgeFailureIsReportedWithoutCrash() throws {
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(
        markerURL: makeMarkerURL(in: root),
        networkCacheDirectories: [root.appendingPathComponent("unused", isDirectory: true)],
        purgeDirectory: { _ in BrowserCacheMaintenance.PurgeSummary(files: 3, bytes: 9, failed: true) })
    let summary = maintenance.prepareForFirstEngine()
    #expect(summary.failed)
    #expect(!maintenance.isSessionDirty)
    // 清理失败不影响干净退出标记：下次启动还会再试。
    maintenance.handleWillTerminate()
    #expect(maintenance.hasCleanShutdownMarker)
}

@Test(.timeLimit(.minutes(2))) @MainActor func readOnlyCacheDirectoryFailsSoftly() throws {
    let root = try makeTempRoot()
    let cache = root.appendingPathComponent("NetworkCache", isDirectory: true)
    try FileManager.default.createDirectory(at: cache.appendingPathComponent("Records"),
                                            withIntermediateDirectories: true)
    try Data("bad".utf8).write(to: cache.appendingPathComponent("Records/entry"))
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cache.path) }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cache.path)
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [cache])
    // 权限不足时不抛、不崩溃；统计仍上报，failed 标记出来供日志观察。
    let summary = maintenance.prepareForFirstEngine()
    #expect(summary.files >= 1)
    #expect(summary.failed)
}

// MARK: - 路径推导

@Test func networkCachePathDerivationNeverIncludesWebsiteData() {
    let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    func path(_ relative: String) -> String {
        home.appendingPathComponent(relative).standardizedFileURL.path
    }
    // 打包版：bundle identifier + 进程名（可执行文件仍叫 MacTheater）两种身份都维护。
    let packaged = BrowserCacheMaintenance.defaultNetworkCacheDirectories(
        homeDirectory: home, bundleIdentifier: "com.mactheater.cinema", processName: "MacTheater")
    #expect(packaged.count == 2)
    #expect(packaged.map(\.standardizedFileURL.path) == [
        path("Library/Caches/com.mactheater.cinema/WebKit/NetworkCache"),
        path("Library/Caches/MacTheater/WebKit/NetworkCache"),
    ])
    for directory in packaged {
        #expect(directory.lastPathComponent == "NetworkCache")
        #expect(directory.path.contains("/Library/Caches/"))
        #expect(!directory.path.contains("WebsiteData"))
        #expect(!directory.path.contains("/Library/WebKit/"))
    }
    // 裸二进制安装版：只有进程名身份（历史上的安装目录名就是 MacTheater）。
    let bare = BrowserCacheMaintenance.defaultNetworkCacheDirectories(
        homeDirectory: home, bundleIdentifier: nil, processName: "MacTheater")
    #expect(bare.map(\.standardizedFileURL.path)
        == [path("Library/Caches/MacTheater/WebKit/NetworkCache")])
    // 测试/探针进程名不同：只指向自己的缓存目录，不会误删安装版的 MacTheater 缓存。
    let testProcess = BrowserCacheMaintenance.defaultNetworkCacheDirectories(
        homeDirectory: home, bundleIdentifier: nil, processName: "M08Checks")
    #expect(testProcess.map(\.standardizedFileURL.path)
        == [path("Library/Caches/M08Checks/WebKit/NetworkCache")])
}

// MARK: - 真实 WKWebView 中断自愈

@Test(.timeLimit(.minutes(2))) @MainActor func tearDownWhileLoadingPurgesSiteCacheWithoutGlobalDirty() async throws {
    _ = NSApplication.shared
    let root = try makeTempRoot()
    let idempotency = root.appendingPathComponent("slow.sqlite")
    let server = HTTPServer(port: 0, idempotencyStore: idempotency)
    server.route(.get, "/slow") { _ in
        try? await Task.sleep(for: .seconds(5))
        return HTTPResponse(status: 200, body: Data("<html><title>慢页面</title></html>".utf8),
                            contentType: "text/html")
    }
    try await server.start()
    do {
        let port = try #require(server.boundPort)
        let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                                  networkCacheDirectories: [])
        var purgedHosts: [String] = []
        let engine = WKWebEngine(cacheMaintenance: maintenance, purgeSiteHTTPCache: { host in
            purgedHosts.append(host)
            return 1
        })
        engine.load(URL(string: "http://127.0.0.1:\(port)/slow")!)
        try #require(await waitUntil { engine.isLoading })
        try await Task.sleep(for: .milliseconds(120))
        // 用户中途关闭页面/退出浏览器：加载中的缓存写入被中断。
        // 1005.7 起这是“预期中断”：只清当前站点 HTTP 缓存，不再把整会话标脏（避免下次启动整盘清缓存）。
        engine.tearDown()
        #expect(!maintenance.isSessionDirty)
        #expect(await waitUntil { purgedHosts == ["127.0.0.1"] })
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

@Test(.timeLimit(.minutes(2))) @MainActor func stopLoadingMidwayPurgesSiteCacheWithoutGlobalDirty() async throws {
    _ = NSApplication.shared
    let root = try makeTempRoot()
    let server = HTTPServer(port: 0, idempotencyStore: root.appendingPathComponent("stop.sqlite"))
    server.route(.get, "/slow") { _ in
        try? await Task.sleep(for: .seconds(5))
        return HTTPResponse(status: 200, body: Data("<html><title>慢页面</title></html>".utf8),
                            contentType: "text/html")
    }
    try await server.start()
    do {
        let port = try #require(server.boundPort)
        let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                                  networkCacheDirectories: [])
        var purgedHosts: [String] = []
        let engine = WKWebEngine(cacheMaintenance: maintenance, purgeSiteHTTPCache: { host in
            purgedHosts.append(host)
            return 1
        })
        engine.load(URL(string: "http://127.0.0.1:\(port)/slow")!)
        try #require(await waitUntil { engine.isLoading })
        engine.stopLoading()
        #expect(!maintenance.isSessionDirty)
        #expect(await waitUntil { purgedHosts == ["127.0.0.1"] })
        engine.tearDown()
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

@Test(.timeLimit(.minutes(2))) @MainActor func cleanTearDownAfterFinishedPageKeepsSessionClean() async throws {
    _ = NSApplication.shared
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [])
    var purgedHosts: [String] = []
    let engine = WKWebEngine(cacheMaintenance: maintenance, purgeSiteHTTPCache: { host in
        purgedHosts.append(host)
        return 1
    })
    var finished = false
    engine.eventHandler = { event in if case .finished = event { finished = true } }
    engine.loadHTML("<!doctype html><title>完成</title><body>ok</body>", baseURL: nil)
    #expect(await waitUntil { finished })
    #expect(!engine.isLoading)
    engine.tearDown()
    // 页面已加载完再关闭：不是中断，不标脏、不误清站点缓存。
    #expect(!maintenance.isSessionDirty)
    #expect(purgedHosts.isEmpty)
}

@Test(.timeLimit(.minutes(2))) @MainActor func navigationFailurePurgesSiteCacheWithoutGlobalDirty() async throws {
    _ = NSApplication.shared
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [])
    var purgedHosts: [String] = []
    let engine = WKWebEngine(cacheMaintenance: maintenance, purgeSiteHTTPCache: { host in
        purgedHosts.append(host)
        return 1
    })
    // 回环端口 1 通常立即拒绝连接：主框架导航失败（非用户取消）→ 只清当前站点。
    engine.load(URL(string: "http://127.0.0.1:1/unreachable")!)
    #expect(await waitUntil { !purgedHosts.isEmpty })
    #expect(purgedHosts == ["127.0.0.1"])
    #expect(!maintenance.isSessionDirty)
    engine.tearDown()
}

@Test @MainActor func siteOnlyIncompleteDoesNotDirtySessionButUncleanDoes() throws {
    let root = try makeTempRoot()
    let maintenance = BrowserCacheMaintenance(markerURL: makeMarkerURL(in: root),
                                              networkCacheDirectories: [])
    maintenance.markCacheMayBeIncomplete(reason: "userInterruptedNavigation", severity: .siteOnly)
    #expect(!maintenance.isSessionDirty)
    maintenance.markCacheMayBeIncomplete(reason: "webContentCrash", severity: .unclean)
    #expect(maintenance.isSessionDirty)
}
#endif
