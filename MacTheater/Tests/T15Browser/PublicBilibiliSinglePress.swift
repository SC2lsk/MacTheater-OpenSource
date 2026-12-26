// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Testing
@testable import M08Browser

// Opt-in online smoke check: anonymous, nonpersistent store, offscreen app-local click.
// Run once for each A regression; do not retry a failed click within a run.
@Test @MainActor func publicBilibiliVideoCardSinglePress() async throws {
    guard ProcessInfo.processInfo.environment["MT_VERIFY_PUBLIC_BILI"] == "1" else { return }
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let size = CGSize(width: 1280, height: 800)
    let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = engine.view
    window.setFrameOrigin(.init(x: -3000, y: -2000)); window.orderBack(nil)
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    await controller.open(URL(string: "https://www.bilibili.com/")!)
    controller.setViewportSize(size); await controller.zoom(125)
    let script = #"""
    (() => {for(const a of document.querySelectorAll('a[href*="/video/BV"]')) {
      const url=new URL(a.href, document.baseURI), id=url.pathname.match(/\/(?:video)\/(BV[0-9A-Za-z]+)\/?$/)?.[1];
      if(!id || url.hostname!=='www.bilibili.com')continue;
      a.scrollIntoView({block:'center',inline:'nearest',behavior:'instant'});
      const r=a.getBoundingClientRect(), x=r.left+r.width/2,y=r.top+r.height/2;
      if(r.width<40||r.height<20||x<1||y<1||x>=innerWidth-1||y>=innerHeight-1)continue;
      const target=document.elementFromPoint(x,y); if(!a.contains(target))continue;
      return [id,x,y].join('|');} return ''; })()
    """#
    let deadline = ContinuousClock.now + .seconds(30)
    var card = [Substring]()
    while ContinuousClock.now < deadline {
        if let text = try? await engine.evaluate(script), !text.isEmpty, !engine.isLoading {
            card = text.split(separator:"|"); if card.count == 3 { break }
        }
        try await Task.sleep(for: .milliseconds(200))
    }
    if card.count != 3 {
        let shape = try? await engine.evaluate("JSON.stringify({title:document.title,host:location.host,width:innerWidth,height:innerHeight,links:document.links.length,video:document.querySelectorAll('a[href*=\"/video/BV\"]').length,cards:document.querySelectorAll('.bili-video-card').length})")
        let layout = try? await engine.evaluate(#"JSON.stringify([...document.querySelectorAll('a[href*=\"/video/BV\"]')].slice(0,4).map(a=>{const r=a.getBoundingClientRect(),u=new URL(a.href,document.baseURI);return [u.hostname,u.pathname.split('/')[1],a.className,r.toJSON(),document.elementFromPoint(r.x+r.width/2,r.y+r.height/2)?.className]}))"#)
        print("BILI_PUBLIC_SHAPE", shape ?? "no document", layout ?? "no layout")
    }
    try #require(card.count == 3, "No visible hittable video card on public Bilibili homepage")
    let x = try #require(Double(card[1])), y = try #require(Double(card[2]))
    controller.debugSetCursor(position: .init(x:x*1.25, y:y*1.25), visible:true)
    WKWebEngine.debugPermitInactiveNativeClick = true
    #expect(await controller.handle(.confirm) == .clicked)
    let until = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < until {
        if engine.currentURL?.path.split(separator:"/").last == card[0] { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(engine.currentURL?.host == "www.bilibili.com" && engine.currentURL?.path.split(separator:"/").last == card[0], "One A must land on the exact selected video; blocked=\(controller.telemetry.popupsBlocked)")
}
#endif
