// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 浏览器隔离契约测试。
// 共享包尚未把 M08Browser 加进 ContractTests 依赖（Package.swift 冻结），因此本文件用
// M08_ISOLATED_TESTS 条件编译；`Tests/ContractTests/M08IsolatedCheck.sh` 会建立临时包并打开该开关。
// Remove this opt-in when M00 adds the direct M08Browser test dependency.

#if M08_ISOLATED_TESTS
import AppKit
import ContractKit
import CoreKit
import Foundation
import Testing

@testable import M08Browser

// MARK: - 夹具

/// 内存配置客户端：记录 M08 写入的键，不做文件 I/O。
final class FakeConfig: ConfigClient, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    init() {}

    func preset<T: Encodable & Sendable>(_ key: String, _ value: T) {
        let data = try? JSONEncoder().encode(value)
        lock.withLock { values[key] = data }
    }

    func recorded<T: Decodable & Sendable>(_ key: String, as: T.Type) -> T? {
        let data = lock.withLock { values[key] }
        guard let data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func value<T: Decodable & Sendable>(_ key: String, as: T.Type) throws -> T {
        guard let data = lock.withLock({ values[key] }) else {
            throw MTError(code: .configKeyMissing, message: "配置键不存在")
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
}

/// 假网页引擎：记录调用，事件由测试显式触发。
@MainActor
final class FakeBrowserEngine: MTBrowserEngine {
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
    private(set) var goBackCount = 0
    private(set) var goForwardCount = 0
    private(set) var typedTexts: [String] = []
    private(set) var focusForKeyboardCount = 0
    private(set) var appliedZooms: [CGFloat] = []
    private(set) var scripts: [(source: String, atStart: Bool)] = []
    private(set) var removedScriptsCount = 0
    private(set) var evaluated: [String] = []
    private(set) var asyncEvaluated: [String] = []
    private(set) var handlers: [String: @MainActor (String) -> Void] = [:]
    private(set) var tornDown = false

    var evaluateResults: [(needle: String, value: String)] = []
    var asyncResults: [(needle: String, value: String)] = []
    var evaluateHook: (@MainActor (String) async -> String?)?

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

    func reload() {
        reloadCount += 1
    }

    func goBack() {
        goBackCount += 1
    }

    func goForward() {
        goForwardCount += 1
    }

    func typeText(_ text: String) async -> Bool {
        typedTexts.append(text)
        return true
    }

    func focusForKeyboard() {
        focusForKeyboardCount += 1
    }

    func stopLoading() {}

    func applyZoom(_ factor: CGFloat) {
        zoomFactor = factor
        appliedZooms.append(factor)
    }

    func evaluate(_ script: String) async throws -> String? {
        evaluated.append(script)
        if let evaluateHook { return await evaluateHook(script) }
        return evaluateResults.first { script.contains($0.needle) }?.value
    }

    func callAsync(_ body: String) async throws -> String? {
        asyncEvaluated.append(body)
        return asyncResults.first { body.contains($0.needle) }?.value
    }

    func addUserScript(_ source: String, atDocumentStart: Bool) {
        scripts.append((source, atDocumentStart))
    }

    func removeAllUserScripts() {
        scripts.removeAll()
        removedScriptsCount += 1
    }

    func addMessageHandler(_ name: String, handler: @escaping @MainActor (String) -> Void) {
        handlers[name] = handler
    }

    func removeMessageHandler(_ name: String) {
        handlers.removeValue(forKey: name)
    }

    func tearDown() {
        tornDown = true
        eventHandler = nil
        handlers.removeAll()
    }

    // 测试辅助
    func emit(_ event: MTBrowserEngineEvent) {
        eventHandler?(event)
    }

    func finishNavigation(title: String, url: URL? = nil) {
        if let url { currentURL = url }
        currentTitle = title
        isLoading = false
        emit(.finished(url: currentURL, title: title))
    }

    func postBridge(_ json: String) {
        handlers[BrowserScripts.bridgeName]?(json)
    }

    func lastEvaluated(containing needle: String) -> String? {
        evaluated.last { $0.contains(needle) }
    }

    func script(containing needle: String) -> String? {
        scripts.last { $0.source.contains(needle) }?.source
    }
}

struct Fixture {
    let engine: FakeBrowserEngine
    let config: FakeConfig
    let controller: BrowserController
    let recentsURL: URL
}

@MainActor
func makeFixture(settings: MTBrowserSettings = MTBrowserSettings()) -> Fixture {
    let engine = FakeBrowserEngine()
    let config = FakeConfig()
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".test-artifacts", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let recentsURL = root.appendingPathComponent("recents.json")
    let controller = BrowserController(engine: engine, config: config, recentsURL: recentsURL,
                                       settings: settings)
    return Fixture(engine: engine, config: config, controller: controller, recentsURL: recentsURL)
}

/// 订阅后消费固定数量的状态值；调用方保证发布数不少于 count，避免等待悬挂。
@MainActor
private func takeStates(_ controller: BrowserController, _ count: Int) async -> [MTBrowserState] {
    var values: [MTBrowserState] = []
    for await value in controller.updates().prefix(count) { values.append(value) }
    return values
}

@MainActor
private func takeEvents(_ controller: BrowserController, _ count: Int) async -> [MTBrowserEvent] {
    var values: [MTBrowserEvent] = []
    for await value in controller.events().prefix(count) { values.append(value) }
    return values
}

/// 轮询等待主线程状态变化；避免固定 sleep 在负载抖动下误报。
@MainActor
private func waitUntil(_ predicate: @MainActor () -> Bool,
                       timeout: Duration = .seconds(5)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return predicate()
}

private let sampleURL = URL(string: "https://example.com/watch/1")!
private let secondURL = URL(string: "https://example.com/watch/2")!

// MARK: - 初始化与导航

@Test(.timeLimit(.minutes(2))) @MainActor func initialHomeLoadsInternalStartPage() {
    let fixture = makeFixture()
    #expect(fixture.engine.loadedHTML.count == 1)
    let html = fixture.engine.loadedHTML.first ?? ""
    #expect(html.contains("mt-search"))
    #expect(html.contains("方向键"))
    #expect(html.contains("R3"))
    #expect(html.contains(BrowserStrings.StartPage.title))
    #expect(fixture.engine.loadedURLs.isEmpty)
    #expect(fixture.controller.currentState().url == nil)
    #expect(fixture.engine.script(containing: "encrypted") != nil)
    #expect(fixture.engine.script(containing: "mt-reading-mode") == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func configuredHomeLoadsURLDirectly() {
    var settings = MTBrowserSettings()
    settings.homeURLString = "https://home.example.com/"
    let fixture = makeFixture(settings: settings)
    #expect(fixture.engine.loadedURLs == [URL(string: "https://home.example.com/")!])
    #expect(fixture.controller.currentState().url == URL(string: "https://home.example.com/")!)
}

@Test(.timeLimit(.minutes(2))) @MainActor func openLoadsURLAndTracksState() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    #expect(fixture.engine.loadedURLs.last == sampleURL)
    let state = fixture.controller.currentState()
    #expect(state.url == sampleURL)
    #expect(state.isLoading)
    #expect(state.lastError == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func openRejectsUnsupportedScheme() async throws {
    let fixture = makeFixture()
    let before = fixture.engine.loadedURLs.count
    try await fixture.controller.open(URL(string: "javascript:alert(1)")!)
    #expect(fixture.engine.loadedURLs.count == before)
    #expect(fixture.controller.currentState().lastError?.code == MTErrorCode.badRequest.rawValue)
    try await fixture.controller.open(URL(fileURLWithPath: "/etc/passwd"))
    #expect(fixture.engine.loadedURLs.count == before)
}

@Test(.timeLimit(.minutes(2))) @MainActor func finishedNavigationUpdatesTitleAndClearsError() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.finishNavigation(title: "示例影片")
    #expect(fixture.controller.currentState().title == "示例影片")
    #expect(fixture.controller.currentState().lastError == nil)
    #expect(fixture.controller.currentState().isLoading == false)
}

@Test(.timeLimit(.minutes(2))) @MainActor func failedNavigationSurfacesError() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.emit(.failed(url: sampleURL, error: MTError(code: .timeout, message: "超时")))
    #expect(fixture.controller.currentState().lastError?.code == MTErrorCode.timeout.rawValue)
    #expect(fixture.controller.currentState().url == sampleURL)
}

@Test(.timeLimit(.minutes(2))) @MainActor func reloadHomeReloadsStartPage() async throws {
    let fixture = makeFixture()
    try await fixture.controller.reload()
    #expect(fixture.engine.loadedHTML.count == 2)
    #expect(fixture.engine.reloadCount == 0)
}

@Test(.timeLimit(.minutes(2))) @MainActor func reloadExistingPageCallsEngine() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.finishNavigation(title: "页")
    try await fixture.controller.reload()
    #expect(fixture.engine.reloadCount == 1)
}

// MARK: - 缩放

@Test(.timeLimit(.minutes(2))) @MainActor func zoomClampsToAllowedRange() async throws {
    let fixture = makeFixture()
    await fixture.controller.zoom(10)
    #expect(fixture.engine.zoomFactor == 0.25)
    await fixture.controller.zoom(999)
    #expect(fixture.engine.zoomFactor == 5)
    await fixture.controller.zoom(150)
    #expect(fixture.engine.zoomFactor == 1.5)
    #expect(fixture.controller.presentation().zoomPercent == 150)
}

@Test @MainActor func controllerZoomStepsReachEveryQuarterScale() async {
    let fixture = makeFixture()
    for expected in [75, 50, 25, 25] {
        #expect(await fixture.controller.handle(.zoomOut) == .zoomed(expected))
    }
    for expected in stride(from: 50, through: 500, by: 25) {
        #expect(await fixture.controller.handle(.zoomIn) == .zoomed(expected))
        #expect(fixture.engine.zoomFactor == CGFloat(expected) / 100)
    }
    #expect(await fixture.controller.handle(.zoomIn) == .zoomed(500))
    await fixture.controller.zoom(119)
    #expect(await fixture.controller.handle(.zoomIn) == .zoomed(125))
    await fixture.controller.zoom(119)
    #expect(await fixture.controller.handle(.zoomOut) == .zoomed(100))
}

@Test(.timeLimit(.minutes(2))) @MainActor func zoomPersistsToConfig() async throws {
    let fixture = makeFixture()
    try await fixture.controller.zoom(130)
    #expect(fixture.config.recorded("m08.browser.zoomPct", as: Int.self) == 130)
}

@Test(.timeLimit(.minutes(2))) @MainActor func initialZoomComesFromConfig() {
    let fixture = makeFixture(settings: MTBrowserSettings.load(from: makePresetConfig(zoom: 150)))
    #expect(fixture.engine.appliedZooms.first == 1.5)
    #expect(fixture.controller.presentation().zoomPercent == 150)
}

@MainActor
private func makePresetConfig(zoom: Int) -> FakeConfig {
    let config = FakeConfig()
    config.preset("m08.browser.zoomPct", zoom)
    return config
}

// MARK: - 返回

@Test(.timeLimit(.minutes(2))) @MainActor func backKeepsVisibleCursorAndGoesBackPage() async throws {
    let fixture = makeFixture()
    fixture.engine.canGoBack = true
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    let before = fixture.controller.presentation().cursor
    let outcome = await fixture.controller.handle(.back)
    #expect(outcome == .wentBackPage)
    #expect(fixture.controller.presentation().cursor == before)
    #expect(fixture.engine.goBackCount == 1)
}

@Test(.timeLimit(.minutes(2))) @MainActor func backGoesBackPageWhenCursorHidden() async throws {
    let fixture = makeFixture()
    fixture.engine.canGoBack = true
    let outcome = await fixture.controller.handle(.back)
    #expect(outcome == .wentBackPage)
    #expect(fixture.engine.goBackCount == 1)
}

@Test(.timeLimit(.minutes(2))) @MainActor func backRequestsExitWithoutHistory() async throws {
    let fixture = makeFixture()
    let stream = fixture.controller.events()
    let outcome = await fixture.controller.handle(.back)
    #expect(outcome == .exitRequested)
    var received: [MTBrowserEvent] = []
    for await event in stream.prefix(1) { received.append(event) }
    #expect(received.count == 1)
    #expect(received.first == .exitRequested)
}

@Test(.timeLimit(.minutes(2))) @MainActor func formerDRMHostLoadsNormallyAndBackDoesNotDismissFakeNotice() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(URL(string: "https://www.netflix.com/title/1")!)
    #expect(fixture.controller.presentation().drmNotice == nil)
    #expect(fixture.engine.loadedURLs.last?.host == "www.netflix.com")
    let next = await fixture.controller.handle(.back)
    #expect(next == .exitRequested)
}

@Test(.timeLimit(.minutes(2))) @MainActor func backExitsVideoFullscreenBeforePageBack() async throws {
    let fixture = makeFixture()
    fixture.engine.canGoBack = true
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen)
    let outcome = await fixture.controller.handle(.back)
    #expect(outcome == .fullscreenExited)
    // 1005.7：退出全屏状态先同步生效，页面 JS 退出放到后台（B 键不被卡住的 WebContent 阻塞）。
    #expect(await waitUntil { fixture.engine.lastEvaluated(containing: "exitFullscreen") != nil })
    #expect(fixture.engine.goBackCount == 0)
    let second = await fixture.controller.handle(.back)
    #expect(second == .wentBackPage)
}

// MARK: - 虚拟光标与点击

@Test(.timeLimit(.minutes(2))) @MainActor func moveShowsCursorAndUsesConfiguredStep() async throws {
    var settings = MTBrowserSettings()
    settings.cursorStepPoints = 40
    let fixture = makeFixture(settings: settings)
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    _ = await fixture.controller.handle(.move(.right))
    _ = await fixture.controller.handle(.move(.down))
    let cursor = fixture.controller.presentation().cursor
    #expect(cursor.isVisible)
    // 1005.7 起首次离散移动与摇杆一致，从视口中心 (400,300) 出现：向右 40 → (440,300)，再向下 40 → (440,340)。
    #expect(cursor.position == CGPoint(x: 440, y: 340))
}

@Test(.timeLimit(.minutes(2))) @MainActor func moveClampsCursorInsideViewport() async throws {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 400, height: 300))
    for _ in 0..<30 { _ = await fixture.controller.handle(.move(.right)) }
    let cursor = fixture.controller.presentation().cursor
    #expect(cursor.position.x == 399.5)
}

@Test(.timeLimit(.minutes(2))) @MainActor func edgeMoveScrollsPage() async throws {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 400, height: 300))
    for _ in 0..<30 { _ = await fixture.controller.handle(.move(.right)) }
    // Edge scroll is deliberately dispatched separately from the cursor update.
    for _ in 0..<50 where fixture.engine.evaluated.isEmpty { await Task.yield() }
    let scroll = fixture.engine.evaluated.last { $0.contains("window.scrollBy") }
    #expect(scroll?.contains("left: 64") == true)
}

@Test func stickVelocityUsesRadialDeadZoneAndNormalizesDiagonals() {
    #expect(MTBrowserGeometry.stickVelocity(x: 0.08, y: 0.08) == .zero)
    #expect(MTBrowserGeometry.stickVelocity(x: .nan, y: 1) == .zero)
    let slow = MTBrowserGeometry.stickVelocity(x: 0.25, y: 0)
    let full = MTBrowserGeometry.stickVelocity(x: 1, y: 0)
    let diagonal = MTBrowserGeometry.stickVelocity(x: 1, y: 1)
    #expect(slow.dx > 0 && slow.dx < full.dx)
    #expect(diagonal.dx > 0 && diagonal.dy < 0)
    #expect(abs(hypot(diagonal.dx, diagonal.dy) - full.dx) < 0.01)
}

@Test @MainActor func fullscreenCursorDisappearsAfterIdle() async throws {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.confirm)
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    // 全屏光标空闲 2.5s 后自动隐藏；轮询等待，避免机器高负载时固定 sleep 余量不足。
    #expect(await waitUntil { !fixture.controller.presentation().cursor.isVisible })
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(await fixture.controller.handle(.back) == .fullscreenExited)
}

@Test @MainActor func keyboardSessionOwnsInputWithoutBrowserSideEffects() async {
    let fixture = makeFixture()
    fixture.controller.textInputActive = { true }
    for action: MTBrowserInputEvent in [.confirm, .back, .move(.right), .scroll(.down), .zoomIn, .toggleReadingMode, .toggleVideoFullscreen] {
        #expect(await fixture.controller.handle(action) == .ignored)
    }
    #expect(!fixture.controller.presentation().cursor.isVisible)
    #expect(fixture.engine.evaluated.isEmpty)
    #expect(fixture.engine.goBackCount == 0)
    fixture.controller.textInputActive = { false }
    fixture.engine.evaluateResults = [(BrowserScripts.controllerClickMarker, "button")]
    #expect(await fixture.controller.handle(.confirm) == .clicked)
}

@Test @MainActor func confirmSettlesCursorBeforeCapturingClickPoint() async {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.move(.right))
    var calls: [String] = []
    var settled = false
    fixture.controller.stickHandler = { x, y in calls.append("stick:\(Int(x)),\(Int(y))") }
    fixture.controller.settleCursor = { settled = true; calls.append("settle") }
    fixture.controller.displayedCursorPoint = {
        calls.append("point")
        return settled ? CGPoint(x: 321, y: 123) : CGPoint(x: 10, y: 20)
    }
    fixture.engine.evaluateResults = [("elementFromPoint", "button")]
    #expect(await fixture.controller.handle(.confirm) == .clicked)
    #expect(calls.prefix(3) == ["stick:0,0", "settle", "point"])
    #expect(fixture.engine.lastEvaluated(containing: "elementFromPoint")?.contains("321, 123, 1);") == true)
}

@Test @MainActor func settleUsesNewestCursorPositionBeforeViewUpdate() {
    let surface = BrowserSurfaceContainer(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    surface.layoutSubtreeIfNeeded()
    var cursor = MTBrowserCursorState(position: CGPoint(x: 100, y: 100), isVisible: true)
    surface.updateCursor(cursor)
    cursor.position = CGPoint(x: 140, y: 100)
    surface.updateCursor(cursor) // starts a discrete animation, possibly with an old presentation layer
    cursor.position = CGPoint(x: 180, y: 100) // latest model, not yet consumed from its async stream
    surface.settleCursor(at: cursor)
    #expect(surface.displayedCursorPoint == cursor.position)
}

@Test @MainActor func confirmCancelsWhenCursorMovesDuringAsyncProbe() async {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.move(.right))
    fixture.engine.evaluateHook = { script in
        if script.contains("fullscreen") {
            _ = await fixture.controller.handle(.move(.right))
            return "other"
        }
        return "button"
    }
    #expect(await fixture.controller.handle(.confirm) == .ignored)
    #expect(!fixture.engine.evaluated.contains { $0.contains(BrowserScripts.controllerClickMarker) })
}

@Test @MainActor func confirmCancelsWhenViewportChangesDuringAsyncProbe() async {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.move(.right))
    fixture.engine.evaluateHook = { script in
        if script.contains("fullscreen") {
            fixture.controller.setViewportSize(CGSize(width: 1000, height: 700))
            return "other"
        }
        return "button"
    }
    #expect(await fixture.controller.handle(.confirm) == .ignored)
    #expect(!fixture.engine.evaluated.contains { $0.contains(BrowserScripts.controllerClickMarker) })
}

@Test @MainActor func confirmCancelsWhenZoomChangesDuringAsyncProbe() async {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.move(.right))
    fixture.engine.evaluateHook = { script in
        if script.contains("fullscreen") {
            await fixture.controller.zoom(150)
            return "other"
        }
        return "button"
    }
    #expect(await fixture.controller.handle(.confirm) == .ignored)
    #expect(!fixture.engine.evaluated.contains { $0.contains(BrowserScripts.controllerClickMarker) })
}

@Test @MainActor func edgeControlsCanBeClickedAtDoubleZoom() async {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 400, height: 300))
    await fixture.controller.zoom(200)
    fixture.controller.debugSetCursor(position: CGPoint(x: 399.5, y: 299.5), visible: true)
    fixture.engine.evaluateResults = [("elementFromPoint", "button")]
    #expect(await fixture.controller.handle(.confirm) == .clicked)
    #expect(fixture.engine.lastEvaluated(containing: BrowserScripts.controllerClickMarker)?.contains("199.75, 149.75, 2);") == true)
}

@Test @MainActor func confirmReportsMissRatherThanClick() async {
    let fixture = makeFixture()
    fixture.engine.evaluateResults = [("elementFromPoint", "miss")]
    #expect(await fixture.controller.handle(.confirm) == .ignored)
}

@Test @MainActor func pageScrollTracksZoomWithoutMovingCursor() async {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 800, height: 500))
    try? await fixture.controller.zoom(200)
    let before = fixture.controller.presentation().cursor
    #expect(await fixture.controller.handle(.scroll(.down)) == .scrolled)
    #expect(fixture.engine.lastEvaluated(containing: "scrollBy")?.contains("top: 200") == true)
    #expect(await fixture.controller.handle(.scroll(.up)) == .scrolled)
    #expect(fixture.engine.lastEvaluated(containing: "scrollBy")?.contains("top: -200") == true)
    #expect(fixture.controller.presentation().cursor == before)
}

@Test @MainActor func confirmUsesVisibleCursorDuringAnimation() async {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.move(.right))
    fixture.controller.displayedCursorPoint = { CGPoint(x: 100, y: 200) }
    fixture.engine.evaluateResults = [("elementFromPoint", "button")]
    #expect(await fixture.controller.handle(.confirm) == .clicked)
    #expect(fixture.engine.lastEvaluated(containing: "elementFromPoint")?.contains("100, 200, 1);") == true)
}

@Test(.timeLimit(.minutes(2))) @MainActor func firstConfirmClicksViewportCenterOnce() async throws {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    fixture.engine.evaluateResults = [(BrowserScripts.controllerClickMarker, "button")]
    let outcome = await fixture.controller.handle(.confirm)
    #expect(outcome == .clicked)
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(fixture.controller.presentation().cursor.position == CGPoint(x: 400, y: 300))
    let clicks = fixture.engine.evaluated.filter { $0.contains(BrowserScripts.controllerClickMarker) }
    #expect(clicks.count == 1)
    #expect(clicks.first?.contains("400, 300, 1);") == true)
}

@Test(.timeLimit(.minutes(2))) @MainActor func confirmClicksAtZoomedCSSPoint() async throws {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    try await fixture.controller.zoom(200)
    for _ in 0..<5 { _ = await fixture.controller.handle(.move(.right)) }
    for _ in 0..<5 { _ = await fixture.controller.handle(.move(.down)) }
    let position = fixture.controller.presentation().cursor.position
    fixture.engine.evaluateResults = [("elementFromPoint", "button")]
    let outcome = await fixture.controller.handle(.confirm)
    #expect(outcome == .clicked)
    let click = fixture.engine.lastEvaluated(containing: "elementFromPoint") ?? ""
    let expected = "\(BrowserScripts.number(position.x / 2)), \(BrowserScripts.number(position.y / 2)), 2);"
    #expect(click.contains("elementFromPoint"))
    #expect(click.contains(expected))
}

@Test(.timeLimit(.minutes(2))) @MainActor func clickScriptFocusesTextInputs() async throws {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.confirm)
    _ = await fixture.controller.handle(.move(.right))
    _ = await fixture.controller.handle(.confirm)
    let click = fixture.engine.lastEvaluated(containing: "elementFromPoint") ?? ""
    #expect(click.contains(".focus()"))
    #expect(click.contains("PointerEvent"))
}

@Test(.timeLimit(.minutes(2))) @MainActor func toggleCursorChangesVisibility() async throws {
    let fixture = makeFixture()
    let first = await fixture.controller.handle(.toggleCursor)
    #expect(first == .cursorShown)
    let second = await fixture.controller.handle(.toggleCursor)
    #expect(second == .cursorHidden)
}

// MARK: - 文本输入与搜索

@Test(.timeLimit(.minutes(2))) @MainActor func insertTextEscapesScriptContent() async throws {
    let fixture = makeFixture()
    let payload = "a\"b</script><script>alert(1)</script>"
    _ = await fixture.controller.handle(.text(payload))
    let script = fixture.engine.lastEvaluated(containing: "activeElement") ?? ""
    #expect(script.contains("input"))
    #expect(!script.contains("</script>"))
    #expect(script.contains("a\\\"b"))
}

@Test(.timeLimit(.minutes(2))) @MainActor func pressEnterDispatchesKeyboardEvent() async throws {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.pressEnter)
    let script = fixture.engine.lastEvaluated(containing: "KeyboardEvent") ?? ""
    #expect(script.contains("KeyboardEvent"))
    #expect(script.contains("Enter"))
}

@Test(.timeLimit(.minutes(2))) @MainActor func searchResolvesChineseQueryThroughTemplate() async throws {
    let fixture = makeFixture()
    let outcome = await fixture.controller.handle(.search("星际穿越"))
    #expect(outcome == .opened(URL(string: "https://www.bing.com/search?q=%E6%98%9F%E9%99%85%E7%A9%BF%E8%B6%8A")!))
    #expect(fixture.engine.loadedURLs.last?.host == "www.bing.com")
}

@Test(.timeLimit(.minutes(2))) @MainActor func searchOpensBareDomainDirectly() async throws {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.search("github.com"))
    #expect(fixture.engine.loadedURLs.last == URL(string: "https://github.com")!)
}

@Test(.timeLimit(.minutes(2))) @MainActor func searchKeepsAbsoluteURL() async throws {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.search("http://example.com/a?b=1"))
    #expect(fixture.engine.loadedURLs.last == URL(string: "http://example.com/a?b=1")!)
}

@Test(.timeLimit(.minutes(2))) @MainActor func emptySearchIsIgnored() async throws {
    let fixture = makeFixture()
    let before = fixture.engine.loadedURLs.count
    let outcome = await fixture.controller.handle(.search("   "))
    #expect(outcome == .ignored)
    #expect(fixture.engine.loadedURLs.count == before)
}

// MARK: - 阅读模式

@Test(.timeLimit(.minutes(2))) @MainActor func readingModeToggleInjectsStyleAndPersists() async throws {
    let fixture = makeFixture()
    let outcome = await fixture.controller.handle(.toggleReadingMode)
    #expect(outcome == .readingMode(true))
    #expect(fixture.controller.presentation().readingMode)
    #expect(fixture.engine.lastEvaluated(containing: "mt-reading-mode") != nil)
    #expect(fixture.config.recorded("m08.browser.readingMode", as: Bool.self) == true)
    #expect(fixture.engine.scripts.contains { $0.source.contains("mt-reading-mode") && !$0.atStart })
}

@Test(.timeLimit(.minutes(2))) @MainActor func readingModeReinstallsDocumentScript() async throws {
    let fixture = makeFixture()
    _ = await fixture.controller.handle(.toggleReadingMode)
    let installed = fixture.engine.scripts.contains { $0.source.contains("mt-reading-mode") }
    #expect(installed)
    try await fixture.controller.open(sampleURL)
    let installedAfterNavigation = fixture.engine.scripts.contains { $0.source.contains("mt-reading-mode") }
    #expect(installedAfterNavigation)
}

// MARK: - 媒体事件不越权弹窗

@Test(.timeLimit(.minutes(2))) @MainActor func knownDRMHostLoadsWithoutBlockingOverlay() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(URL(string: "https://www.netflix.com/browse")!)
    #expect(fixture.controller.presentation().drmNotice == nil)
    #expect(fixture.engine.loadedURLs.last?.host == "www.netflix.com")
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
}

@Test(.timeLimit(.minutes(2))) @MainActor func encryptedBridgeDoesNotBlockPageOrCursor() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.postBridge(#"{"type":"drm","reason":"encrypted-media"}"#)
    #expect(fixture.controller.presentation().drmNotice == nil)
    let outcome = await fixture.controller.handle(.move(.right))
    #expect(outcome == .cursorMoved)
    #expect(fixture.controller.presentation().cursor.isVisible)
}

@Test(.timeLimit(.minutes(2))) @MainActor func mediaNotSupportedErrorDoesNotClaimCopyrightOrBlockPage() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.postBridge(#"{"type":"media-error","code":"NotSupportedError","message":""}"#)
    #expect(fixture.controller.presentation().drmNotice == nil)
    _ = await fixture.controller.handle(.move(.right))
    fixture.engine.evaluateResults = [("elementFromPoint", "button")]
    #expect(await fixture.controller.handle(.confirm) == .clicked)
}

@Test(.timeLimit(.minutes(2))) @MainActor func mediaErrorWithoutDRMHintIgnored() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.postBridge(#"{"type":"media-error","code":"NetworkError"}"#)
    #expect(fixture.controller.presentation().drmNotice == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func fullscreenBridgeUpdatesPresentation() async throws {
    let fixture = makeFixture()
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen)
    fixture.engine.postBridge(#"{"type":"fullscreen","active":false}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen == false)
}

@Test(.timeLimit(.minutes(2))) @MainActor func videoFullscreenObserverReportsOnlyChanges() async throws {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    var seen: [Bool] = []
    fixture.controller.onVideoFullscreenChanged = { seen.append($0) }
    // 设置回调时立即对齐当前值，外壳不必猜测初始状态。
    #expect(seen == [false])
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    var deadline = ContinuousClock.now + .seconds(2)
    while seen.count < 2 && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(seen == [false, true])
    // 同一状态的重复上报不重复通知外壳。
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    fixture.engine.postBridge(#"{"type":"fullscreen","active":false}"#)
    deadline = ContinuousClock.now + .seconds(2)
    while seen.count < 3 && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(seen == [false, true, false])
}

@Test(.timeLimit(.minutes(2))) @MainActor func textFieldFocusBridgeUpdatesPresentation() async throws {
    let fixture = makeFixture()
    fixture.engine.postBridge(#"{"type":"focus","active":true,"tag":"input","inputType":"search","label":"搜索"}"#)
    #expect(fixture.controller.presentation().textFieldFocused)
    #expect(fixture.controller.presentation().textFieldLabel == "搜索")
    fixture.engine.postBridge(#"{"type":"focus","active":false,"tag":"","inputType":"","label":""}"#)
    #expect(fixture.controller.presentation().textFieldFocused == false)
}

@Test(.timeLimit(.minutes(2))) @MainActor func blockedExternalLinkShowsNotice() async throws {
    let fixture = makeFixture()
    fixture.engine.emit(.blockedLink(URL(string: "mailto:someone@example.com")!))
    #expect(fixture.controller.presentation().drmNotice == nil)
    #expect(fixture.controller.presentation().notice?.kind == .pageDialog)
    #expect(fixture.controller.currentState().lastError == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func unknownBridgeMessageIsIgnored() async throws {
    let fixture = makeFixture()
    fixture.engine.postBridge("not-json")
    fixture.engine.postBridge(#"{"type":"unknown"}"#)
    #expect(fixture.controller.presentation().drmNotice == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func webContentProcessTerminationRecoversTwiceThenGivesUp() async throws {
    let fixture = makeFixture()
    fixture.engine.emit(.processTerminated)
    #expect(await waitUntil { fixture.engine.reloadCount == 1 })
    fixture.engine.emit(.processTerminated)
    #expect(await waitUntil { fixture.engine.reloadCount == 2 })
    fixture.engine.emit(.processTerminated)
    try await Task.sleep(for: .milliseconds(600))
    #expect(fixture.engine.reloadCount == 2)
    #expect(fixture.controller.currentState().lastError != nil)
    #expect(fixture.controller.telemetry.processTerminations == 3)
    // 用户主动刷新后恢复计数复位，下一次崩溃仍会自动恢复。
    try await fixture.controller.reload()
    fixture.engine.emit(.processTerminated)
    #expect(await waitUntil { fixture.engine.reloadCount == 3 })
}

// MARK: - 最近访问

@Test(.timeLimit(.minutes(2))) @MainActor func finishedNavigationRecordsRecentVisit() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.finishNavigation(title: "影片一")
    let recents = fixture.controller.recentVisits()
    #expect(recents.count == 1)
    #expect(recents.first?.url == sampleURL.absoluteString)
    #expect(recents.first?.title == "影片一")
}

@Test(.timeLimit(.minutes(2))) @MainActor func recentVisitsDeduplicateAndMoveToFront() async throws {
    let fixture = makeFixture()
    for (url, title) in [(sampleURL, "一"), (secondURL, "二"), (sampleURL, "一再")] {
        try await fixture.controller.open(url)
        fixture.engine.finishNavigation(title: title, url: url)
    }
    let recents = fixture.controller.recentVisits()
    #expect(recents.count == 2)
    #expect(recents.first?.url == sampleURL.absoluteString)
    #expect(recents.first?.title == "一再")
    #expect(recents.last?.url == secondURL.absoluteString)
}

@Test(.timeLimit(.minutes(2))) @MainActor func recentVisitsCapAtFifty() async throws {
    let fixture = makeFixture()
    for index in 0..<55 {
        let url = URL(string: "https://example.com/page/\(index)")!
        try await fixture.controller.open(url)
        fixture.engine.finishNavigation(title: "页 \(index)", url: url)
    }
    let recents = fixture.controller.recentVisits()
    #expect(recents.count == BrowserRecentsStore.limit)
    #expect(recents.first?.url == "https://example.com/page/54")
    #expect(recents.last?.url == "https://example.com/page/5")
}

@Test(.timeLimit(.minutes(2))) @MainActor func recentVisitsPersistAcrossStores() async throws {
    let fixture = makeFixture()
    try await fixture.controller.open(sampleURL)
    fixture.engine.finishNavigation(title: "持久化")
    let store = BrowserRecentsStore(fileURL: fixture.recentsURL)
    #expect(store.visits.count == 1)
    #expect(store.visits.first?.title == "持久化")
}

@Test(.timeLimit(.minutes(2))) @MainActor func corruptRecentsFileFallsBackToEmpty() {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".test-artifacts", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("recents.json")
    try? Data("not json".utf8).write(to: file)
    let store = BrowserRecentsStore(fileURL: file)
    #expect(store.visits.isEmpty)
}

@Test(.timeLimit(.minutes(2))) @MainActor func aboutBlankNotRecorded() async throws {
    let fixture = makeFixture()
    fixture.engine.finishNavigation(title: "内建页", url: URL(string: "about:blank"))
    #expect(fixture.controller.recentVisits().isEmpty)
}

// MARK: - 广播与释放

@Test(.timeLimit(.minutes(2))) @MainActor func updatesStreamReplaysCurrentState() async throws {
    let fixture = makeFixture()
    let states = await takeStates(fixture.controller, 1)
    #expect(states.count == 1)
    #expect(states.first?.url == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func updatesStreamDeliversNavigation() async throws {
    let fixture = makeFixture()
    let stream = fixture.controller.updates()
    try await fixture.controller.open(sampleURL)
    fixture.engine.finishNavigation(title: "状态页")
    var values: [MTBrowserState] = []
    for await value in stream.prefix(4) { values.append(value) }
    #expect(values.count == 4)
    #expect(values.last?.title == "状态页")
}

@Test(.timeLimit(.minutes(2))) @MainActor func multipleSubscribersReceiveSameState() async throws {
    let fixture = makeFixture()
    var first = fixture.controller.updates().makeAsyncIterator()
    var second = fixture.controller.updates().makeAsyncIterator()
    #expect(await first.next()?.url == nil)
    #expect(await second.next()?.url == nil)
    try await fixture.controller.open(sampleURL)
    let firstUpdate = await first.next()
    let secondUpdate = await second.next()
    #expect(firstUpdate?.url == sampleURL)
    #expect(secondUpdate?.url == sampleURL)
}

@Test(.timeLimit(.minutes(2))) @MainActor func shutdownTearsDownEngineAndEndsStreams() async throws {
    let fixture = makeFixture()
    let stream = fixture.controller.updates()
    fixture.controller.shutdown()
    #expect(fixture.engine.tornDown)
    let outcome = await fixture.controller.handle(.move(.right))
    #expect(outcome == .ignored)
    try await fixture.controller.open(sampleURL)
    #expect(fixture.engine.loadedURLs.isEmpty)
    var received = 0
    for await _ in stream { received += 1 }
    #expect(received <= 1)
}

@Test(.timeLimit(.minutes(2))) @MainActor func shutdownIsIdempotent() {
    let fixture = makeFixture()
    fixture.controller.shutdown()
    fixture.controller.shutdown()
    #expect(fixture.engine.tornDown)
}

// MARK: - 设置、几何、自检

@Test(.timeLimit(.minutes(2))) @MainActor func settingsLoadDefensiveDefaults() {
    let empty = MTBrowserSettings.load(from: nil)
    #expect(empty.homeURLString == "about:blank")
    #expect(empty.zoomPercent == 100)
    #expect(empty.cursorStepPoints == 28)
    let config = FakeConfig()
    config.preset("m08.browser.homeUrl", "   ")
    config.preset("m08.browser.zoomPct", 999)
    config.preset("m08.browser.cursorStepPoints", 999)
    let loaded = MTBrowserSettings.load(from: config)
    #expect(loaded.homeURLString == "about:blank")
    #expect(loaded.zoomPercent == 500)
    #expect(loaded.cursorStepPoints == 96)
}

@Test(.timeLimit(.minutes(2))) @MainActor func settingsApplySearchTemplateAndReadingMode() {
    let config = FakeConfig()
    config.preset("m08.browser.searchTemplate", "https://search.example/s?q={query}")
    config.preset("m08.browser.readingMode", true)
    let settings = MTBrowserSettings.load(from: config)
    #expect(settings.searchTemplate == "https://search.example/s?q={query}")
    #expect(settings.readingMode)
    let fixture = makeFixture(settings: settings)
    #expect(fixture.controller.presentation().readingMode)
    #expect(fixture.engine.script(containing: "mt-reading-mode") != nil)
}

@Test(.timeLimit(.minutes(2))) func geometryConvertsViewPointByZoom() {
    #expect(MTBrowserGeometry.cssPoint(viewPoint: CGPoint(x: 300, y: 150), zoomFactor: 1.5)
        == CGPoint(x: 200, y: 100))
    #expect(MTBrowserGeometry.cssPoint(viewPoint: CGPoint(x: -20, y: 0), zoomFactor: 2)
        == CGPoint(x: 0, y: 0))
}

@Test(.timeLimit(.minutes(2))) func geometryClampsCursorInsideBounds() {
    let point = MTBrowserGeometry.clampCursor(CGPoint(x: 900, y: -50), viewport: CGSize(width: 400, height: 300))
    #expect(point == CGPoint(x: 399.5, y: 0.5))
    let small = MTBrowserGeometry.clampCursor(CGPoint(x: 30, y: 40), viewport: CGSize(width: 20, height: 20))
    #expect(small == CGPoint(x: 19.5, y: 19.5))
}

@Test(.timeLimit(.minutes(2))) func drmPolicyMatchesKnownHosts() {
    #expect(BrowserDRMPolicy.knownHost(for: URL(string: "https://www.netflix.com/x")!) != nil)
    #expect(BrowserDRMPolicy.knownHost(for: URL(string: "https://notnetflix.com/")!) == nil)
    #expect(BrowserDRMPolicy.knownHost(for: URL(string: "https://example.com/")!) == nil)
}

@Test(.timeLimit(.minutes(2))) func bridgeParsesOnlyWhitelistedMessages() {
    #expect(MTBrowserBridgeMessage.parse(#"{"type":"fullscreen","active":true}"#) == .fullscreen(active: true))
    #expect(MTBrowserBridgeMessage.parse("garbage") == .unknown)
    #expect(MTBrowserBridgeMessage.parse(#"{"type":"other"}"#) == .unknown)
}

@Test(.timeLimit(.minutes(2))) @MainActor func healthChecksReportEngineAndPage() async throws {
    let fixture = makeFixture()
    fixture.engine.asyncResults = [(needle: "widevine", value: #"{"widevine":false,"playready":false,"fairplay":true}"#)]
    let checks = await fixture.controller.checks()
    #expect(checks.contains { $0.name == "browser.engine" && $0.ok })
    #expect(checks.contains { $0.name == "browser.page" })
    let diagnostics = await fixture.controller.diagnostics()
    #expect(diagnostics.metrics["drmKeySystems"] == 1)
}

@Test(.timeLimit(.minutes(2))) func startPageEscapesRecordedTitles() {
    let visit = MTBrowserVisit(url: "https://example.com/?a=1&b=2",
                               title: "<script>alert(1)</script>")
    let html = BrowserStartPage.html(recents: [visit], searchTemplate: "https://www.bing.com/search?q={query}")
    #expect(!html.contains("<script>alert(1)</script>"))
    #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
    #expect(html.contains("data-url=\"https://example.com/?a=1&amp;b=2\""))
    #expect(html.contains("mt-search"))
}

@Test(.timeLimit(.minutes(2))) func startPageShowsEmptyState() {
    let html = BrowserStartPage.html(recents: [], searchTemplate: "https://www.bing.com/search?q={query}")
    #expect(html.contains(BrowserStrings.StartPage.recentsEmpty))
}

@Test(.timeLimit(.minutes(2))) func navigationErrorMappingIgnoresCancellation() {
    #expect(MTBrowserErrorMapping.navigationError(NSError(domain: NSURLErrorDomain,
                                                          code: NSURLErrorCancelled)) == nil)
    let offline = MTBrowserErrorMapping.navigationError(NSError(domain: NSURLErrorDomain,
                                                               code: NSURLErrorNotConnectedToInternet))
    #expect(offline?.code == MTErrorCode.dependencyUnavailable.rawValue)
}

@Test(.timeLimit(.minutes(2))) func scriptBuildersUseNativeZoomFriendlyCoordinates() {
    let click = BrowserScripts.click(at: CGPoint(x: 12.5, y: 30), zoomFactor: 1.5)
    #expect(click.contains("})(12.50, 30, 1.50);"))
    let scroll = BrowserScripts.scroll(.down, viewport: CGSize(width: 1280, height: 720))
    #expect(scroll.contains("top: 576"))
    #expect(BrowserScripts.exitFullscreen.contains("exitFullscreen"))
    #expect(BrowserScripts.drmProbe.contains("com.widevine.alpha"))
    #expect(BrowserScripts.pageProbe.contains("readyState"))
}

// MARK: - 快捷菜单：前进、当前网页、Unity/画布页面键盘（1005）

@Test(.timeLimit(.minutes(2))) @MainActor func forwardHistoryIsIndependentOfBackExit() async throws {
    let fixture = makeFixture()
    #expect(!fixture.controller.canGoForward)
    fixture.engine.canGoForward = true
    #expect(fixture.controller.canGoForward)
    #expect(fixture.controller.goForwardInHistory())
    #expect(fixture.engine.goForwardCount == 1)
}

@Test(.timeLimit(.minutes(2))) @MainActor func currentPageLinkExposesOnlyHTTPPages() async throws {
    let fixture = makeFixture()
    // 内建起始页没有 http(s) 页面：快捷菜单的网站/收藏项不可用。
    #expect(fixture.controller.currentPageLink == nil)
    try await fixture.controller.open(sampleURL)
    #expect(fixture.controller.currentPageLink?.url == sampleURL)
    #expect(fixture.controller.currentPageLink?.title == "")
}

@Test(.timeLimit(.minutes(2))) @MainActor func summonKeyboardAvailableOnAnyWebPageAndTypesText() async throws {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    // 起始页（内建页）不可用。
    #expect(!fixture.controller.canSummonKeyboard)
    try await fixture.controller.open(sampleURL)
    // 任意 http(s) 网页可用，不要求页面有可编辑 DOM 元素（Unity WebGL 只有画布）。
    #expect(fixture.controller.canSummonKeyboard)
    var summoned = 0
    fixture.controller.onSummonKeyboard = { summoned += 1 }
    await fixture.controller.summonKeyboard()
    // 呼出前把焦点交给网页视图，再交给屏幕键盘呈现器。
    #expect(summoned == 1)
    #expect(fixture.engine.focusForKeyboardCount == 1)
    #expect(await fixture.controller.typeText("a1"))
    #expect(fixture.engine.typedTexts == ["a1"])
    // 视频全屏时不呼出（此时屏幕键盘会挡住视频）。
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen)
    #expect(!fixture.controller.canSummonKeyboard)
    await fixture.controller.summonKeyboard()
    #expect(summoned == 1)
    fixture.engine.postBridge(#"{"type":"fullscreen","active":false}"#)
    #expect(fixture.controller.canSummonKeyboard)
}

@Test(.timeLimit(.minutes(2))) @MainActor func formerDRMHostAllowsKeyboardAndDoesNotBlockInput() async throws {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    try await fixture.controller.open(URL(string: "https://www.netflix.com/title/1")!)
    #expect(fixture.controller.presentation().drmNotice == nil)
    #expect(fixture.controller.canSummonKeyboard)
    var summoned = 0
    fixture.controller.onSummonKeyboard = { summoned += 1 }
    await fixture.controller.summonKeyboard()
    #expect(summoned == 1)
    // 空文本不发给网页。
    #expect(await fixture.controller.typeText("") == false)
    #expect(fixture.engine.typedTexts.isEmpty)
}
#endif
