// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Testing
@testable import M08Browser

@Test @MainActor func controllerClickReachesScrolledSameOriginFrameButton() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let size = CGSize(width: 800, height: 640)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; controller.shutdown(); window.close() }
    controller.setViewportSize(size)
    engine.loadHTML("""
      <!doctype html><style>html,body{margin:0}body{height:1200px}
      iframe{position:absolute;left:88px;top:135px;width:120px;height:90px;border:4px solid black}</style>
      <iframe id=f srcdoc="<!doctype html><style>body{height:480px;margin:0}button{position:absolute;left:37px;top:212px;width:35px;height:22px}</style><button id=b>Hit</button>"></iframe>
      <script>
      window.record=''; f.onload=()=>{const d=f.contentDocument;
      d.addEventListener('click',e=>record=e.target.id+':'+e.clientX+':'+e.clientY+':'+(e.view===f.contentWindow));};
      </script>
      """, baseURL: nil)
    let deadline = ContinuousClock.now + .seconds(4)
    let setup = """
      (()=>{ if(!document.querySelector('iframe')?.contentDocument?.querySelector('button')) return 'wait';
        scrollTo(0,100); f.contentWindow.scrollTo(0,190);
        return f.contentDocument.elementFromPoint(50,31)?.id || 'miss'; })()
      """
    while (try? await engine.evaluate(setup)) != "b", ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(try await engine.evaluate(setup) == "b")
    controller.debugSetCursor(position: CGPoint(x: 142, y: 70), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    let clickDeadline = ContinuousClock.now + .seconds(2)
    while (try? await engine.evaluate("record")) == "", ContinuousClock.now < clickDeadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    #expect(try await engine.evaluate("record") == "b:50:31:true")
}
#endif
