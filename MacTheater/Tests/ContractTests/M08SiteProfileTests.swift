// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 1005.7 专属网站优化档案 + web 插件预留接口 + 加载看门狗隔离测试。
// 共享包 Package.swift 冻结，本文件由 Tests/ContractTests/M08IsolatedCheck.sh 建立的临时包运行。

#if M08_ISOLATED_TESTS
import AppKit
import ContractKit
import CoreKit
import Foundation
import Testing

@testable import M08Browser

// MARK: - 夹具

private final class SiteFakeConfig: ConfigClient, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func value<T: Decodable & Sendable>(_ key: String, as: T.Type) throws -> T {
        guard let data = lock.withLock({ values[key] }) else {
            throw MTError(code: .configKeyMissing, message: "配置键不存在", detail: key)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func value<T: Decodable & Sendable>(_ key: String, default def: T) -> T {
        (try? value(key, as: T.self)) ?? def
    }

    func set<T: Encodable & Sendable>(_ key: String, _ value: T) async throws {
        let data = try JSONEncoder().encode(value)
        lock.withLock { values[key] = data }
    }

    func observe(_ prefix: String) -> AsyncStream<ConfigChange> { AsyncStream { $0.finish() } }

    func has(_ key: String) -> Bool { lock.withLock { values[key] != nil } }
}

@MainActor
private final class SiteFakeEngine: MTBrowserEngine {
    var eventHandler: (@MainActor (MTBrowserEngineEvent) -> Void)?
    let view = NSView()
    var currentURL: URL?
    var currentTitle = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var zoomFactor: CGFloat = 1

    private(set) var loadedURLs: [URL] = []
    private(set) var loadedHTML: [String] = []
    private(set) var reloadCount = 0
    private(set) var reloadIgnoringCount = 0
    private(set) var recoveredURLs: [URL] = []
    private(set) var stopLoadingCount = 0
    private(set) var appliedZooms: [CGFloat] = []
    private(set) var scripts: [String] = []
    private(set) var evaluated: [String] = []

    func load(_ url: URL) {
        loadedURLs.append(url)
        currentURL = url
        isLoading = true
        emit(.started(url))
    }

    func loadHTML(_ html: String, baseURL: URL?) {
        loadedHTML.append(html)
        currentURL = URL(string: "about:blank")
        isLoading = true
        emit(.started(currentURL))
    }

    func reload() { reloadCount += 1 }
    func reloadIgnoringCache() { reloadIgnoringCount += 1 }
    func recoverLoad(_ url: URL) { recoveredURLs.append(url) }
    func goBack() {}
    func goForward() {}
    func typeText(_ text: String) async -> Bool { true }
    func focusForKeyboard() {}
    func stopLoading() { stopLoadingCount += 1; isLoading = false }
    func applyZoom(_ factor: CGFloat) { zoomFactor = factor; appliedZooms.append(factor) }
    func evaluate(_ script: String) async throws -> String? {
        evaluated.append(script)
        return nil
    }
    func callAsync(_ body: String) async throws -> String? { nil }
    func addUserScript(_ source: String, atDocumentStart: Bool) { scripts.append(source) }
    func addUserScriptToAllFrames(_ source: String, atDocumentStart: Bool) { scripts.append(source) }
    func removeAllUserScripts() { scripts.removeAll() }
    func addMessageHandler(_ name: String, handler: @escaping @MainActor (String) -> Void) {}
    func removeMessageHandler(_ name: String) {}
    func tearDown() { eventHandler = nil }

    func emit(_ event: MTBrowserEngineEvent) { eventHandler?(event) }
    func finish(title: String = "页面") {
        currentTitle = title
        isLoading = false
        emit(.finished(url: currentURL, title: title))
    }
}

@MainActor
private final class SiteFakePlugin: MTBrowserPlugin {
    let manifest: MTBrowserPluginManifest
    var activated = false
    var deactivated = false
    var profileZoom: Int?

    init(id: String = "test.plugin", capabilities: [MTBrowserPluginCapability] = [.siteStyles, .siteScripts, .siteProfile],
         zoom: Int? = 130) {
        manifest = MTBrowserPluginManifest(
            id: id, name: "测试插件", version: "1.0.0", capabilities: capabilities,
            sitePatterns: [MTBrowserSitePattern(hosts: ["example.com"])], summary: nil)
        profileZoom = zoom
    }

    func activate(context: MTBrowserPluginContext) throws {
        activated = true
        if manifest.capabilities.contains(.siteStyles) {
            try context.addStyle("html{--test-plugin-style:1}")
        }
        if manifest.capabilities.contains(.siteScripts) {
            try context.addScript("window.__testPlugin = 1;")
        }
        if manifest.capabilities.contains(.siteProfile), let zoom = profileZoom {
            try context.registerSiteProfile(MTBrowserSiteProfile(
                id: "profile", name: "插件档案",
                patterns: [MTBrowserSitePattern(hosts: ["example.com"])],
                actions: MTBrowserSiteActions(zoomPercent: zoom)))
        }
    }

    func deactivate() { deactivated = true }
}

@MainActor
private final class SiteBadPlugin: MTBrowserPlugin {
    let manifest = MTBrowserPluginManifest(
        id: "test.bad", name: "越权插件", version: "1",
        capabilities: [.siteProfile], sitePatterns: [])
    func activate(context: MTBrowserPluginContext) throws {
        try context.addStyle("body{display:none}")
    }
    func deactivate() {}
}

@MainActor
private func makeSiteController(config: SiteFakeConfig = SiteFakeConfig(),
                                settings: MTBrowserSettings = MTBrowserSettings())
    -> (controller: BrowserController, engine: SiteFakeEngine, config: SiteFakeConfig) {
    let engine = SiteFakeEngine()
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".test-artifacts", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let controller = BrowserController(engine: engine, config: config,
                                       recentsURL: root.appendingPathComponent("recents.json"),
                                       settings: settings, initialURL: nil,
                                       webLinks: CinemaWebLinks(fileURL: nil))
    return (controller, engine, config)
}

private let siteURL = URL(string: "https://www.example.com/video/1")!

@MainActor
private func waitUntil(_ predicate: @MainActor () -> Bool, timeout: Duration = .seconds(5)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return predicate()
}

// MARK: - 匹配规则

@Test func sitePatternMatchesHostsAndPaths() {
    let pattern = MTBrowserSitePattern(hosts: ["bilibili.com", "maj-soul.com"])
    #expect(pattern.matches(URL(string: "https://www.bilibili.com/video/1")!))
    #expect(pattern.matches(URL(string: "https://bilibili.com/")!))
    #expect(pattern.matches(URL(string: "https://game.maj-soul.com/1/")!))
    #expect(!pattern.matches(URL(string: "https://evilbilibili.com/")!))
    #expect(!pattern.matches(URL(string: "https://example.com/")!))
    let scoped = MTBrowserSitePattern(hosts: ["example.com"], pathPrefix: "/video")
    #expect(scoped.matches(URL(string: "https://example.com/video/1")!))
    #expect(!scoped.matches(URL(string: "https://example.com/shop/1")!))
    #expect(!MTBrowserSitePattern(hosts: ["  "]).isValid)
}

@Test func siteProfileValidationRejectsBadInput() {
    #expect(MTBrowserSiteProfile(id: "", name: "x", patterns: [MTBrowserSitePattern(hosts: ["a.com"])],
                                 actions: MTBrowserSiteActions()).validationError() != nil)
    #expect(MTBrowserSiteProfile(id: "ok", name: "x", patterns: [],
                                 actions: MTBrowserSiteActions()).validationError() != nil)
    #expect(MTBrowserSiteProfile(id: "ok", name: "x", patterns: [MTBrowserSitePattern(hosts: ["a.com"])],
                                 actions: MTBrowserSiteActions(zoomPercent: 501)).validationError() != nil)
    #expect(MTBrowserSiteProfile(id: "ok", name: "x", patterns: [MTBrowserSitePattern(hosts: ["a.com"])],
                                 actions: MTBrowserSiteActions(zoomPercent: 500)).validationError() == nil)
    #expect(MTBrowserSiteProfile(id: "ok", name: "x", patterns: [MTBrowserSitePattern(hosts: ["a.com"])],
                                 actions: MTBrowserSiteActions(zoomPercent: 120)).validationError() == nil)
    // 注入体积上限
    let huge = String(repeating: "a", count: 300 * 1024)
    #expect(MTBrowserSiteProfile(id: "ok", name: "x", patterns: [MTBrowserSitePattern(hosts: ["a.com"])],
                                 actions: MTBrowserSiteActions(injectJS: huge)).validationError() != nil)
}

@Test @MainActor func builtInProfilesCoverInterviewSites() {
    let ids = BrowserSiteProfileStore.builtInProfiles.map(\.id)
    #expect(ids.contains("builtin.bilibili"))
    #expect(ids.contains("builtin.majsoul"))
    let majsoul = BrowserSiteProfileStore.builtInProfiles.first { $0.id == "builtin.majsoul" }
    #expect(majsoul?.actions.focusNavigation == false)
}

// MARK: - 站点档案应用

@Test(.timeLimit(.minutes(1))) @MainActor func controllerAppliesAndDisablesSiteProfile() async throws {
    let (controller, engine, config) = makeSiteController()
    defer { controller.shutdown() }
    try await controller.setSiteProfile(MTBrowserSiteProfile(
        id: "test.fixture", name: "测试站点",
        patterns: [MTBrowserSitePattern(hosts: ["example.com"])],
        actions: MTBrowserSiteActions(zoomPercent: 150, focusNavigation: false,
                                      injectCSS: "html{--test:1}", injectJS: "window.__x=1;",
                                      hideSelectors: ["#ad"])))
    let stored: [MTBrowserSiteProfile] = config.value("m08.browser.siteProfiles", default: [])
    #expect(stored.contains { $0.id == "test.fixture" })
    #expect(controller.siteProfiles.contains { $0.id == "test.fixture" })
    #expect(engine.scripts.contains { $0.contains("mt-site-optimization") && $0.contains("example.com") })

    try await controller.open(siteURL)
    #expect(await waitUntil { engine.appliedZooms.last == 1.5 })
    #expect(controller.activeSiteProfile?.id == "test.fixture")
    #expect(engine.evaluated.contains { $0.contains("mt-site-optimization") })

    try await controller.setSiteProfileEnabled(id: "test.fixture", enabled: false)
    await controller.applySiteOptimization()
    #expect(await waitUntil { engine.appliedZooms.last == 1.0 })
    #expect(controller.activeSiteProfile == nil)

    try await controller.removeSiteProfile(id: "test.fixture")
    #expect(!controller.siteProfiles.contains { $0.id == "test.fixture" })
}

// MARK: - 插件接口

@Test(.timeLimit(.minutes(1))) @MainActor func pluginRegistryEnforcesCapabilities() async throws {
    let (controller, engine, config) = makeSiteController()
    defer { controller.shutdown() }
    let plugin = SiteFakePlugin()
    try controller.plugins.register(plugin)
    #expect(plugin.activated)
    #expect(controller.plugins.isEnabled(id: "test.plugin"))
    let scripts = engine.scripts.joined(separator: "\n")
    #expect(scripts.contains("--test-plugin-style"))
    #expect(scripts.contains("__testPlugin"))

    // 插件站点档案生效（130% 缩放）。
    try await controller.open(siteURL)
    #expect(await waitUntil { engine.appliedZooms.last == 1.3 })
    #expect(controller.activeSiteProfile?.id == "test.plugin.profile")

    // 禁用：贡献撤销并持久化。
    try await controller.plugins.setEnabled(false, id: "test.plugin")
    await controller.applySiteOptimization()
    let after = engine.scripts.joined(separator: "\n")
    #expect(!after.contains("--test-plugin-style"))
    let disabled: [String] = config.value("m08.browser.plugins.disabled", default: [])
    #expect(disabled.contains("test.plugin"))
    controller.plugins.unregister(id: "test.plugin")
    #expect(plugin.deactivated)
    #expect(!controller.plugins.statuses.contains { $0.manifest.id == "test.plugin" })
}

@Test @MainActor func pluginCapabilityViolationAndInvalidManifestRejected() throws {
    let (controller, _, _) = makeSiteController()
    defer { controller.shutdown() }
    #expect(throws: (any Error).self) {
        try controller.plugins.register(SiteBadPlugin())
    }
    #expect(!controller.plugins.statuses.contains { $0.manifest.id == "test.bad" })
    let invalid = SiteFakePlugin(id: "INVALID.CASE")
    #expect(throws: (any Error).self) {
        try controller.plugins.register(invalid)
    }
}

// MARK: - 加载看门狗（P0-2 回归：只恢复一次，不无限重载）

@Test(.timeLimit(.minutes(1))) @MainActor func stallWatchdogRecoversOnceThenFails() async throws {
    var settings = MTBrowserSettings()
    settings.slowLoadSeconds = 0.3
    settings.stallRecoverySeconds = 1.0
    let (controller, engine, _) = makeSiteController(settings: settings)
    defer { controller.shutdown() }
    try await controller.open(siteURL)
    // Slow loading is observable without covering the page; retry precedes any failure banner.
    #expect(await waitUntil({ controller.telemetry.slowLoads > 0 }, timeout: .seconds(3)))
    #expect(controller.presentation().notice == nil)
    #expect(await waitUntil({ engine.recoveredURLs.count == 1 }, timeout: .seconds(4)))
    #expect(engine.stopLoadingCount >= 1)
    // 第二次仍不完成：给出明确失败，且不再继续恢复。
    #expect(await waitUntil({ controller.presentation().notice?.kind == .navigationFailed }, timeout: .seconds(5)))
    try await Task.sleep(for: .milliseconds(800))
    #expect(engine.recoveredURLs.count == 1)
    #expect(controller.telemetry.stalled >= 2)
    #expect(controller.currentState().lastError?.code == MTErrorCode.timeout.rawValue)
    #expect(controller.presentation().notice?.kind == .navigationFailed)
}

@Test(.timeLimit(.minutes(1))) @MainActor func committedNavigationAndPolicyCancellationNeverTriggerStallRecovery() async throws {
    var settings = MTBrowserSettings()
    settings.slowLoadSeconds = 0.1
    settings.stallRecoverySeconds = 0.15
    let (controller, engine, _) = makeSiteController(settings: settings)
    defer { controller.shutdown() }
    try await controller.open(siteURL)
    engine.emit(.committed(siteURL)) // subresource never finishes
    try await Task.sleep(for: .milliseconds(850))
    #expect(controller.presentation().hasCommitted)
    #expect(controller.presentation().notice == nil)
    #expect(engine.recoveredURLs.isEmpty)
    #expect(engine.stopLoadingCount == 0)

    try await controller.open(siteURL)
    engine.emit(.navigationCancelled) // e.g. non-displayable main-frame download
    engine.isLoading = false
    engine.emit(.loadingChanged(false, canGoBack: false))
    try await Task.sleep(for: .milliseconds(1700))
    #expect(controller.currentState().lastError == nil)
    #expect(controller.presentation().notice == nil)
    #expect(engine.recoveredURLs.isEmpty)
    #expect(engine.stopLoadingCount == 0)
}

// MARK: - 脚本构造

@Test func siteScriptBuildersUseJsonParseAndEscapeSeparators() {
    let script = BrowserScripts.siteOptimization([
        BrowserScripts.SiteRule(patterns: [MTBrowserSitePattern(hosts: ["example.com"])],
                                css: "html{color:red}", js: "window.__a=1;", hideSelectors: ["#ad"]),
    ])
    #expect(script.contains("JSON.parse("))
    #expect(script.contains("example.com"))
    #expect(script.contains("mt-site-optimization"))
    let now = BrowserScripts.applySiteOptimizationNow(css: "a{}", js: "", hideSelectors: [])
    #expect(now.contains("mt-site-optimization"))
    let escaped = BrowserScripts.jsString("a\u{2028}b\u{2029}c")
    #expect(escaped.contains("\\u2028"))
    #expect(escaped.contains("\\u2029"))
}

// MARK: - 自检/遥测

@Test(.timeLimit(.minutes(1))) @MainActor func diagnosticsReportSiteProfilesAndPlugins() async throws {
    let (controller, _, _) = makeSiteController()
    defer { controller.shutdown() }
    let status = await controller.diagnostics()
    let names = status.checks.map(\.name)
    #expect(names.contains("browser.siteProfiles"))
    #expect(names.contains("browser.plugins"))
    #expect(status.metrics["siteProfiles"] != nil)
    let profile = MTBrowserSiteProfile(
        id: "test.metrics", name: "指标", patterns: [MTBrowserSitePattern(hosts: ["example.com"])],
        actions: MTBrowserSiteActions(zoomPercent: 120))
    try await controller.setSiteProfile(profile)
    try await controller.open(siteURL)
    #expect(controller.telemetry.siteProfileApplies >= 1)
}
#endif
