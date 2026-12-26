// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Testing
@testable import M08Browser

@Test @MainActor func focusOnPartiallyCoveredButtonAtFiveX() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let viewport = CGSize(width: 800, height: 600)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: viewport),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    controller.setViewportSize(viewport)
    await controller.zoom(500)
    // Never order this isolated window front. At 500%, the raw center of the
    // wide button is behind the cover, but its left-hand strip is clickable.
    engine.loadHTML("""
      <!doctype html><title>focus-clip</title><style>
      body{margin:0} #target{position:fixed;left:0;top:0;width:300px;height:160px}
      #cover{position:fixed;left:60px;right:0;top:0;bottom:0;background:black}
      </style><button id=target>Target</button><div id=cover></div>
      <script>window.last='';document.addEventListener('click',e=>window.last=e.target.id+':'+e.isTrusted)</script>
      """, baseURL: nil)
    let deadline = ContinuousClock.now + .seconds(3)
    while (try? await engine.evaluate("document.title")) != "focus-clip", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(try await engine.evaluate("document.title") == "focus-clip")
    #expect(await controller.handle(.focus(.right)) == .focusMoved)
    #expect(controller.presentation().cursor.position.x < 300)
    #expect(await controller.handle(.confirm) == .clicked)
    let clickDeadline = ContinuousClock.now + .seconds(3)
    while (try? await engine.evaluate("window.last")) != "target:true", ContinuousClock.now < clickDeadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    #expect(try await engine.evaluate("window.last") == "target:true")
}
#endif
