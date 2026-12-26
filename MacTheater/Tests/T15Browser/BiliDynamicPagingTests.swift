// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Testing
@testable import M08Browser

@Test(arguments: ["www.bilibili.com", "www.bilibili.com.example"])
@MainActor func triggerPagesOnlyVisibleBiliDynamicFeed(host: String) async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = engine.view
    defer { controller.shutdown(); window.close() }
    let base = try #require(URL(string: "https://\(host)/"))
    engine.loadHTML("""
      <!doctype html><title>header-dynamic-fixture</title>
      <style>*{margin:0}body{height:3200px}#popover{position:fixed;top:20px;left:100px;width:370px;z-index:3}
      .header-tabs-panel__content{height:172px;overflow-y:auto;overscroll-behavior:none}.items{height:688px}</style>
      <div class="dynamic-entry"><div id="popover"><div class="dynamic-panel-popover">
      <div id="biliHeaderDynScrollCon" class="header-tabs-panel__content"><div class="header-content-panel items">动态</div></div>
      </div></div></div>
      <script>window.list=document.getElementById('biliHeaderDynScrollCon');window.pop=document.getElementById('popover');
      window.bgCalls=0;const pageBy=window.scrollBy.bind(window);window.scrollBy=(o)=>{bgCalls++;pageBy({...o,behavior:'instant'})};</script>
      """, baseURL: base)
    let due = ContinuousClock.now + .seconds(5)
    while engine.currentTitle != "header-dynamic-fixture" && ContinuousClock.now < due { try await Task.sleep(for: .milliseconds(15)) }
    try #require(engine.currentTitle == "header-dynamic-fixture" && engine.currentURL == base)
    controller.setViewportSize(.init(width: 800, height: 600))
    func state() async throws -> String? { try await engine.evaluate("[list.scrollTop,scrollY,bgCalls].join(':')") }
    if host != "www.bilibili.com" {
        #expect(!BiliDynamicPaging.supports(base)); _ = await controller.handle(.triggerPage(.down))
        #expect(try await engine.evaluate("String(list.scrollTop===0 && scrollY>0 && bgCalls===1)") == "true"); return
    }
    #expect(BiliDynamicPaging.supports(base))
    _ = await controller.handle(.triggerPage(.up)); #expect(try await state() == "0:0:0")
    _ = await controller.handle(.triggerPage(.down)); #expect(try await state() == "172:0:0")
    _ = await controller.handle(.triggerPage(.up)); #expect(try await state() == "0:0:0")
    for _ in 0..<5 { _ = await controller.handle(.triggerPage(.down)) }
    #expect(try await state() == "516:0:0") // clamp at bottom, never scroll body
    _ = try await engine.evaluate("document.querySelector('.items').style.height='20px'; 'ok'")
    _ = await controller.handle(.triggerPage(.down)); #expect(try await state() == "0:0:0")
    _ = await controller.handle(.scroll(.down)) // regular scroll still targets the document
    #expect(try await engine.evaluate("String(bgCalls===1 && scrollY>0)") == "true")
    for hide in ["display:none", "visibility:hidden", "opacity:0", "transform:translateX(-100vw)"] {
        _ = try await engine.evaluate("pop.style.cssText='\(hide)';window.scrollTo(0,0);window.bgCalls=0; 'ok'")
        _ = await controller.handle(.triggerPage(.down))
        #expect(try await engine.evaluate("String(bgCalls===1 && scrollY>0 && list.scrollTop===0)") == "true", "hidden ancestor: \(hide)")
    }
}
#endif
