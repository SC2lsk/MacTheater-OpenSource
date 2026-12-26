import AppKit
import Testing
import WebKit
@testable import M08Browser

#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
@Test(.timeLimit(.minutes(2))) @MainActor func canvasDockResizesViewportAndReturnsText() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 800, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    var heights = [CGFloat]()
    let content = BrowserPageContent(controller: controller, textInput: nil, canvasKeyboard: { _, coverage, delete in
        heights.append(engine.debugWebView.frame.height)
        coverage(window.convertToScreen(CGRect(x: 0, y: 0, width: 800, height: 190)))
        heights.append(engine.debugWebView.frame.height)
        for expected in ["ol", "o"] {
            delete()
            let timeout = ContinuousClock.now + .seconds(2)
            var actual: String?
            repeat {
                actual = try? await engine.evaluate("String(window.buffer)")
                if actual == expected { break }
                try? await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < timeout
            #expect(actual == expected)
            #expect(engine.debugWebView.frame.height == heights[1])
        }
        return "a1"
    }, secureDockedKeyboard: nil, onExit: {}, keyboardFallback: false, submitOnInsert: true)
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    defer { controller.shutdown(); window.close() }
    engine.debugWebView.loadHTMLString("""
    <!doctype html><title>Canvas fixture</title><canvas id=c width=480 height=320 tabindex=0></canvas>
    <script>window.received=[]; window.buffer='old'; window.addEventListener('keydown',e=>{received.push(e.key);if(e.key==='Backspace')buffer=buffer.slice(0,-1);else if(e.key.length===1)buffer+=e.key;});</script>
    """, baseURL: URL(string: "https://canvas.invalid/"))
    let deadline = ContinuousClock.now + .seconds(5)
    while engine.currentTitle != "Canvas fixture", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
    try #require(engine.currentTitle == "Canvas fixture")
    let initial = engine.debugWebView.frame.height
    _ = try await engine.evaluate("document.getElementById('c').focus(); 'ready'")
    // Call the production BrowserView bridge directly. Route availability requires a
    // front/key window; this test intentionally never takes the user's foreground.
    await controller.onSummonKeyboard?()
    #expect(heights.count == 2)
    if heights.count == 2 { #expect(heights[0] - heights[1] >= 185) }
    #expect(abs(engine.debugWebView.frame.height - initial) < 1)
    let keysDeadline = ContinuousClock.now + .seconds(2)
    var actual: String?
    repeat {
        actual = try await engine.evaluate("String(window.buffer)")
        if actual == "oa1" { break }
        try await Task.sleep(for: .milliseconds(30))
    } while ContinuousClock.now < keysDeadline
    #expect(actual == "oa1")
}
#endif

// MARK: - Unity 画布输入框：自动呼出与已有文字退格

private let unityFieldFixture = """
<!doctype html><title>Unity field fixture</title>
<style>
html,body{margin:0;background:#111}
#unity-container{position:fixed;left:0;top:0;width:800px;height:600px}
#unity-canvas{display:block;width:800px;height:600px}
</style>
<div id="unity-container"><canvas id="unity-canvas" width="800" height="600" tabindex="0"></canvas></div>
<script>
window.__fixtureEvents = [];
const container = document.getElementById('unity-container');
const canvas = document.getElementById('unity-canvas');
canvas.addEventListener('click', () => {
  let field = document.getElementById('game-field');
  if (!field) {
    field = document.createElement('input');
    field.id = 'game-field';
    field.type = 'text';
    field.value = 'old';
    field.style.cssText = 'position:absolute;left:300px;top:190px;width:200px;height:40px;opacity:0;pointer-events:none';
    field.addEventListener('input', () => window.__fixtureEvents.push('input:' + field.value));
    container.appendChild(field);
  }
  field.focus();
});
</script>
"""

@Test(.timeLimit(.minutes(2))) @MainActor func canvasOverlayFocusSummonsDockAndDeletesExistingText() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    BrowserPageContent.debugAllowCanvasFocusWithoutKeyWindow = true
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer {
        BrowserPageContent.debugAllowCanvasFocusWithoutKeyWindow = false
        WKWebEngine.debugPermitInactiveNativeClick = false
    }
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 800, height: 656),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    var summons = 0
    var heights = [CGFloat]()
    let content = BrowserPageContent(controller: controller, textInput: nil, canvasKeyboard: { _, coverage, delete in
        summons += 1
        heights.append(engine.debugWebView.frame.height)
        coverage(window.convertToScreen(CGRect(x: 0, y: 0, width: 800, height: 190)))
        heights.append(engine.debugWebView.frame.height)
        for expected in ["ol", "o"] {
            delete()
            let deadline = ContinuousClock.now + .seconds(2)
            var actual: String?
            repeat {
                actual = try? await engine.evaluate("String(document.getElementById('game-field')?.value ?? '')")
                if actual == expected { break }
                try? await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < deadline
            #expect(actual == expected)
        }
        return "a1"
    }, secureDockedKeyboard: nil, onExit: {}, keyboardFallback: false, submitOnInsert: true)
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    // Keep the fixture hidden; its native local click uses the debug-only input gate.
    defer { controller.shutdown(); window.close() }

    engine.debugWebView.loadHTMLString(unityFieldFixture, baseURL: URL(string: "https://canvas.invalid/"))
    let ready = ContinuousClock.now + .seconds(5)
    while engine.currentTitle != "Unity field fixture", ContinuousClock.now < ready {
        try await Task.sleep(for: .milliseconds(30))
    }
    try #require(engine.currentTitle == "Unity field fixture")
    let fixtureReady = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < fixtureReady {
        if (try? await engine.evaluate("String(document.readyState)")) == "complete",
           (try? await engine.evaluate("String(typeof window.__fixtureEvents)")) == "object" { break }
        try await Task.sleep(for: .milliseconds(30))
    }
    let initialHeight = engine.debugWebView.frame.height

    // Controller A on the canvas: Unity creates and focuses its own input, which must
    // summon the dock without pressing L3 or reading the field value.
    controller.debugSetCursor(position: CGPoint(x: 400, y: 220), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    let summonDeadline = ContinuousClock.now + .seconds(5)
    while summons == 0 && ContinuousClock.now < summonDeadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(summons == 1)

    var value: String?
    let valueDeadline = ContinuousClock.now + .seconds(5)
    repeat {
        value = try? await engine.evaluate("String(document.getElementById('game-field')?.value ?? '')")
        if value == "oa1" { break }
        try await Task.sleep(for: .milliseconds(30))
    } while ContinuousClock.now < valueDeadline
    #expect(value == "oa1")
    #expect(heights.count == 2 && heights[0] - heights[1] >= 185)
    #expect(abs(engine.debugWebView.frame.height - initialHeight) < 1)
    let events = try? await engine.evaluate("String(JSON.stringify(window.__fixtureEvents || []))")
    #expect(events?.contains("input:ol") == true)
    #expect(events?.contains("input:o") == true)
}

@Test(.timeLimit(.minutes(2))) @MainActor func regularPageFieldFocusDoesNotSummonCanvasDock() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 800, height: 656),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    var summons = 0
    let content = BrowserPageContent(controller: controller, textInput: nil, canvasKeyboard: { _, _, _ in
        summons += 1
        return nil
    }, secureDockedKeyboard: nil, onExit: {}, keyboardFallback: false, submitOnInsert: true)
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }

    engine.debugWebView.loadHTMLString("""
    <!doctype html><title>Normal fields</title>
    <style>html,body{margin:0}#app{position:absolute;left:250px;top:180px}
    input{position:absolute;width:160px;height:36px}</style>
    <div id="stage" style="position:absolute;left:0;top:0;width:200px;height:150px">
      <canvas id="decor" width="200" height="150"></canvas>
    </div>
    <div id="app"><input id="page-field" value="old"></div>
    <div id="mixed" style="position:absolute;left:0;top:200px;width:200px;height:150px">
      <canvas id="mixed-canvas" width="200" height="150"></canvas>
      <input id="mixed-field" style="left:220px;top:10px;width:100px;height:30px">
    </div>
    """, baseURL: URL(string: "https://page.invalid/"))
    let ready = ContinuousClock.now + .seconds(5)
    while engine.currentTitle != "Normal fields", ContinuousClock.now < ready {
        try await Task.sleep(for: .milliseconds(30))
    }
    try #require(engine.currentTitle == "Normal fields")

    _ = try? await engine.evaluate("document.getElementById('page-field').focus(); 'ok'")
    _ = try? await engine.evaluate("document.getElementById('mixed-field').focus(); 'ok'")
    try await Task.sleep(for: .milliseconds(600))
    #expect(summons == 0)
    controller.debugSetCursor(position: CGPoint(x: 300, y: 195), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    try await Task.sleep(for: .milliseconds(600))
    #expect(summons == 0)
}

@Test(.timeLimit(.minutes(1))) @MainActor func unityStyleFocusPostsCanvasFocusWithoutFieldValue() async throws {
    _ = NSApplication.shared
    let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
    let editor = BrowserFieldEditor(web)
    defer { editor.close() }
    var focuses = 0
    editor.onCanvasFocus = { focuses += 1 }
    web.loadHTMLString(unityFieldFixture, baseURL: URL(string: "https://canvas.invalid/"))
    let ready = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < ready {
        let state = await editor.run("""
        return document.readyState === 'complete' && document.getElementById('unity-canvas') && window.mtEditor ? 'ready' : ''
        """, frame: nil, args: [:])
        if state == "ready" { break }
        try await Task.sleep(for: .milliseconds(30))
    }
    _ = await editor.run("""
    // Native mouse-down may focus the canvas itself as its default action. The fixture
    // opens the field on click, after that action, just like a game reacting to activation.
    document.getElementById('unity-canvas').dispatchEvent(new MouseEvent('click', {bubbles:true}));
    return 'ok';
    """, frame: nil, args: [:])
    let deadline = ContinuousClock.now + .seconds(3)
    while focuses == 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(focuses == 1)
}

// MARK: - 雀魂登录页：无 DOM 输入框时的字段点击呼出

@Test(.timeLimit(.minutes(1))) @MainActor func majsoulLoginZoneScriptSignalsFieldsOnly() async throws {
    _ = NSApplication.shared
    let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 450))
    web.loadHTMLString("""
    <!doctype html><title>zone</title>
    <style>html,body{margin:0}#unity-container{position:absolute;left:0;top:0;width:800px;height:450px}
    #unity-canvas{display:block;width:800px;height:450px}</style>
    <div id="unity-container"><canvas id="unity-canvas" width="800" height="450"></canvas></div>
    """, baseURL: URL(string: "https://game.maj-soul.com/1/"))
    let ready = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < ready {
        if let value = try? await web.evaluateJavaScript("document.getElementById('unity-canvas') ? 'ready' : ''"),
           String(describing: value) == "ready" { break }
        try await Task.sleep(for: .milliseconds(30))
    }
    _ = try? await web.evaluateJavaScript("""
    window.__signals = 0;
    document.addEventListener('mth-canvas-focus', () => { window.__signals += 1; });
    """)
    _ = try? await web.evaluateJavaScript(BrowserScripts.majsoulLoginKeyboardZones)
    func click(_ x: Double, _ y: Double) async {
        _ = try? await web.evaluateJavaScript("""
        document.getElementById('unity-canvas').dispatchEvent(new MouseEvent('click', {bubbles:true, clientX:\(x), clientY:\(y)}));
        """)
        try? await Task.sleep(for: .milliseconds(30))
    }
    func signals() async -> String {
        let value = try? await web.evaluateJavaScript("String(window.__signals)")
        return value.map { String(describing: $0) } ?? ""
    }
    await click(0.74 * 800, 0.295 * 450)
    #expect(await signals() == "1")
    await click(0.74 * 800, 0.437 * 450)
    #expect(await signals() == "2")
    await click(0.74 * 800, 0.60 * 450)
    #expect(await signals() == "2")
    await click(200, 133)
    #expect(await signals() == "2")
}

@Test(.timeLimit(.minutes(1))) @MainActor func canvasFocusEventPostsWithoutDomInput() async throws {
    _ = NSApplication.shared
    let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
    let editor = BrowserFieldEditor(web)
    defer { editor.close() }
    var focuses = 0
    editor.onCanvasFocus = { focuses += 1 }
    web.loadHTMLString("<!doctype html><title>event</title><body>event</body>",
                       baseURL: URL(string: "https://game.maj-soul.com/1/"))
    let readiness = "return document.title === 'event' && document.readyState === 'complete' && window.mtEditor ? 'ready' : ''"
    let ready = ContinuousClock.now + .seconds(5)
    while await editor.run(readiness, frame: nil, args: [:]) != "ready", ContinuousClock.now < ready {
        try await Task.sleep(for: .milliseconds(30))
    }
    try #require(await editor.run(readiness, frame: nil, args: [:]) == "ready")
    _ = try await web.evaluateJavaScript("document.dispatchEvent(new CustomEvent('mth-canvas-focus')); 'ok'")
    let deadline = ContinuousClock.now + .seconds(3)
    while focuses == 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(focuses == 1)
}

@Test(.timeLimit(.minutes(2))) @MainActor func majsoulCanvasFieldClickSummonsKeyboardWithoutDomInput() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    BrowserPageContent.debugAllowCanvasFocusWithoutKeyWindow = true
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer {
        BrowserPageContent.debugAllowCanvasFocusWithoutKeyWindow = false
        WKWebEngine.debugPermitInactiveNativeClick = false
    }
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 800, height: 656),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    var summons = 0
    let content = BrowserPageContent(controller: controller, textInput: nil, canvasKeyboard: { _, _, _ in
        summons += 1
        return nil
    }, secureDockedKeyboard: nil, onExit: {}, keyboardFallback: false, submitOnInsert: true)
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    window.orderFrontRegardless()
    defer { controller.shutdown(); window.orderOut(nil); window.close() }

    engine.debugWebView.loadHTMLString("""
    <!doctype html><title>majsoul canvas</title>
    <style>html,body{margin:0;background:#111}
    #unity-container{position:absolute;left:0;top:0;width:800px;height:600px}
    #unity-canvas{display:block;width:800px;height:600px}</style>
    <div id="unity-container"><canvas id="unity-canvas" width="800" height="600" tabindex="0"></canvas></div>
    """, baseURL: URL(string: "https://game.maj-soul.com/1/"))
    let ready = ContinuousClock.now + .seconds(5)
    while engine.currentTitle != "majsoul canvas", ContinuousClock.now < ready {
        try await Task.sleep(for: .milliseconds(30))
    }
    try #require(engine.currentTitle == "majsoul canvas")
    // The site script runs at document start; give it the commit tick to install.
    try await Task.sleep(for: .milliseconds(150))

    // Account field center in canvas-relative coordinates.
    controller.debugSetCursor(position: CGPoint(x: 0.74 * 800, y: 0.295 * 600), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    let deadline = ContinuousClock.now + .seconds(5)
    while summons == 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(summons == 1)

    // A click outside the two fields must not summon a second time.
    controller.debugSetCursor(position: CGPoint(x: 200, y: 200), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    try await Task.sleep(for: .milliseconds(500))
    #expect(summons == 1)
}
