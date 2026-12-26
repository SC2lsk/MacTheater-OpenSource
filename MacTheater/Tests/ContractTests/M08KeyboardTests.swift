// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · Unity/画布页面屏幕键盘输入的隔离测试（仅隔离构建开启）。
//
// 影院浏览器没有实体键盘可依赖：M13 快捷菜单「呼出键盘」→ CinemaBrowserRoute →
// BrowserController.summonKeyboard() → BrowserView 屏幕键盘取字 → typeText() →
// WKWebEngine 真实按键通道（NSEvent → 页面 keydown/keypress/keyup）。Unity WebGL 的
// `Input.inputString` 依赖 `keypress.charCode`，键盘 API 依赖 `keydown.keyCode`。
// 本文件用真实 WKWebView 验证这条链路，并覆盖 Unity 风格「只有 canvas、没有可编辑 input」
// 的页面；同时提供一个可选的真实雀魂页面探针（需显式设置环境变量，默认不联网）。

#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
@testable import CoreKit
import Foundation
import Testing
@testable import M08Browser

// MARK: - 夹具

@MainActor
private func ensureApplication() {
    _ = NSApplication.shared
}

@MainActor
private func waitUntil(_ predicate: @MainActor () -> Bool,
                       timeout: Duration = .seconds(15)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return predicate()
}

@MainActor
private func waitUntilAsync(_ predicate: @MainActor () async -> Bool,
                            timeout: Duration = .seconds(15)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return await predicate()
}

@MainActor
private func load(_ engine: WKWebEngine, html: String, baseURL: URL? = nil) async -> Bool {
    var finished = false
    engine.eventHandler = { event in
        if case .finished = event { finished = true }
    }
    engine.loadHTML(html, baseURL: baseURL)
    let loaded = await waitUntil { finished }
    engine.eventHandler = nil
    return loaded
}

/// 离屏窗口承载 WKWebView：真实按键事件需要视图在窗口里，first responder 才能转到 WebContent。
@MainActor
private func makeWindowedEngine() -> (engine: WKWebEngine, window: NSWindow) {
    ensureApplication()
    NSApp.setActivationPolicy(.accessory)
    let engine = WKWebEngine()
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 800, height: 600),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    window.orderFrontRegardless()
    window.makeKey()
    NSApp.activate(ignoringOtherApps: true)
    return (engine, window)
}

@MainActor
private func tearDownWindow(_ engine: WKWebEngine, _ window: NSWindow) {
    engine.tearDown()
    window.orderOut(nil)
    window.close()
}

@MainActor
private func evaluate(_ engine: WKWebEngine, _ script: String) async -> String? {
    try? await engine.evaluate(script)
}

/// 读取页面记录的键盘事件（JSON 数组字符串）。
@MainActor
private func keyboardLog(_ engine: WKWebEngine) async -> String {
    await evaluate(engine, "JSON.stringify(window.__mtKeys || [])") ?? "[]"
}

private let keyboardRecorder = """
<script>
window.__mtKeys = [];
(function () {
  function record(type) {
    return function (event) {
      window.__mtKeys.push([type, String(event.key), event.keyCode, event.charCode, event.which].join(":"));
    };
  }
  for (const type of ["keydown", "keypress", "keyup"]) {
    window.addEventListener(type, record(type), true);
  }
})();
</script>
"""

// MARK: - 真实按键通道

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineTypeTextSendsKeydownKeypressKeyup() async throws {
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    try #require(await load(engine, html: "<!doctype html><title>键盘页</title>\(keyboardRecorder)<body>keyboard</body>"))
    #expect(await engine.typeText("a1"))
    #expect(await waitUntilAsync { (await keyboardLog(engine)).contains("keyup:1:") })
    let log = await keyboardLog(engine)
    // keydown 带 DOM keyCode（Unity 的键盘 API 用它），keypress 带 charCode（Input.inputString 用它）。
    #expect(log.contains("keydown:a:65:0:"))
    #expect(log.contains("keypress:a:97:97:"))
    #expect(log.contains("keyup:a:"))
    #expect(log.contains("keydown:1:49:0:"))
    #expect(log.contains("keypress:1:49:49:"))
    // 真实按键通道产生的 keydown/keypress/keyup 正好三组；不额外重复派发页面合成事件。
    let object = try JSONSerialization.jsonObject(with: Data(log.utf8))
    let entries = try #require(object as? [String])
    #expect(entries.count == 6)
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineTypeTextWorksOnCanvasWithoutEditableElement() async throws {
    // Unity WebGL 页面通常只有一个 canvas，没有 input/textarea，不能依赖可编辑 DOM 元素。
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    try #require(await load(engine, html: """
    <!doctype html><title>Unity 风格画布</title>
    \(keyboardRecorder)
    <canvas id="unity-canvas" width="480" height="320" tabindex="0"
            style="position:absolute;left:0;top:0;background:#111"></canvas>
    """))
    #expect(await evaluate(engine,
        "document.getElementById('unity-canvas').focus(); document.activeElement.id") == "unity-canvas")
    #expect(await evaluate(engine, "String(document.querySelectorAll('canvas').length)") == "1")
    #expect(await evaluate(engine, "String(document.querySelectorAll('input,textarea').length)") == "0")
    #expect(await engine.typeText("a1"))
    #expect(await waitUntilAsync { (await keyboardLog(engine)).contains("keyup:1:") })
    let log = await keyboardLog(engine)
    #expect(log.contains("keydown:a:65:0:"))
    #expect(log.contains("keypress:a:97:97:"))
    // 按键送到 canvas 页面（事件从 window 冒泡记录），不需要页面有输入框。
    #expect(await evaluate(engine, "String(document.activeElement.tagName)") == "CANVAS")
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineTypeTextKeepsOriginalFirstResponder() async throws {
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    try #require(await load(engine, html: "<!doctype html><title>焦点</title>\(keyboardRecorder)<body>focus</body>"))
    let source = NSTextField(frame: NSRect(x: 700, y: 500, width: 80, height: 24))
    window.contentView?.addSubview(source)
    _ = window.makeFirstResponder(source)
    let sourceOwnedFocus = window.firstResponder === source
    #expect(await engine.typeText("a"))
    // 输入后把 first responder 还给原视图，不抢外壳焦点。无头测试进程的窗口可能拿不到
    // key window（NSTextField 无法成为 first responder），这时只要求按键仍然送达页面。
    if sourceOwnedFocus { #expect(window.firstResponder === source) }
    #expect(await waitUntilAsync { (await keyboardLog(engine)).contains("keydown:a:") })
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineTypeTextFailsCleanlyWhenNotUsable() async throws {
    ensureApplication()
    // 没有窗口：真实按键通道不可用，返回 false 而不是崩溃。
    let headless = WKWebEngine()
    _ = await load(headless, html: "<!doctype html><title>无窗口</title><body>x</body>")
    #expect(await headless.typeText("a") == false)
    headless.tearDown()
    // 已释放的引擎：返回 false。
    #expect(await headless.typeText("a") == false)
    // 空字符串：返回 false。
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    _ = await load(engine, html: "<!doctype html><title>空输入</title>")
    #expect(await engine.typeText("") == false)
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineTypeTextSupplementsNonASCIICharacters() async throws {
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    try #require(await load(engine, html: "<!doctype html><title>中文</title>\(keyboardRecorder)<body>中文</body>"))
    // 中文无法走 macOS 物理键位，NSEvent 通道之外要补页面内 KeyboardEvent。
    #expect(await engine.typeText("星"))
    #expect(await waitUntilAsync { (await keyboardLog(engine)).contains("keypress:星:") })
    let log = await keyboardLog(engine)
    #expect(log.contains("keypress:星:"))
    #expect(log.contains(":26143:")) // 星 U+661F = 26143；Unity 的 charCode 路径依赖该字段。
}

// MARK: - 缩放坐标回归

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineControllerClicksTrackExpectedElementAtEveryZoom() async throws {
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    try #require(await load(engine, html: """
    <!doctype html><title>缩放点击坐标</title><style>
      html,body{margin:0} button{position:absolute;width:160px;height:80px}
      #a{left:40px;top:40px}#b{left:260px;top:40px}#c{left:40px;top:180px}
    </style><button id="a">A</button><button id="b">B</button><button id="c">C</button>
    <script>
      window.clickLog=[];
      for(const id of ['a','b','c']) document.getElementById(id).addEventListener('click',event=>{
        window.clickLog.push([id,event.clientX,event.clientY,event.isTrusted?'trusted':'synthetic'].join(':'));
      });
    </script>
    """))
    let targets: [(String, CGPoint)] = [("a", CGPoint(x: 120, y: 80)),
                                        ("b", CGPoint(x: 340, y: 80)),
                                        ("c", CGPoint(x: 120, y: 220))]
    for percent in [50, 75, 100, 125, 150, 175, 200] {
        let zoom = CGFloat(percent) / 100
        engine.applyZoom(zoom)
        for (id, cssPoint) in targets {
            let viewPoint = CGPoint(x: cssPoint.x * zoom, y: cssPoint.y * zoom)
            _ = await evaluate(engine, "window.clickLog=[]; 'ready'")
            let converted = MTBrowserGeometry.cssPoint(viewPoint: viewPoint, zoomFactor: zoom)
            _ = await evaluate(engine, BrowserScripts.click(at: converted, zoomFactor: zoom))
            #expect(await evaluate(engine, "window.clickLog.join(',')") == "\(id):\(Int(cssPoint.x)):\(Int(cssPoint.y)):synthetic",
                   "controller coordinates at \(percent)% \(id)")
        }
    }
}

@Test(.timeLimit(.minutes(3))) @MainActor func browserPageAppKitAndControllerClicksShareCoordinatesAtEveryZoom() async throws {
    ensureApplication()
    NSApp.setActivationPolicy(.accessory)
    let html = """
    <!doctype html><title>完整浏览器缩放点击</title><style>
      html,body{margin:0} button{position:absolute;width:160px;height:80px}
      #a{left:40px;top:40px}#b{left:260px;top:40px}#c{left:40px;top:180px}
    </style><button id="a">A</button><button id="b">B</button><button id="c">C</button>
    <script>
      window.clickLog=[];
      for(const id of ['a','b','c']) document.getElementById(id).addEventListener('click',event=>{
        window.clickLog.push([id,event.clientX,event.clientY,event.isTrusted?'trusted':'synthetic'].join(':'));
      });
    </script>
    """
    let db = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("zoom-click-\(UUID()).sqlite")
    let server = HTTPServer(port: 0, idempotencyStore: db)
    server.route(.get, "/zoom") { _ in HTTPResponse(status: 200, body: Data(html.utf8), contentType: "text/html; charset=utf-8") }
    try await server.start()
    defer { Task { await server.stop() } }
    let url = URL(string: "http://127.0.0.1:\(try #require(server.boundPort))/zoom")!

    let controller = BrowserController(config: nil)
    let content = BrowserPageContent(controller: controller, textInput: nil,
        dockedKeyboard: nil, secureDockedKeyboard: nil, onExit: {},
        keyboardFallback: false, submitOnInsert: true)
    let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 800, height: 656),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    // Use only window-local events, so this contract does not depend on foreground ownership.
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    try await controller.open(url)
    #expect(await waitUntil { !controller.currentState().isLoading && controller.currentState().url == url })
    let engine = try #require(controller.debugEngine as? WKWebEngine)
    func pageText(_ script: String) async -> String? { try? await engine.evaluate(script) }
    #expect(await waitUntilAsync { await pageText("document.title") == "完整浏览器缩放点击" })

    let targets: [(String, CGPoint)] = [("a", CGPoint(x: 120, y: 80)),
                                        ("b", CGPoint(x: 340, y: 80)),
                                        ("c", CGPoint(x: 120, y: 220))]
    for percent in [50, 75, 100, 125, 150, 175, 200] {
        let zoom = CGFloat(percent) / 100
        await controller.zoom(percent)
        for (id, cssPoint) in targets {
            let viewPoint = CGPoint(x: cssPoint.x * zoom, y: cssPoint.y * zoom)
            _ = await pageText("window.clickLog=[]; 'ready'")
            let windowPoint = CGPoint(x: viewPoint.x, y: content.bounds.height - 56 - viewPoint.y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: windowPoint,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                if type == .leftMouseDown { engine.view.mouseDown(with: event) }
                else { engine.view.mouseUp(with: event) }
            }
            #expect(await waitUntilAsync { await pageText("window.clickLog.join(',')")?.contains(":trusted") == true },
                    "direct AppKit mouse click missed at \(percent)% \(id)")
            #expect(await pageText("window.clickLog.join(',')") == "\(id):\(Int(cssPoint.x)):\(Int(cssPoint.y)):trusted",
                    "physical click coordinates at \(percent)% \(id)")

            _ = await pageText("window.clickLog=[]; 'ready'")
            controller.debugSetCursor(position: viewPoint, visible: true)
            #expect(await waitUntil {
                guard let point = controller.displayedCursorPoint?() else { return false }
                return abs(point.x - viewPoint.x) < 0.5 && abs(point.y - viewPoint.y) < 0.5
            })
            controller.settleCursor?()
            #expect(await controller.handle(.confirm) == .clicked)
            #expect(await waitUntilAsync { await pageText("window.clickLog.join(',')") == "\(id):\(Int(cssPoint.x)):\(Int(cssPoint.y)):trusted" })
        }
    }
}

@Test(.timeLimit(.minutes(2))) @MainActor func stationaryCursorRetargetsHoverAndClickAfterPageZoom() async throws {
    ensureApplication()
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let content = BrowserPageContent(controller: controller, textInput: nil,
        dockedKeyboard: nil, secureDockedKeyboard: nil, onExit: {},
        keyboardFallback: false, submitOnInsert: true)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 656),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    var dispatched: [NSEvent] = []
    WKWebEngine.debugPermitInactiveNativeClick = true
    WKWebEngine.debugObserveLocalPointerEvent = { dispatched.append($0) }
    defer {
        WKWebEngine.debugPermitInactiveNativeClick = false
        WKWebEngine.debugObserveLocalPointerEvent = nil
        controller.shutdown(); window.close()
    }
    // Do not order front, make key, or activate. Observe the local events reaching WK, since
    // a non-key window may not deliver mousemove listeners inside its web document.
    engine.loadHTML("""
        <!doctype html><title>zoom-hover</title><style>
        html,body{margin:0} button{position:absolute;top:0;width:80px;height:140px}
        #a{left:80px} #b{left:160px} #c{left:240px} #d{left:320px}
        </style><button id=a>A</button><button id=b>B</button><button id=c>C</button><button id=d>D</button>
        <script>
        let hover = '', clicked = '';
        document.addEventListener('mousemove', e => { hover = `${e.target.id}:${e.clientX}`; });
        document.addEventListener('click', e => { clicked = `${e.target.id}:${e.clientX}`; });
        </script>
        """, baseURL: nil)
    try #require(await waitUntilAsync({ await evaluate(engine, "document.title") == "zoom-hover" }))

    let point = CGPoint(x: 270, y: 80)
    controller.debugSetCursor(position: point, visible: true)
    controller.hover(at: point)
    try #require(dispatched.last?.type == .mouseMoved)
    let baseWidth = try #require(Int(await evaluate(engine, "innerWidth") ?? ""))
    for (percent, expected) in [(150, "b:180"), (200, "a:135"), (75, "d:360"), (100, "c:270")] {
        await controller.zoom(percent)
        #expect(controller.presentation().cursor.position == point)
        #expect(engine.zoomFactor == CGFloat(percent) / 100)
        // Confirm immediately, before polling to see whether WebContent relaid out/hovered.
        #expect(await controller.handle(.confirm) == .clicked)
        #expect(await waitUntilAsync { await evaluate(engine, "clicked") == expected })
        let cssWidth = try #require(Int(await evaluate(engine, "innerWidth") ?? ""))
        #expect(abs(Double(cssWidth) - Double(baseWidth) * 100 / Double(percent)) < 2)
        let down = dispatched.last { $0.type == .leftMouseDown }
        let up = dispatched.last { $0.type == .leftMouseUp }
        let motion = dispatched.last { $0.type == .mouseMoved }
        #expect(down?.locationInWindow == motion?.locationInWindow)
        #expect(up?.locationInWindow == motion?.locationInWindow)
    }
    await controller.zoom(200)
    let position = controller.presentation().cursor.position
    _ = await controller.handle(.move(.right))
    let moved = controller.presentation().cursor.position
    #expect(moved.x > position.x)
    controller.hover(at: moved)
    let expected = "a:\(Int(moved.x / 2))"
    #expect(await controller.handle(.confirm) == .clicked)
    #expect(await waitUntilAsync { await evaluate(engine, "clicked") == expected })
}

// MARK: - 键盘探针脚本

@Test @MainActor func keyboardProbeReportsCanvasAndLegacyEventFields() async throws {
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }
    try #require(await load(engine, html: """
    <!doctype html><title>探针</title>
    <canvas id="c" width="100" height="100"></canvas>
    <input id="hidden-search" style="opacity:0;width:0;height:0" value="">
    <input id="visible-search" value="">
    """))
    let raw = try #require(try await engine.callAsync(BrowserScripts.keyboardProbe))
    let object = try JSONSerialization.jsonObject(with: Data(raw.utf8))
    let probe = try #require(object as? [String: Any])
    #expect((probe["canvas"] as? Int) == 1)
    #expect((probe["keyboardEventKeyCode"] as? Int) == 97)
    #expect((probe["keyboardEventCharCode"] as? Int) == 97)
    #expect((probe["hiddenInputs"] as? [String])?.isEmpty == false)
    #expect((probe["active"] as? String) != nil)
}

// MARK: - 真实雀魂页面探针（默认跳过；显式 M08_LIVE_MAJSOUL_PROBE=1 时联网验证）

/// 真实页面探针：打开雀魂首页，记录 canvas / 隐藏 input / KeyboardEvent 旧字段支持情况，
/// 并注入 window 键盘监听，验证 ``WKWebEngine/typeText(_:)`` 的按键是否被页面收到。
///
/// - Note: 不登录、不进游戏；结果 JSON 写到 `M08_LIVE_PROBE_OUT`（默认 .test-artifacts/majsoul-probe.json）。
///   默认环境变量未设置时直接返回（隔离检查不联网）。
@Test(.timeLimit(.minutes(6))) @MainActor func liveMajsoulKeyboardProbe() async throws {
    guard ProcessInfo.processInfo.environment["M08_LIVE_MAJSOUL_PROBE"] == "1" else { return }
    ensureApplication()
    let (engine, window) = makeWindowedEngine()
    defer { tearDownWindow(engine, window) }

    var report: [String: Any] = ["url": "https://game.maj-soul.com/1/"]
    var finished = false
    engine.eventHandler = { event in
        if case .finished = event { finished = true }
    }
    engine.load(URL(string: "https://game.maj-soul.com/1/")!)
    let loaded = await waitUntil({ finished }, timeout: .seconds(60))
    report["mainFrameLoaded"] = loaded
    // 等页面脚本把 canvas/Unity 引导起来；不要求登录或进入游戏。
    var unityReady = false
    for _ in 0..<90 {
        let ready = await evaluate(engine, "String(document.readyState)") == "complete"
        let unity = await evaluate(engine, "String(typeof unityInstance !== 'undefined')") == "true"
        if ready && unity { unityReady = true; break }
        try? await Task.sleep(for: .milliseconds(500))
    }
    report["unityReady"] = unityReady
    report["readyState"] = await evaluate(engine, "String(document.readyState)") ?? ""
    report["title"] = engine.currentTitle
    if let raw = try? await engine.callAsync(BrowserScripts.keyboardProbe) {
        report["keyboardProbe"] = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) ?? raw
    }
    // 页面里没有可编辑元素也不影响屏幕键盘：探针页面只需要 window 监听能收到按键。
    _ = await evaluate(engine, """
    window.__mtLiveKeys = [];
    ["keydown", "keypress", "keyup"].forEach(function (type) {
      window.addEventListener(type, function (event) {
        window.__mtLiveKeys.push([type, String(event.key), event.keyCode, event.charCode].join(":"));
      }, true);
    });
    "installed"
    """)
    let typed = await engine.typeText("a1")
    report["typeTextReturned"] = typed
    _ = await waitUntilAsync({ (await liveKeyLog(engine)).contains("keyup:1:") }, timeout: .seconds(5))
    report["liveKeys"] = (try? JSONSerialization.jsonObject(
        with: Data((await liveKeyLog(engine)).utf8))) ?? []
    let out = ProcessInfo.processInfo.environment["M08_LIVE_PROBE_OUT"]
        .map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".test-artifacts/majsoul-keyboard-probe.json")
    try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
    try data.write(to: out)
}

@MainActor
private func liveKeyLog(_ engine: WKWebEngine) async -> String {
    await evaluate(engine, "JSON.stringify(window.__mtLiveKeys || [])") ?? "[]"
}
#endif
