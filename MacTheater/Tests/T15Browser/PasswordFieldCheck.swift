import AppKit
import Foundation
import Testing
import WebKit
@testable import M08Browser

@Test @MainActor func passwordFieldUsesEmptySeedAndOnlyCommitsToOriginalFocusedField() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let web = engine.debugWebView
    let editor = engine.fieldEditor
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 480), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = web
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false; engine.tearDown(); window.close() }
    web.loadHTMLString("""
      <input id="pwd" type="password" autocomplete="current-password" value="synthetic-old" style="position:absolute;left:20px;top:20px;width:160px;height:40px">
      <input id="other" style="position:absolute;left:20px;top:150px">
      """, baseURL: URL(string: "https://example.com/"))
    let ready = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < ready {
        if await editor.run("return document.readyState === 'complete' && document.getElementById('pwd') ? 'ready' : ''", frame: nil, args: [:]) == "ready" { break }
        try await Task.sleep(for: .milliseconds(30))
    }
    var request: (WKFrameInfo, String, String, String, Bool)?
    editor.onRequest = { request = ($0, $1, $2, $3, $4) }
    func tapPassword() async throws -> (WKFrameInfo, String) {
        request = nil
        #expect(engine.nativeClick(at: CGPoint(x: 60, y: 40), editField: true))
        let deadline = ContinuousClock.now + .seconds(2)
        while request == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let (frame, token, label, initial, secure) = try #require(request)
        #expect(secure && initial.isEmpty && label == "输入网页密码")
        return (frame, token)
    }
    let (originalFrame, originalToken) = try await tapPassword()
    _ = await editor.run("document.getElementById('other').focus(); return 'ok'", frame: originalFrame, args: [:])
    #expect(await editor.run("return window.mtEditor.finish(t,v,false)", frame: originalFrame, args: ["t": originalToken, "v": "must-not-write"]) == "cancel")
    let (frame, token) = try await tapPassword()
    #expect(await editor.run("return window.mtEditor.finish(t,v,false)", frame: frame, args: ["t": token, "v": "synthetic-new"]) == "ok")
    #expect(await editor.run("return document.getElementById('pwd').value === 'synthetic-new' && document.getElementById('other').value === '' ? 'ok' : 'bad'", frame: frame, args: [:]) == "ok")
}
