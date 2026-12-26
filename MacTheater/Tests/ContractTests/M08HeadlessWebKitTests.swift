// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 真实 WKWebView 无头验证（仅隔离构建开启）。
// 共享包尚未把 M08Browser 加进 ContractTests 依赖（Package.swift 冻结），因此用
// M08_ISOLATED_TESTS + M08_HEADLESS_WEBKIT 双开关；`M08IsolatedCheck.sh` 负责建立临时包。
// 大多数用例在离屏 WKWebView 上运行；仅原生手势回归临时创建本地窗口。
// 不连真实网络、不写系统设置。

#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
@testable import CoreKit
import Foundation
import Testing
import WebKit

@testable import M08Browser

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
        try? await Task.sleep(for: .milliseconds(40))
    }
    return predicate()
}

@MainActor
private func makeEngine() -> WKWebEngine {
    ensureApplication()
    return WKWebEngine()
}

@MainActor
private func load(_ engine: WKWebEngine, html: String) async -> Bool {
    var finished = false
    engine.eventHandler = { event in
        if case .finished = event { finished = true }
    }
    engine.loadHTML(html, baseURL: nil)
    let loaded = await waitUntil { finished }
    engine.eventHandler = nil
    return loaded
}

@MainActor
private func evaluate(_ engine: WKWebEngine, _ script: String) async -> String? {
    try? await engine.evaluate(script)
}

private let probeHTML = """
<!DOCTYPE html><html><head><meta charset="utf-8"><title>探针页</title>
<style>body{margin:0;background:#111;color:#eee}#q{position:absolute;left:10px;top:10px;width:300px;height:44px;font-size:24px}
#tap{position:absolute;left:10px;top:80px;width:300px;height:60px;font-size:24px}</style>
</head><body>
<input id="q" type="search" placeholder="搜索">
<button id="tap" type="button">点击我</button>
<script>
document.getElementById("tap").addEventListener("click", function () { document.title = "TAPPED"; });
document.getElementById("q").addEventListener("keydown", function (event) {
  if (event.key === "Enter") { document.title = "ENTER:" + event.target.value; }
});
</script>
</body></html>
"""

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineControllerHoverSignalsEnterMoveAndLeave() async throws {
    let engine = makeEngine()
    defer { engine.tearDown() }
    try #require(await load(engine, html: """
    <!doctype html><style>#player{position:absolute;left:20px;top:20px;width:200px;height:140px}</style>
    <div id="player"><button aria-label="Fullscreen">全屏</button></div>
    <script>
      const player = document.getElementById('player');
      window.eventsSeen = [];
      for (const type of ['mouseenter', 'mousemove', 'mouseleave']) {
        player.addEventListener(type, e => eventsSeen.push([e.type, e.clientX, e.clientY, e.isTrusted].join(':')));
      }
    </script>
    """))
    let point = CGPoint(x: 35, y: 30)
    #expect(await evaluate(engine, BrowserScripts.controllerHover(at: point)) == "hover-updated")
    #expect(await evaluate(engine, BrowserScripts.fullscreenControl(at: point)) == "native")
    #expect(await evaluate(engine, BrowserScripts.controllerHover(at: nil)) == "hover-updated")
    #expect(await evaluate(engine, "window.eventsSeen.join(',')") == "mouseenter:35:30:false,mousemove:35:30:false,mouseleave:0:0:false")
}

@Test(.timeLimit(.minutes(2))) @MainActor func productionHoverPathSignalsDomHoverOnAnyPage() async throws {
    _ = NSApplication.shared
    let engine = makeEngine()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    window.orderBack(nil)
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer {
        WKWebEngine.debugPermitInactiveNativeClick = false
        window.close()
        engine.tearDown()
    }
    try #require(await load(engine, html: """
    <!doctype html><title>hover-path</title>
    <style>#a{position:absolute;left:20px;top:20px;width:160px;height:80px;background:#444}
    #b{position:absolute;left:320px;top:20px;width:160px;height:80px;background:#666}</style>
    <div id="a">A</div><div id="b">B</div>
    <script>
      window.seen = [];
      for (const type of ['mouseenter','mouseover','mousemove','mouseleave']) {
        document.addEventListener(type, e => {
          const target = e.target && e.target.id ? e.target.id : (e.target && e.target.tagName) || '';
          window.seen.push([type, target, e.isTrusted].join(':'));
        }, true);
      }
    </script>
    """))
    // Production path: controller.hover -> WKWebEngine.hover. Native mouseMoved does not reach
    // WebContent on this macOS build, so the same hover must be dispatched as DOM events.
    engine.hover(at: CGPoint(x: 100, y: 60))
    func waitFor(_ fragment: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            if (await evaluate(engine, "window.seen.join(',')") ?? "").contains(fragment) { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return (await evaluate(engine, "window.seen.join(',')") ?? "").contains(fragment)
    }
    #expect(await waitFor("mouseenter:a:false"))
    #expect(await waitFor("mousemove:a:false"))
    engine.hover(at: CGPoint(x: 400, y: 60))
    #expect(await waitFor("mouseenter:b:false"))
    #expect(await waitFor("mouseleave:a:false"))
    engine.hover(at: nil)
    #expect(await waitFor("mouseleave:b:false"))
}

@Test @MainActor func r3TargetsVisibleBilibiliPlayerWithoutClickAndYieldsToText() async throws {
    let engine = makeEngine()
    defer { engine.tearDown() }
    var finished = false
    engine.eventHandler = { event in if case .finished = event { finished = true } }
    engine.loadHTML("""
    <!doctype html><style>video{width:320px;height:180px} #hidden{display:none} header{position:fixed;top:0;z-index:2147483647}</style>
    <header id="banner">Bilibili banner</header>
    <div id="hidden" class="bpx-player-container"><video></video></div>
    <main><div id="player" class="bpx-player-container"><video></video><button id="controls">Play</button>
    <button id="webfs" class="bpx-player-ctrl-web">网页全屏</button><button id="webfs-label">网页全屏</button>
    <div id="sending" class="bpx-player-sending-area"><input id="dm" placeholder="发个友善的弹幕"></div></div></main>
    <input id="q"><script>window.clicked=0; document.addEventListener('click',()=>clicked++);</script>
    """, baseURL: URL(string: "https://www.bilibili.com/video/BVfixture")!)
    try #require(await waitUntil { finished })
    let script = "const shortcut = true, x = 0, y = 0;\n" + BrowserScripts.bilibiliFullscreen
    _ = await evaluate(engine, "document.getElementById('q').focus(); 'ready'")
    #expect(try await engine.callAsync(script) == "other")
    _ = await evaluate(engine, "document.getElementById('q').blur(); 'ready'")
    #expect(try await engine.callAsync(script) == "fullscreen")
    #expect(await evaluate(engine, "document.querySelector('[data-mt-player-fullscreen]')?.id") == "player")
    #expect(await evaluate(engine, "String(window.clicked)") == "0")
    #expect(await evaluate(engine, "getComputedStyle(document.getElementById('banner')).visibility") == "hidden")
    #expect(await evaluate(engine, "getComputedStyle(document.getElementById('controls')).visibility") == "visible")
    #expect(await evaluate(engine, "getComputedStyle(document.querySelector('#player video')).visibility") == "visible")
    #expect(await evaluate(engine, "getComputedStyle(document.querySelector('#player video')).position") == "absolute")
    // 弹幕发送栏属于播放器容器，自定义全屏必须把它从画面里移除，退出全屏后恢复。
    #expect(await evaluate(engine, "getComputedStyle(document.getElementById('sending')).display") == "none")
    _ = await evaluate(engine, BrowserScripts.exitControllerFullscreen)
    #expect(await evaluate(engine, "getComputedStyle(document.getElementById('banner')).visibility") == "visible")
    #expect(await evaluate(engine, "getComputedStyle(document.getElementById('sending')).display") == "block")
    #expect(await evaluate(engine, "String(document.querySelector('[data-mt-player-fullscreen]') === null)") == "true")
    _ = await evaluate(engine, BrowserScripts.bilibiliFullscreenGuard)
    #expect(await evaluate(engine, "String(document.fullscreenEnabled === true && typeof document.documentElement.requestFullscreen === 'function' && typeof document.exitFullscreen === 'function')") == "true")
    _ = await evaluate(engine, "const player = document.getElementById('player'); player.requestFullscreen(); player.id")
    #expect(await evaluate(engine, "document.querySelector('[data-mt-player-fullscreen]')?.id") == "player")
    // 真实鼠标/辅助功能点击不会走 BrowserCore 的 fullscreenControl 分支；站点自己的「网页全屏」
    // 点击必须被文档捕获器接住，同样展开成控制器全屏，不能只换 B 站自己的网页全屏样式。
    _ = await evaluate(engine, BrowserScripts.exitControllerFullscreen)
    _ = await evaluate(engine, "document.getElementById('webfs').click(); 'clicked'")
    #expect(await evaluate(engine, "document.querySelector('[data-mt-player-fullscreen]')?.id") == "player")
    #expect(await evaluate(engine, "String(window.clicked)") == "0")
    _ = await evaluate(engine, BrowserScripts.exitControllerFullscreen)
    _ = await evaluate(engine, "document.getElementById('webfs-label').click(); 'clicked'")
    #expect(await evaluate(engine, "document.querySelector('[data-mt-player-fullscreen]')?.id") == "player")
    #expect(await evaluate(engine, "String(window.clicked)") == "0")
}

@Test @MainActor func pageWorldFullscreenMarkerReachesListenerWorldBridge() async throws {
    let engine = makeEngine()
    defer { engine.tearDown() }
    engine.addUserScriptToAllFrames(BrowserScripts.listener, atDocumentStart: true)
    engine.addPageScriptToAllFrames(BrowserScripts.bilibiliFullscreenGuard, atDocumentStart: true)
    var received: [String] = []
    engine.addMessageHandler(BrowserScripts.bridgeName) { body in received.append(body) }
    var finished = false
    engine.eventHandler = { event in if case .finished = event { finished = true } }
    engine.loadHTML("""
    <!doctype html><div id="player" class="bpx-player-container"><video></video>
    <button id="webfs" class="bpx-player-ctrl-web">网页全屏</button></div>
    """, baseURL: URL(string: "https://www.bilibili.com/video/BVfixture")!)
    try #require(await waitUntil { finished })
    _ = await evaluate(engine, "document.getElementById('webfs').click(); 'clicked'")
    let reported = await waitUntil({ received.contains {
        let normalized = $0.replacingOccurrences(of: " ", with: "")
        return normalized.contains("\"type\":\"fullscreen\"") && normalized.contains("\"active\":true")
    } }, timeout: .seconds(3))
    #expect(reported)
    #expect(await evaluate(engine, "document.querySelector('[data-mt-player-fullscreen]')?.id") == "player")
    #expect(await evaluate(engine, "String(document.documentElement.getAttribute('data-mt-player-expanded') === '')") == "true")
}

@Test(.timeLimit(.minutes(1))) @MainActor func realMouseHoverDoesNotForceBilibiliControlStrip() async throws {
    let engine = makeEngine()
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    window.orderBack(nil)
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    controller.setViewportSize(CGSize(width: 800, height: 600))
    var finished = false
    engine.eventHandler = { event in if case .finished = event { finished = true } }
    engine.loadHTML("""
    <!doctype html><title>real-mouse-hover</title>
    <style>.bpx-player-container{width:400px;height:200px}</style>
    <div class="bpx-player-container"><video></video></div>
    """, baseURL: URL(string: "https://www.bilibili.com/video/BVfixture")!)
    try #require(await waitUntil { finished })
    func waitEval(_ script: String, _ expected: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await evaluate(engine, script) == expected { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await evaluate(engine, script) == expected
    }
    controller.debugSetCursor(position: CGPoint(x: 100, y: 100), visible: false)
    controller.hover(at: CGPoint(x: 100, y: 100))
    try? await Task.sleep(for: .milliseconds(500))
    #expect(await waitEval("String(document.querySelector('[data-mt-controller-hover]') === null)", "true"))
    controller.debugSetCursor(position: CGPoint(x: 100, y: 100), visible: true)
    #expect(controller.debugCursor.isVisible)
    controller.hover(at: CGPoint(x: 100, y: 100))
    #expect(await waitEval("String(document.querySelector('[data-mt-controller-hover]') !== null)", "true"))
    controller.debugSetCursor(position: CGPoint(x: 100, y: 100), visible: false)
    controller.hover(at: CGPoint(x: 100, y: 100))
    #expect(await waitEval("String(document.querySelector('[data-mt-controller-hover]') === null)", "true"))
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineLoadsPageAndReportsTitle() async {
    let engine = makeEngine()
    let loaded = await load(engine, html: probeHTML)
    #expect(loaded)
    // didFinish and the WKWebView title observation can be delivered on different turns.
    #expect(await waitUntil { engine.currentTitle == "探针页" })
    let width = await evaluate(engine, "String(window.innerWidth)")
    #expect(Int(width ?? "0") ?? 0 > 0)
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineCommitsHTTPVerificationDocument() async throws {
    ensureApplication()
    let db = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("verification-\(UUID()).sqlite")
    let server = HTTPServer(port: 0, idempotencyStore: db)
    server.route(.get, "/verification") { _ in .json("Verification document", status: 403) }
    try await server.start()
    let engine = WKWebEngine(cacheMaintenance: .init(markerURL: db.appendingPathExtension("clean"), networkCacheDirectories: []),
                             websiteDataStore: .nonPersistent())
    let port = server.boundPort
    if let port {
        let url = URL(string: "http://127.0.0.1:\(port)/verification")!
        var committed = false, finished = false, failed = false
        engine.eventHandler = {
            switch $0 {
            case .committed(let observed): committed = (observed == url)
            case .finished(let observed, _): finished = (observed == url)
            case .failed: failed = true
            default: break
            }
        }
        engine.load(url)
        #expect(await waitUntil({ finished || failed }, timeout: .seconds(8)))
        #expect(committed)
        #expect(finished)
        #expect(!failed)
        #expect(await evaluate(engine, "String(document.body.innerText.includes('Verification document'))") == "true")
    }
    engine.tearDown()
    await server.stop()
    #expect(port != nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineEvalAndAsyncEvalWork() async {
    let engine = makeEngine()
    _ = await load(engine, html: probeHTML)
    let arithmetic = await evaluate(engine, "1 + 2 * 3")
    #expect(arithmetic == "7")
    let probe = try? await engine.callAsync(BrowserScripts.pageProbe)
    #expect(probe?.contains("ready") == true)
    #expect(probe?.contains("探针页") == true)
    engine.tearDown()
}

@Test @MainActor func realEngineUsesMatchingSafariCompatibilityVersion() async throws {
    let engine = makeEngine()
    defer { engine.tearDown() }
    try #require(await load(engine, html: probeHTML))
    let ua = try #require(await evaluate(engine, "navigator.userAgent"))
    #expect(ua.contains("AppleWebKit/"))
    #expect(!ua.contains("Chrome/"))
    let webKit = Bundle(for: WKWebView.self)
    let candidates = ["/Applications/Safari.app", "/System/Applications/Safari.app"].compactMap { Bundle(path: $0) }
    if let safari = candidates.first(where: {
        $0.bundleIdentifier == "com.apple.Safari" && ($0.infoDictionary?["CFBundleVersion"] as? String) == (webKit.infoDictionary?["CFBundleVersion"] as? String)
    }), let version = safari.infoDictionary?["CFBundleShortVersionString"] as? String {
        #expect(ua.contains("Version/\(version) Safari/"))
    }
}

@Test func safariCompatibilityRejectsMalformedVersion() {
    #expect(WKWebEngine.safariCompatibilitySuffix(version: "27.0.1") == "Version/27.0.1 Safari/605.1.15")
    #expect(WKWebEngine.safariCompatibilitySuffix(version: "27.0 Preview") == nil)
    #expect(WKWebEngine.safariCompatibilitySuffix(version: "27..1") == nil)
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineZoomUsesPageZoom() async {
    let engine = makeEngine()
    _ = await load(engine, html: probeHTML)
    engine.applyZoom(1.5)
    #expect(engine.zoomFactor == 1.5)
    engine.applyZoom(2.5)
    #expect(engine.zoomFactor == 2.5)
    engine.applyZoom(6)
    #expect(engine.zoomFactor == 5)
    engine.applyZoom(0.2)
    #expect(engine.zoomFactor == 0.25)
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineReadingModeInjectsAndRemovesCSS() async {
    let engine = makeEngine()
    _ = await load(engine, html: probeHTML)
    let on = await evaluate(engine, BrowserScripts.readingMode(true))
    #expect(on == "on")
    let styleName = await evaluate(engine,
        "(function(){var e=document.getElementById('mt-reading-mode');return e?e.tagName:'none';})()")
    #expect(styleName == "STYLE")
    let fontSize = await evaluate(engine,
        "(function(){return window.getComputedStyle(document.body).fontSize;})()")
    #expect(fontSize == "22px")
    let off = await evaluate(engine, BrowserScripts.readingMode(false))
    #expect(off == "off")
    let removed = await evaluate(engine,
        "(function(){return document.getElementById('mt-reading-mode') ? 'present' : 'absent';})()")
    #expect(removed == "absent")
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineClickScriptClicksButton() async {
    let engine = makeEngine()
    _ = await load(engine, html: probeHTML)
    let hit = await evaluate(engine, BrowserScripts.click(at: CGPoint(x: 40, y: 100), zoomFactor: 1))
    #expect(hit == "button")
    let tapped = await waitUntil { engine.currentTitle == "TAPPED" }
    #expect(tapped)
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineControllerClickOpensBlankCardInPlace() async throws {
    let db = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("card-\(UUID()).sqlite")
    let server = HTTPServer(port: 0, idempotencyStore: db)
    server.route(.get, "/video/BVfixture") { _ in .json("video-destination") }
    try await server.start()
    let engine = makeEngine()
    defer { engine.tearDown() }
    do {
        let port = try #require(server.boundPort)
        let destination = URL(string: "http://127.0.0.1:\(port)/video/BVfixture")!
        try #require(await load(engine, html: """
        <!doctype html><title>卡片首页</title>
        <a target="_blank" href="\(destination.absoluteString)" style="position:absolute;left:10px;top:10px">
          <span id="cover" style="display:block;width:200px;height:100px">卡片封面</span>
        </a>
        """))
        var navigations: [URL] = []
        engine.eventHandler = { event in
            if case .finished(let url?, _) = event { navigations.append(url) }
        }
        _ = await evaluate(engine, BrowserScripts.click(at: CGPoint(x: 40, y: 40), zoomFactor: 1))
        #expect(await waitUntil({ navigations.contains(destination) }, timeout: .seconds(3)))
        #expect(navigations.filter { $0 == destination }.count == 1)
        // A loadHTMLString fixture does not create a normal browser history entry.
        #expect(engine.currentURL == destination)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineConfirmClickOpensPageRequestedWindowInPlace() async throws {
    // B 站动态视频卡片的封面不是 <a>：Vue 处理器 preventDefault 后调用 window.open 打开视频页。
    // 影院浏览器没有标签页，用户按 A 确认的那一次新窗口请求应在当前页打开，而不是被丢弃。
    let db = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("popup-\(UUID()).sqlite")
    let server = HTTPServer(port: 0, idempotencyStore: db)
    server.route(.get, "/video/BVfixture") { _ in .json("video-destination") }
    try await server.start()
    let engine = makeEngine()
    defer { engine.tearDown() }
    do {
        let port = try #require(server.boundPort)
        let destination = URL(string: "http://127.0.0.1:\(port)/video/BVfixture")!
        try #require(await load(engine, html: """
        <!doctype html><title>动态卡片</title>
        <style>#cover{position:absolute;left:10px;top:10px;width:240px;height:120px;display:block}</style>
        <div id="cover">封面</div>
        <script>
          document.getElementById('cover').addEventListener('click', function (event) {
            event.preventDefault();
            window.open('\(destination.absoluteString)', '_blank');
          });
        </script>
        """))
        var popups = 0
        engine.eventHandler = { event in if case .popupBlocked = event { popups += 1 } }
        let point = CGPoint(x: 30, y: 30)
        await engine.prepareLinkToken(at: point)
        let hit = await evaluate(engine, BrowserScripts.click(at: point, zoomFactor: 1))
        #expect(hit == "div")
        #expect(await waitUntil({ engine.currentURL == destination && !engine.isLoading },
                               timeout: .seconds(5)))
        #expect(popups == 0)
        // 一次确认只放行一次新窗口请求；页面随后自行再开窗仍然被拦截。
        _ = await evaluate(engine, "window.open('http://127.0.0.1:\(port)/video/second', '_blank'); 'opened'")
        #expect(await waitUntil({ popups == 1 }, timeout: .seconds(3)))
        #expect(engine.currentURL == destination)
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineControllerClickRespectsChildCancellationAndPopupBoundary() async throws {
    let engine = makeEngine()
    defer { engine.tearDown() }
    try #require(await load(engine, html: """
    <!doctype html><title>boundary</title><style>a {display:block;width:200px;height:60px}</style>
    <a id="card" href="https://example.invalid/video" target="_blank"><span id="cover">cover</span></a>
    <a id="bad" href="bilibili://video/BVfixture" target="_blank">external scheme</a>
    <script>
      window.clicks = 0;
      document.getElementById('cover').addEventListener('click', e => {
        ++window.clicks;
        window.clickDetail = [e.target.id, e.buttons, e.isTrusted].join(':');
        e.preventDefault();
      });
      // A site may monkey patch the page world's hit-testing API; the controller
      // still reads the genuine hit node from its isolated content world.
      document.elementFromPoint = () => document.getElementById('bad');
    </script>
    """))
    let start = engine.currentURL
    var popups = 0
    var blocked: [URL] = []
    engine.eventHandler = { event in
        switch event {
        case .popupBlocked: popups += 1
        case .blockedLink(let url): blocked.append(url)
        default: break
        }
    }
    let point = CGPoint(x: 20, y: 16)
    _ = await evaluate(engine, BrowserScripts.click(at: point, zoomFactor: 1))
    #expect(await evaluate(engine, "window.clickDetail") == "cover:0:false")
    #expect(await evaluate(engine, "String(window.clicks) + ':' + card.target") == "1:_blank")
    #expect(engine.currentURL == start)
    #expect(popups == 0)

    // Page script cannot gain the host's one-shot retargeting by calling click()/open().
    // Use about:blank so even an unintended popup never makes an external request.
    _ = await evaluate(engine, "document.body.insertAdjacentHTML('beforeend', '<a id=automatic target=_blank href=about:blank>popup</a>'); automatic.click(); window.open('about:blank', '_blank'); 'done'")
    #expect(await waitUntil({ popups > 0 }, timeout: .seconds(3)))
    #expect(engine.currentURL == start)

    _ = await evaluate(engine, "location.href = 'bilibili://video/automatic'; 'attempted'")
    let automaticLinkShown = await waitUntil({ !blocked.isEmpty }, timeout: .milliseconds(350))
    #expect(!automaticLinkShown)
    #expect(engine.currentURL == start)

    _ = await evaluate(engine, BrowserScripts.click(at: CGPoint(x: 20, y: 86), zoomFactor: 1))
    #expect(await waitUntil({ blocked.contains { $0.scheme == "bilibili" } }, timeout: .seconds(3)))
    #expect(engine.currentURL == start)
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineInsertTextAndEnterDriveSearchBox() async {
    let engine = makeEngine()
    _ = await load(engine, html: probeHTML)
    _ = await evaluate(engine, BrowserScripts.click(at: CGPoint(x: 40, y: 20), zoomFactor: 1))
    let inserted = await evaluate(engine, BrowserScripts.insertText("星际穿越"))
    #expect(inserted == "input")
    _ = await evaluate(engine, BrowserScripts.pressEnter)
    let entered = await waitUntil { engine.currentTitle == "ENTER:星际穿越" }
    #expect(entered)
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineBridgeDeliversMessagesToNative() async {
    let engine = makeEngine()
    var received: [String] = []
    engine.addMessageHandler(BrowserScripts.bridgeName) { body in received.append(body) }
    engine.addUserScriptToAllFrames("window.webkit.messageHandlers.m08Bridge.postMessage(JSON.stringify({type:'drm',reason:'encrypted-media'}));", atDocumentStart: true)
    _ = await load(engine, html: "<html><body>bridge</body></html>")
    let delivered = await waitUntil { !received.isEmpty }
    #expect(delivered)
    #expect(received.first.map { MTBrowserBridgeMessage.parse($0) } == .drm(reason: "encrypted-media"))
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realEngineFullscreenAndAutoplayConfigured() async {
    let engine = makeEngine()
    #expect(!engine.isElementFullscreenEnabled)
    #expect(engine.mediaAutoplayAllowed)
    #expect(engine.usesPersistentStore)
    _ = await load(engine, html: probeHTML)
    let supportsFullscreen = await evaluate(engine,
        "(function(){return document.documentElement && typeof document.documentElement.requestFullscreen === 'function' ? 'yes' : 'no';})()")
    // 1.3.3 起有意关闭元素全屏（`WKWebEngine` 设 `isElementFullscreenEnabled = false`，B 站不再进系统
    // 全屏，改走页内控制器全屏）；禁用后 WebKit 不再暴露 `documentElement.requestFullscreen`，故期望 "no"。
    // 自动播放与持久化存储断言保持不变。
    #expect(supportsFullscreen == "no")
    engine.tearDown()
}

@Test(.timeLimit(.minutes(2))) @MainActor func realControllerLoadsHomeAndReleases() async {
    ensureApplication()
    let recents = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent(".test-artifacts", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .appendingPathComponent("recents.json")
    let controller = BrowserController(config: nil, recentsURL: recents)
    let loaded = await waitUntil {
        !controller.currentState().isLoading && !controller.currentState().title.isEmpty
    }
    #expect(loaded)
    #expect(controller.currentState().title == BrowserStrings.StartPage.title)
    let checks = await controller.checks()
    #expect(checks.contains { $0.name == "browser.engine" && $0.ok })
    controller.shutdown()
    #expect(controller.currentState().isLoading == false)
}
#endif
