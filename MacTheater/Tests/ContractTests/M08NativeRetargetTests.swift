// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import WebKit
@testable import CoreKit
import Testing
@testable import M08Browser

@Test @MainActor func nativeClickRespectsPointerDownRetargetingUnlikeSyntheticEventSequence() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let window = NSWindow(contentRect: NSRect(x: 42, y: 61, width: 800, height: 640),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    defer { engine.tearDown(); window.close() }
    engine.loadHTML("""
      <!doctype html><title>retarget</title><style>
      html,body{margin:0}#root{position:relative}
      button{position:absolute;left:20px;top:20px;width:130px;height:70px} #a{z-index:1}
      </style><div id=root><button id=b>Replacement</button><button id=a>Starting control</button></div>
      <script>
      window.input=[];
      const a=document.getElementById('a');
      a.addEventListener('pointerdown',e=>{input.push('down:'+e.target.id+':'+e.isTrusted);a.style.left='300px';});
      document.addEventListener('pointerup',e=>input.push('up:'+e.target.id+':'+e.isTrusted));
      document.addEventListener('click',e=>input.push('click:'+e.target.id+':'+e.isTrusted));
      </script>
      """, baseURL: nil)
    func evaluate(_ js: String) async -> String? { try? await engine.evaluate(js) }
    let deadline = ContinuousClock.now + .seconds(3)
    while await evaluate("document.title") != "retarget", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(await evaluate("document.title") == "retarget")
    let point = CGPoint(x: 80, y: 53)
    #expect(await evaluate(BrowserScripts.click(at: point, zoomFactor: 1)) == "miss")
    #expect(await evaluate("input.join(',')") == "down:a:false,up:b:false")
    _ = await evaluate("input=[]; a.style.left='20px'")

    // Inject locally into the background test WebView without making any window key.
    let location = engine.view.convert(MTBrowserGeometry.localPoint(point, in: engine.view), to: nil)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        if type == .leftMouseDown {
            engine.view.mouseDown(with: event)
            let deadline = ContinuousClock.now + .seconds(2)
            while await evaluate("input.join(',')") != "down:a:true", ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
        } else {
            engine.view.mouseUp(with: event)
        }
    }
    let upDeadline = ContinuousClock.now + .seconds(2)
    while await evaluate("input.join(',').includes('up:') ? 'yes' : 'no'") != "yes", ContinuousClock.now < upDeadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    let native = try #require(await evaluate("input.join(',')"))
    #expect(native.contains("down:a:true"))
    #expect(native.contains("up:b:true"))
    #expect(!native.contains("click:a:"))
}
@Test @MainActor func nativeClickTargetsLinkAndShadowMediaControlWithoutForeground() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let window = NSWindow(contentRect: NSRect(x: 42, y: 61, width: 800, height: 640),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    defer { engine.tearDown(); window.close() }
    engine.loadHTML("""
      <!doctype html><title>native-controls</title><style>
      body{margin:0}a,#host{position:absolute;top:20px;width:100px;height:65px;display:block}
      a{left:20px;background:gray} #host{left:160px}
      </style><a id=link href=#selected>Follow</a><div id=host></div><video muted></video>
      <script>
      const root=host.attachShadow({mode:'open'});
      root.innerHTML='<button style="width:100%;height:100%"><span>Play</span></button>';
      window.record=[];
      document.getElementById('link').addEventListener('click',e=>record.push('link:'+e.isTrusted));
      root.querySelector('button').addEventListener('click',e=>record.push('media:'+e.target.tagName+':'+e.isTrusted));
      </script>
      """, baseURL: nil)
    func evaluate(_ js: String) async -> String? { try? await engine.evaluate(js) }
    func wait(_ js: String, for expected: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if await evaluate(js) == expected { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
    func localClick(_ cssX: CGFloat, _ cssY: CGFloat, zoom: CGFloat) throws {
        let point = CGPoint(x: cssX * zoom, y: cssY * zoom)
        let location = engine.view.convert(MTBrowserGeometry.localPoint(point, in: engine.view), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { engine.view.mouseDown(with: event) }
            else { engine.view.mouseUp(with: event) }
        }
    }
    try #require(await wait("document.title", for: "native-controls"))
    let fallback = await evaluate(BrowserScripts.click(at: CGPoint(x: 210, y: 52), zoomFactor: 1))
    #expect(fallback == "span")
    #expect(await evaluate("record.join(',')") == "media:SPAN:false")
    for zoom in [CGFloat(0.25), 1, 1.7, 2] {
        engine.applyZoom(zoom)
        try #require(await wait("String(Math.abs(innerWidth*\(zoom)-800)<3)", for: "true"))
        _ = await evaluate("record=[];history.replaceState(null,'','#base')")
        try localClick(210, 52, zoom: zoom)
        #expect(await wait("record.join(',')", for: "media:SPAN:true"))
        try localClick(60, 52, zoom: zoom)
        #expect(await wait("record.join(',')", for: "media:SPAN:true,link:true"))
        #expect(await evaluate("location.hash") == "#selected")
    }
}
@Test(.timeLimit(.minutes(1))) @MainActor func analogCursorConfirmHitsTrustedShadowTargetAtItsDisplayedPoint() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let content = BrowserPageContent(controller: controller, textInput: nil, onExit: {},
                                     keyboardFallback: false, submitOnInsert: true)
    let window = NSWindow(contentRect: CGRect(x: 45, y: 72, width: 800, height: 656),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    var nativeEvents: [(NSEvent.EventType, CGPoint)] = []
    WKWebEngine.debugPermitInactiveNativeClick = true
    WKWebEngine.debugObserveLocalPointerEvent = { nativeEvents.append(($0.type, $0.locationInWindow)) }
    defer {
        WKWebEngine.debugObserveLocalPointerEvent = nil
        WKWebEngine.debugPermitInactiveNativeClick = false
        controller.shutdown(); window.close()
    }
    engine.loadHTML("""
      <!doctype html><title>analog-click</title><style>
      html,body{margin:0} #host{position:absolute;left:232px;top:170px;width:32px;height:40px}
      </style><div id=host></div><script>
      const root = host.attachShadow({mode:'closed'});
      root.innerHTML = '<button id="wanted" style="width:100%;height:100%">A</button>';
      window.deliveries = [];
      root.querySelector('button').addEventListener('click', e => deliveries.push(`${e.target.id}:${e.clientX}:${e.clientY}:${e.isTrusted}`));
      document.addEventListener('click', e => { if (e.target.id !== 'host') deliveries.push('wrong'); });
      </script>
      """, baseURL: nil)
    func waitFor(_ script: String, _ value: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if (try? await engine.evaluate(script)) == value { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return false
    }
    try #require(await waitFor("document.title", "analog-click"))
    try #require(engine.view.bounds.size == CGSize(width: 800, height: 600))

    for percent in [25, 170, 200] {
        await controller.zoom(percent)
        let zoom = CGFloat(percent) / 100
        let expected = CGPoint(x: 248 * zoom, y: 188 * zoom)
        #expect(try await engine.evaluate("deliveries=[]; 'ready'") == "ready")
        let cursor = controller.presentation().cursor
        let origin = cursor.isVisible ? cursor.position : CGPoint(x: 400, y: 300)
        // Integrate actual stick samples with the same velocity curve as BrowserPageContent.tickStick;
        // do not directly set the cursor or wait for the view's asynchronous presentation stream.
        let dx = expected.x - origin.x, dy = expected.y - origin.y
        let distance = hypot(dx, dy)
        let velocity = MTBrowserGeometry.stickVelocity(x: dx / distance, y: -dy / distance)
        let frameTime = distance / (16 * hypot(velocity.dx, velocity.dy))
        #expect(frameTime <= 0.04)
        for _ in 0..<16 { controller.advanceCursor(dx: velocity.dx * frameTime, dy: velocity.dy * frameTime) }
        nativeEvents.removeAll()
        // No wait for a webpage reply between A presses.
        for _ in 0..<3 { #expect(await controller.handle(.confirm) == .clicked) }
        let immediate = nativeEvents.filter { $0.0 == .leftMouseDown || $0.0 == .leftMouseUp }
        #expect(immediate.map { $0.0 } == [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        let gotTrustedClick = await waitFor("String(deliveries.length === 3 && deliveries.every(x => x.endsWith(':true')))", "true")
        let deliveries = try #require(try await engine.evaluate("deliveries[0] || ''"))
        try #require(gotTrustedClick, "trusted WebKit target at \(percent)%: \(deliveries)")
        let fields = deliveries.split(separator: ":")
        try #require(fields.count == 4 && fields[0] == "wanted" && fields[3] == "true")
        // WebKit rounds fractional CSS coordinates on some OS/zoom combinations.
        let cssX = try #require(Int(fields[1]))
        let cssY = try #require(Int(fields[2]))
        #expect(abs(cssX - 248) <= 1 && abs(cssY - 188) <= 1, "DOM coordinates at \(percent)%: \(deliveries)")
        let ring = try #require(controller.displayedCursorPoint?())
        #expect(abs(ring.x - expected.x) < 0.001 && abs(ring.y - expected.y) < 0.001)
        let clicks = nativeEvents.filter { $0.0 == .leftMouseDown || $0.0 == .leftMouseUp }
        #expect(clicks.count == 6)
        for (_, point) in clicks {
            // Window coordinates include the 56pt browser header and flip the Y axis.
            #expect(abs(point.x - ring.x) < 0.001)
            #expect(abs(point.y - (window.contentLayoutRect.height - 56 - ring.y)) < 0.001)
        }
        // A hidden-but-still-positioned cursor (idle hide) can click on the next A.
        controller.debugSetCursor(position: expected, visible: false)
        #expect(await controller.handle(.confirm) == .clicked)
        #expect(await waitFor("String(deliveries.length)", "4"))
    }
}

@Test(arguments: ["anchor", "button", "placeholder", "svg"], [false, true]) @MainActor func controllerNativeLinkBlankNavigatesInPlaceWithoutGrantingOtherPopups(card: String, repeatPress: Bool) async throws {
    _ = NSApplication.shared
    let db = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("native-blank-\(UUID()).sqlite")
    let server = HTTPServer(port: 0, idempotencyStore: db)
    let markup: String
    switch card {
    case "placeholder": markup = "<a href='#' onclick=\"event.preventDefault();event.stopPropagation();window.open('/destination','_blank')\">Open here</a>"
    case "svg": markup = "<svg width='200' height='100'><a href='/destination' target='_blank'><rect width='200' height='100'/></a></svg>"
    case "button": markup = "<button onclick=\"window.open('/destination','_blank')\">Open here</button>"
    default: markup = "<a href=/destination target=_blank>Open here</a>"
    }
    server.route(.get, "/page") { _ in
        HTTPResponse(status: 200, body: Data("""
          <title>native-blank</title><style>body{margin:0}a,button{display:block;width:200px;height:100px}</style>
          \(markup)
          """.utf8), contentType: "text/html")
    }
    let requests = PopupRequestCounter()
    server.route(.get, "/destination") { _ in
        await requests.increment()
        try? await Task.sleep(for: .milliseconds(550))
        return HTTPResponse(status: 200, body: Data("<title>landed</title>".utf8), contentType: "text/html")
    }
    try await server.start()
    defer { Task { await server.stop() } }
    let port = try #require(server.boundPort)
    let url = try #require(URL(string: "http://127.0.0.1:\(port)/page"))
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: CGRect(x: 30, y: 30, width: 800, height: 600), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    func wait(_ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !check(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        try #require(check())
    }
    await controller.open(url)
    try await wait { engine.currentTitle == "native-blank" && !engine.isLoading }
    controller.setViewportSize(CGSize(width: 800, height: 600))
    await controller.zoom(125)
    controller.debugSetCursor(position: CGPoint(x: 80, y: 40), visible: false)
    #expect(await controller.handle(.confirm) == .ignored) // Debug gate is off; no background input.
    WKWebEngine.debugPermitInactiveNativeClick = true
    if card != "placeholder" { engine.debugTrustedClickBridgeDelay = .milliseconds(repeatPress ? 45 : 400) }
    #expect(await controller.handle(.confirm) == .clicked)
    if repeatPress {
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<4 {
            #expect(await controller.handle(.confirm) == .clicked)
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    try await wait { engine.currentURL?.path == "/destination" && engine.currentTitle == "landed" }
    #expect(await requests.count == 1)
    #expect(controller.telemetry.popupsBlocked == 0)
    _ = try? await engine.evaluate("window.open('/page','_blank'); 'attempted'")
    try await wait { controller.telemetry.popupsBlocked > 0 }
    #expect(engine.currentURL?.path == "/destination")
}
// Capture authorized main-frame navigations only; no request to the public site leaves WebKit.
@MainActor private final class BiliCardDestinationProbe: NSObject, WKNavigationDelegate {
    var requests = [URL]()
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame?.isMainFrame == true, let url = action.request.url, url.path.contains("/video/") {
            requests.append(url); decisionHandler(.cancel)
        } else { decisionHandler(.allow) }
    }
}

@Test(arguments: ["script", "default", "page", "video", "host", "noGesture"], [false, true])
@MainActor func biliDesktopCardOnePress(mode: String, bridgeLate: Bool) async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let base = URL(string: "https://www.bilibili.com/")!
    let path = "/zh-Hans/video/BV11vkXz7Er5"
    let target: String = switch mode {
    case "page": path + "/?p=2&spm_id_from=test&trackid=feed123"
    case "video": "/zh-Hans/video/BV1ZXkazLE87/?spm_id_from=test&trackid=feed123"
    case "host": "https://other.example" + path + "/?spm_id_from=test&trackid=feed123"
    default: path + "/?spm_id_from=test&trackid=feed123"
    }
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = engine.view
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    let probe = BiliCardDestinationProbe()
    engine.debugWebView.navigationDelegate = probe
    // Desktop home markup: thumbnail and title are separate anchors, the nested mask receives the click.
    engine.loadHTML("""
      <title>desktop-card-fixture</title><style>*{margin:0}.bili-video-card__mask{width:200px;height:100px}</style>
      <div class='bili-video-card is-rcmd'><div class='bili-video-card__wrap'><a id=cover class='bili-video-card__image--link' target=_blank href='\(path)'><div class='bili-video-card__image'><picture></picture><div class='bili-video-card__mask'>cover</div></div></a><h3 class='bili-video-card__info--tit'><a href='\(path)' target=_blank>title</a></h3></div></div>
      <script>const cover=document.querySelector('#cover');window.edges=[];
      cover.onmousemove=e=>{if(e.isTrusted&&!edges.includes('hover'))edges.push('hover')};
      cover.onpointerdown=e=>{edges.push('down');cover.href='\(path)?from_source=home'};
      cover.onclick=e=>{edges.push('click');cover.href='\(target)';if('\(mode)'!=='default'){e.preventDefault();window.open(cover.href,'_blank')}};</script>
      """, baseURL: base)
    let deadline = ContinuousClock.now + .seconds(4)
    while engine.currentTitle != "desktop-card-fixture", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
    try #require(engine.currentURL == base && engine.currentTitle == "desktop-card-fixture")
    engine.debugWebView.pageZoom = 1.25
    WKWebEngine.debugPermitInactiveNativeClick = true
    var delivered = [NSEvent.EventType]()
    WKWebEngine.debugObserveLocalPointerEvent = { delivered.append($0.type) }
    defer { WKWebEngine.debugObserveLocalPointerEvent = nil }
    engine.debugTrustedClickBridgeDelay = bridgeLate ? .milliseconds(100) : nil
    if mode == "noGesture" { _ = try await engine.evaluate("window.open('" + target + "','_blank');'attempted'") }
    else { #expect(engine.nativeClick(at: .init(x: 75, y: 50), allowCardPopup: true)) }
    let allowed = ["script", "default"].contains(mode)
    if allowed {
        let due = ContinuousClock.now + .seconds(2)
        while probe.requests.isEmpty, ContinuousClock.now < due { try await Task.sleep(for: .milliseconds(20)) }
    }
    try await Task.sleep(for: .milliseconds(220))
    #expect(probe.requests == (allowed ? [URL(string: target, relativeTo: base)!.absoluteURL] : []))
    if mode != "noGesture" {
        let edges = try await engine.evaluate("window.edges.join(',')")
        #expect(delivered == [.mouseMoved, .leftMouseDown, .leftMouseUp])
        #expect(edges == "down,click" || edges == "hover,down,click")
    }
}

@Test func biliCardTrackingAllowsOnlyTheSameVideoAndSemanticParameters() throws {
    let stem = "https://www.bilibili.com/video/BV11vkXz7Er5"
    let anchor = try #require(URL(string: stem + "?p=2&trackid=old&t=9#part"))
    let good = try #require(URL(string: stem + "/?trackid=new&p=2&t=9&spm_id_from=abc#part"))
    #expect(BiliCardNavigation.sameVideo(anchor, good))
    func localized(_ language: String) -> URL { URL(string: "https://www.bilibili.com/" + language + "/video/BV11vkXz7Er5")! }
    for lang in ["zh-Hans", "zh-Hant", "en"] {
        let link = localized(lang)
        #expect(BiliCardNavigation.sameVideo(link, URL(string: link.absoluteString + "/?trackid=1&spm_id_from=home")!))
    }
    #expect(!BiliCardNavigation.sameVideo(localized("zh-Hans"), localized("zh-Hant")))
    #expect(!BiliCardNavigation.sameVideo(localized("zh-Hans"), URL(string: stem)!))
    #expect(!BiliCardNavigation.sameVideo(localized("unrecognized"), localized("unrecognized")))
    for raw in [stem + "?p=3&t=9#part", stem + "?p=2&t=10#part", stem + "?p=2&t=9#other",
                stem + "?p=2&t=9&redirect=1#part", "https://user@www.bilibili.com/video/BV11vkXz7Er5?p=2&t=9#part",
                "https://www.bilibili.com.other.example/video/BV11vkXz7Er5?p=2&t=9#part"] {
        let url = try #require(URL(string: raw)); #expect(!BiliCardNavigation.sameVideo(anchor, url))
    }
}

private actor PopupRequestCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
#endif

#if M08_ISOLATED_TESTS
import Foundation
import Testing
@testable import M08Browser

/// 1006.27: Bilibili decorates a trusted link with tracking parameters between the press
/// and the site's request. Only tracking may differ; destination, path, semantic query and
/// fragment stay immutable.
@Test func trustedDestinationToleratesOnlyTrackingDecoration() throws {
    func url(_ text: String) -> URL { URL(string: text)! }
    #expect(BiliCardNavigation.isDesktop(url("https://t.bilibili.com/")))
    #expect(BiliCardNavigation.isDesktop(url("https://search.bilibili.com/all?keyword=x")))
    #expect(BiliCardNavigation.isDesktop(url("https://space.bilibili.com/12345678/dynamic")))
    #expect(!BiliCardNavigation.isDesktop(url("http://t.bilibili.com/")))
    #expect(!BiliCardNavigation.isDesktop(url("https://bilibili.com.evil.example/")))
    #expect(!BiliCardNavigation.isDesktop(url("https://t.bilibili.com:8443/")))

    #expect(BiliCardNavigation.sameTrustedDestination(url("https://live.bilibili.com/"),
                                                     url("https://live.bilibili.com/?spm_id_from=333.1007.0.0")))
    #expect(BiliCardNavigation.sameTrustedDestination(
        url("https://space.bilibili.com/12345678/dynamic"),
        url("https://space.bilibili.com/12345678/dynamic?spm_id_from=333.1365.0.0&vd_source=abc")))
    #expect(BiliCardNavigation.sameTrustedDestination(
        url("https://www.bilibili.com/video/BV1uKCxz7EpL"),
        url("https://www.bilibili.com/video/BV1uKCxz7EpL/?spm_id_from=333.1007&trackid=web")))
    #expect(BiliCardNavigation.sameTrustedDestination(
        url("https://live.bilibili.com/12345678?live_from=82002"),
        url("https://live.bilibili.com/12345678?live_from=82002&spm_id_from=333.1007")))
    #expect(BiliCardNavigation.sameTrustedDestination(
        url("https://www.example.com/page?q=1"), url("https://www.example.com/page/?q=1&spm_id_from=x")))
    // A destination only differs by tracking → same page; everything else must match.
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("https://www.bilibili.com/video/BV1uKCxz7EpL"),
        url("https://www.bilibili.com/video/BV1uKCxz7EpM")))
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("https://www.example.com/page?q=1"), url("https://www.example.com/page?q=2")))
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("https://www.example.com/page?q=1"), url("https://www.example.com/page?q=1&redirect=1")))
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("https://www.example.com/page#a"), url("https://www.example.com/page#b")))
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("http://www.example.com/page"), url("https://www.example.com/page")))
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("https://www.bilibili.com/"), url("https://m.bilibili.com/")))
    #expect(!BiliCardNavigation.sameTrustedDestination(
        url("javascript:alert(1)"), url("javascript:alert(1)?spm_id_from=x")))
}
#endif
