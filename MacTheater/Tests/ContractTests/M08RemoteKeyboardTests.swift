// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 手机点按不呼出 Mac 屏幕键盘，改用手机文本框转发（1.3.8 缺陷一；1.4.0 密码框支持手机文本框）
//
// 覆盖真实 WKWebView 链路：
// - 手机来源（mark 后）点按普通 DOM 输入框：不呼出 dockedKeyboard、字段保持聚焦、remoteText 可写入；
//   不 mark（物理手柄/Mac 本机点击）仍按原行为呼出 onRequest/键盘。
// - 手机来源触发画布输入目标（overlay input / mth-canvas-focus）：onCanvasFocus 不呼出屏幕键盘；
//   后续手机文字/回车/退格走与屏幕键盘相同的按键通道（typeText / canvasBackspace），页面收到 keydown/keypress。
// - 安全边界：OTP/cc/readonly/number 字段即使画布目标活跃也拒绝 remoteText/回车/退格；
//   1.4.0 起 password 与 autocomplete 含 password 允许手机文本框写入（点按密码框仍不呼键盘、字段保持聚焦），
//   pressEnter 仍派发 Enter。
// - 抑制标记窗口、消费一次、导航/关页清除、显式 summonKeyboard 不消费标记。
//
// 默认 `swift test` 不定义 M08_ISOLATED_TESTS/M08_HEADLESS_WEBKIT，本文件不运行；用
// `Tests/ContractTests/M08IsolatedCheck.sh` 或注入同名编译条件运行。

#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Foundation
import Testing
import WebKit
@testable import M08Browser

// MARK: - 夹具与等待

@MainActor
private func remoteWait(_ predicate: @MainActor () -> Bool, timeout: Duration = .seconds(8)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return predicate()
}

@MainActor
private func remoteWaitAsync(_ predicate: @MainActor () async -> Bool, timeout: Duration = .seconds(8)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(30))
    }
    return await predicate()
}

/// 读取页面里某个 id 输入框的值与焦点状态。
@MainActor
private func inputState(_ engine: WKWebEngine, id: String) async -> (value: String, active: Bool, start: Int, end: Int) {
    let raw = (try? await engine.evaluate("""
    JSON.stringify((function () {
      var e = document.getElementById('\(id)');
      if (!e) return { value: '', active: false, start: -1, end: -1 };
      return { value: e.value, active: document.activeElement === e,
               start: typeof e.selectionStart === 'number' ? e.selectionStart : -1,
               end: typeof e.selectionEnd === 'number' ? e.selectionEnd : -1 };
    })())
    """)) ?? ""
    guard let data = raw.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ("", false, -1, -1)
    }
    return (object["value"] as? String ?? "",
            (object["active"] as? NSNumber)?.boolValue ?? false,
            (object["start"] as? NSNumber)?.intValue ?? -1,
            (object["end"] as? NSNumber)?.intValue ?? -1)
}

/// 读取页面记录的键盘事件（JSON 数组字符串）。
@MainActor
private func keyLog(_ engine: WKWebEngine) async -> String {
    (try? await engine.evaluate("JSON.stringify(window.__mtKeys || [])")) ?? "[]"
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
  for (const type of ["keydown", "keypress", "keyup"]) window.addEventListener(type, record(type), true);
})();
</script>
"""

/// 普通 DOM 输入框：点按中心在网页视口 (200, 104)。
private let remoteDomFixture = """
<!doctype html><title>remote-keyboard-dom</title>
<style>html,body{margin:0}#f{position:absolute;left:80px;top:80px;width:240px;height:48px}</style>
<input id="f" value="old">
<script>
window.__inputs = [];
var f = document.getElementById('f');
f.addEventListener('input', function () { window.__inputs.push(f.value); });
</script>
"""

/// Unity 风格 overlay input：输入框在画布容器内、绝对定位覆盖画布，点击命中输入框本身，
/// 会同时触发 focusin（canvasFocus 自动呼出路径）与原生 click（nativeCandidate 字段路径）。
private let remoteOverlayFixture = """
<!doctype html><title>remote-keyboard-overlay</title>
<style>html,body{margin:0;background:#111}
#unity-container{position:absolute;left:0;top:0;width:800px;height:600px}
#unity-canvas{display:block;width:800px;height:600px}
#game-field{position:absolute;left:300px;top:190px;width:200px;height:40px}</style>
<div id="unity-container"><canvas id="unity-canvas" width="800" height="600"></canvas><input id="game-field" value="old"></div>
<script>
window.__fixtureEvents = [];
var field = document.getElementById('game-field');
field.addEventListener('input', function () { window.__fixtureEvents.push('input:' + field.value); });
</script>
"""

/// 雀魂式纯画布页面：没有 DOM 输入框；点击画布由站点脚本派发 mth-canvas-focus。
private let remoteCanvasFixture = """
<!doctype html><title>remote-keyboard-canvas</title>
<style>html,body{margin:0;background:#111}
#unity-container{position:absolute;left:0;top:0;width:800px;height:600px}
#unity-canvas{display:block;width:800px;height:600px}</style>
<div id="unity-container"><canvas id="unity-canvas" width="800" height="600" tabindex="0"></canvas></div>
\(keyboardRecorder)
<script>
var canvas = document.getElementById('unity-canvas');
canvas.addEventListener('click', function () {
  document.dispatchEvent(new CustomEvent('mth-canvas-focus'));
});
</script>
"""

/// 画布页面 + 密码/受保护/不可编辑表单字段：画布目标活跃时验证密码允许写入，
/// 同时 OTP（含 type=password + one-time-code）/信用卡/number/readonly 仍不放宽。
private let remoteCanvasProtectedFixture = """
<!doctype html><title>remote-keyboard-protected</title>
<style>html,body{margin:0;background:#111}
#unity-container{position:absolute;left:0;top:0;width:800px;height:600px}
#unity-canvas{display:block;width:800px;height:600px}
input{position:absolute;left:10px;width:160px;height:26px;z-index:2}
#pw{top:10px}#otp{top:44px}#pwotp{top:78px}#cc{top:112px}#num{top:146px}#ro{top:180px}</style>
<div id="unity-container"><canvas id="unity-canvas" width="800" height="600" tabindex="0"></canvas></div>
<input id="pw" type="password" value="secret">
<input id="otp" autocomplete="one-time-code" value="123456">
<input id="pwotp" type="password" autocomplete="one-time-code" value="654321">
<input id="cc" autocomplete="cc-number" value="4111">
<input id="num" type="number" value="12">
<input id="ro" type="text" value="readonly" readonly>
\(keyboardRecorder)
<script>
window.__inputEvents = [];
for (const id of ['pw', 'otp', 'pwotp', 'cc', 'num', 'ro']) {
  document.getElementById(id).addEventListener('input', function () { window.__inputEvents.push(id); });
}
document.getElementById('unity-canvas').addEventListener('click', function () {
  document.dispatchEvent(new CustomEvent('mth-canvas-focus'));
});
</script>
"""

/// 普通 DOM 密码输入框：点按中心在网页视口 (200, 104)；记录 input/keydown(Enter)/click。
private let remotePasswordFixture = """
<!doctype html><title>remote-keyboard-password</title>
<style>html,body{margin:0}#pw{position:absolute;left:80px;top:80px;width:240px;height:48px}</style>
<input id="pw" type="password" value="old-secret">
<script>
window.__passwordEvents = [];
window.__passwordEnters = 0;
window.__passwordClicks = 0;
var pw = document.getElementById('pw');
pw.addEventListener('input', function () { window.__passwordEvents.push('input:' + pw.value); });
pw.addEventListener('keydown', function (event) { if (event.key === 'Enter') window.__passwordEnters++; });
pw.addEventListener('click', function () { window.__passwordClicks++; });
</script>
"""

/// 真实按键通道（`WKWebView.keyDown`）需要视图在可见、尽量成为 key 的窗口里；与
/// M08KeyboardTests 一样把离屏测试窗口抬到前台，测试结束后由调用方关闭。
@MainActor
private func remoteActivate(_ window: NSWindow) {
    window.orderFrontRegardless()
    window.makeKey()
    NSApp.activate(ignoringOtherApps: true)
}

/// 屏幕键盘闭包计数：docked = 网页输入框的 dockedKeyboard，secureDocked = 密码框的
/// secureDockedKeyboard，canvas = 画布/显式 summonKeyboard。
@MainActor
private final class RemoteKeyboardCounters {
    var docked = 0
    var secureDocked = 0
    var canvas = 0
    var initial: String?
}

/// 离屏窗口 + 生产 `BrowserPageContent`：屏幕键盘闭包只计数，不弹真实键盘。
@MainActor
private func makeRemotePage(html: String, title: String, dockedResult: String = "dock")
    async throws -> (engine: WKWebEngine, controller: BrowserController, window: NSWindow,
                     content: BrowserPageContent, counters: RemoteKeyboardCounters) {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let window = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 800, height: 656),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let counters = RemoteKeyboardCounters()
    let content = BrowserPageContent(controller: controller, textInput: nil, dockedKeyboard: { seed, _, _ in
        counters.docked += 1
        counters.initial = seed
        return dockedResult
    }, canvasKeyboard: { _, _, _ in
        counters.canvas += 1
        return nil
    }, secureDockedKeyboard: { _, _, _ in
        counters.secureDocked += 1
        return nil
    }, onExit: {}, keyboardFallback: false, submitOnInsert: true)
    window.contentView = content
    content.layoutSubtreeIfNeeded()
    engine.debugWebView.loadHTMLString(html, baseURL: URL(string: "https://remote-keyboard.invalid/"))
    let loaded = await remoteWaitAsync {
        let pageTitle = try? await engine.evaluate("document.title")
        let readyState = try? await engine.evaluate("document.readyState")
        return pageTitle == title && readyState == "complete"
    }
    guard loaded else {
        controller.shutdown(); window.close()
        throw CancellationError()
    }
    _ = await remoteWait { controller.onSummonKeyboard != nil }
    return (engine, controller, window, content, counters)
}

// MARK: - 1. 手机点按普通 DOM 输入框：不呼出屏幕键盘，remoteText 可写入

@Test(.timeLimit(.minutes(2))) @MainActor func phoneTapOnDomInputSuppressesDockAndForwardsRemoteText() async throws {
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false }
    let fixture = try await makeRemotePage(html: remoteDomFixture, title: "remote-keyboard-dom")
    let engine = fixture.engine, controller = fixture.controller, window = fixture.window
    let content = fixture.content
    defer { controller.shutdown(); window.close() }

    // 手机点按：先 mark，再按手机 tap（MTBrowserPage.tap → controller.tap → 光标定位 → A）。
    controller.noteRemoteInteraction()
    let viewportPoint = CGPoint(x: 200, y: 104) // #f 中心
    let windowPoint = CGPoint(x: viewportPoint.x, y: content.bounds.height - 56 - viewportPoint.y)
    _ = await controller.tap(atWindowPoint: windowPoint, in: window)

    // 字段被聚焦；没有呼出 dockedKeyboard/canvasKeyboard；mtEditor 的 current 已被 finish(null) 清理。
    #expect(await remoteWaitAsync { await inputState(engine, id: "f").active })
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.counters.docked == 0, "手机点按 DOM 输入框不应呼出 Mac 屏幕键盘")
    #expect(fixture.counters.canvas == 0)
    #expect(fixture.counters.initial == nil)

    // 手机文本框转发：与屏幕键盘整段提交不同，remoteText 在光标处插入/退格。
    _ = try await engine.evaluate("var e=document.getElementById('f'); e.setSelectionRange(3,3); 'ok'")
    #expect(await controller.handle(.remoteText("hi", backspaces: 1)) == .textInserted)
    let inserted = await inputState(engine, id: "f")
    #expect(inserted.value == "olhi")
    #expect(inserted.start == 4 && inserted.end == 4)
    #expect(inserted.active)
    #expect(try await engine.evaluate("JSON.stringify(window.__inputs)") == "[\"olhi\"]")

    // 不 mark（物理手柄 A / Mac 本机点击来源）：仍按原行为走 onRequest → dockedKeyboard。
    // 同时证明上一步确实清理了 mtEditor 的 current，否则第二次 tap 不会再次上报 onRequest。
    controller.debugSetCursor(position: viewportPoint, visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    #expect(await remoteWait { fixture.counters.docked == 1 }, "物理来源仍应触发 onRequest/屏幕键盘")
    #expect(await remoteWaitAsync { await inputState(engine, id: "f").value == "dock" })
    #expect(fixture.counters.initial == "olhi")
    #expect(fixture.counters.canvas == 0)
}

// MARK: - 2. 手机点按 Unity overlay 输入框：不呼出屏幕键盘，remoteText 直接写入字段

@Test(.timeLimit(.minutes(2))) @MainActor func phoneTapOnOverlayInputSuppressesDockAndForwardsIntoField() async throws {
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false }
    let fixture = try await makeRemotePage(html: remoteOverlayFixture, title: "remote-keyboard-overlay")
    let engine = fixture.engine, controller = fixture.controller, window = fixture.window
    let content = fixture.content
    defer { controller.shutdown(); window.close() }

    // 点按覆盖在画布上的真实 input（视口 (400, 210)）：focusin 与 click 都会发生。
    controller.noteRemoteInteraction()
    let viewportPoint = CGPoint(x: 400, y: 210)
    let windowPoint = CGPoint(x: viewportPoint.x, y: content.bounds.height - 56 - viewportPoint.y)
    _ = await controller.tap(atWindowPoint: windowPoint, in: window)

    #expect(await remoteWaitAsync { await inputState(engine, id: "game-field").active })
    try await Task.sleep(for: .milliseconds(350))
    // 一次手机点按只应产生一次抑制：无论 canvasFocus 还是 onRequest 先到，都不能呼出屏幕键盘。
    #expect(fixture.counters.canvas == 0, "手机点按 overlay 输入框不应呼出画布键盘")
    #expect(fixture.counters.docked == 0, "手机点按 overlay 输入框不应呼出 docked 键盘")

    // overlay 输入框是 DOM 可编辑元素：手机文字走既有 remoteText 写入字段，而不是类型按键兜底。
    _ = try await engine.evaluate("var e=document.getElementById('game-field'); e.setSelectionRange(3,3); 'ok'")
    #expect(await controller.handle(.remoteText("ab", backspaces: 1)) == .textInserted)
    let state = await inputState(engine, id: "game-field")
    #expect(state.value == "olab")
    #expect(state.active)
    #expect(try await engine.evaluate("JSON.stringify(window.__fixtureEvents)") == "[\"input:olab\"]")
    #expect(fixture.counters.canvas == 0)
    #expect(fixture.counters.docked == 0)
}

// MARK: - 3. 手机点按纯画布：不呼出屏幕键盘，文字/回车/退格走 typeText 按键通道

@Test(.timeLimit(.minutes(2))) @MainActor func phoneCanvasFocusSuppressesDockAndForwardsKeysThroughTypeText() async throws {
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false }
    let fixture = try await makeRemotePage(html: remoteCanvasFixture, title: "remote-keyboard-canvas")
    let engine = fixture.engine, controller = fixture.controller, window = fixture.window
    defer { controller.shutdown(); window.close() }
    // 真实按键通道（WKWebView.keyDown）需要视图在可见窗口里；与 M08KeyboardTests 一样让窗口
    // 尽量成为 key（拿不到 key window 时也会直接向 WebView 派发 NSEvent）。
    remoteActivate(window)
    let content = fixture.content
    content.layoutSubtreeIfNeeded()

    // 手机点按画布输入区：站点脚本派发 mth-canvas-focus → onCanvasFocus。
    controller.noteRemoteInteraction()
    controller.debugSetCursor(position: CGPoint(x: 400, y: 300), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    #expect(await remoteWait { controller.isRemoteCanvasTargetActive }, "手机画布焦点应记录画布输入目标")
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.counters.canvas == 0, "手机来源 canvasFocus 不应呼出屏幕键盘")
    #expect(fixture.counters.docked == 0)
    let activeTag = (try? await engine.evaluate("document.activeElement ? document.activeElement.tagName : ''")) ?? ""
    #expect(activeTag == "CANVAS" || activeTag == "BODY", "焦点应在画布/页面本身，实际 \(activeTag)")

    // 手机文字：remoteText 判定不可编辑 → 画布目标活跃且焦点非表单元素 → typeText 真实按键通道。
    #expect(await controller.handle(.remoteText("a1", backspaces: 0)) == .textInserted)
    #expect(await remoteWaitAsync { (await keyLog(engine)).contains("keyup:1:") })
    let textLog = await keyLog(engine)
    #expect(textLog.contains("keydown:a:65:0:"))
    #expect(textLog.contains("keypress:a:97:97:"))
    #expect(textLog.contains("keydown:1:49:0:"))
    #expect(textLog.contains("keypress:1:49:49:"))
    #expect(fixture.counters.canvas == 0)

    // 手机回车：pressEnter 对画布返回 not-editable → typeText("\r") 按 Return 虚拟键码 36 发送。
    #expect(await controller.handle(.pressEnter) == .textInserted)
    #expect(await remoteWaitAsync { (await keyLog(engine)).contains("keyup:Enter:") }, "画布回车应产生真实 Enter 按键事件")
    let enterLog = await keyLog(engine)
    #expect(enterLog.contains("keydown:Enter:13:0:"))
    #expect(enterLog.contains("keypress:Enter:13:13:"))

    // 手机退格：走与屏幕键盘删除相同的 canvasBackspace 通道（不经过 DOM 表单）。
    #expect(await controller.handle(.remoteText("", backspaces: 1)) == .textInserted)
    #expect(await remoteWaitAsync { (await keyLog(engine)).contains("keydown:Backspace:8:0:8") },
            "画布退格应产生 Backspace 按键事件")
    #expect(fixture.counters.canvas == 0)
    #expect(fixture.counters.docked == 0)
}

// MARK: - 4. 1.4.0 密码框支持手机文本框转发（点按密码框不呼键盘、remoteText/退格/回车可写入）

@Test(.timeLimit(.minutes(2))) @MainActor func phoneTapOnPasswordFieldSuppressesDockAndForwardsRemoteText() async throws {
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false }
    let fixture = try await makeRemotePage(html: remotePasswordFixture, title: "remote-keyboard-password")
    let engine = fixture.engine, controller = fixture.controller, window = fixture.window
    let content = fixture.content
    defer { controller.shutdown(); window.close() }

    // 手机点按密码框：mark → tap。仍不呼出 Mac 屏幕键盘；字段保持聚焦，后续由手机文本框转发。
    controller.noteRemoteInteraction()
    let viewportPoint = CGPoint(x: 200, y: 104) // #pw 中心
    let windowPoint = CGPoint(x: viewportPoint.x, y: content.bounds.height - 56 - viewportPoint.y)
    _ = await controller.tap(atWindowPoint: windowPoint, in: window)
    #expect(await remoteWaitAsync { await inputState(engine, id: "pw").active })
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.counters.docked == 0, "手机点按密码框不应呼出 Mac 屏幕键盘")
    #expect(fixture.counters.secureDocked == 0, "手机点按密码框不应呼出 secure 屏幕键盘")
    #expect(fixture.counters.canvas == 0)
    #expect(fixture.counters.initial == nil)

    // 手机文本框写入密码（1.4.0 用户要求）：光标处插入、退格、选区替换与普通 input 一致。
    _ = try await engine.evaluate("var e=document.getElementById('pw'); e.setSelectionRange(10,10); 'ok'")
    #expect(await controller.handle(.remoteText("NEW", backspaces: 0)) == .textInserted)
    var state = await inputState(engine, id: "pw")
    #expect(state.value == "old-secretNEW")
    #expect(state.start == 13 && state.end == 13)
    #expect(state.active)

    #expect(await controller.handle(.remoteText("", backspaces: 2)) == .textInserted)
    state = await inputState(engine, id: "pw")
    #expect(state.value == "old-secretN")
    #expect(state.active)

    _ = try await engine.evaluate("var e=document.getElementById('pw'); e.value='abcdef'; e.setSelectionRange(2,4); 'ok'")
    #expect(await controller.handle(.remoteText("Z", backspaces: 0)) == .textInserted)
    state = await inputState(engine, id: "pw")
    #expect(state.value == "abZef")
    #expect(state.start == 3 && state.end == 3)
    #expect(try await engine.evaluate("JSON.stringify(window.__passwordEvents)") == "[\"input:old-secretNEW\",\"input:old-secretN\",\"input:abZef\"]")

    // 密码框上手机回车：pressEnter 仍派发 Enter，不触发 click。
    let clicksBeforeEnter = try await engine.evaluate("String(window.__passwordClicks)")
    #expect(await controller.handle(.pressEnter) == .textInserted)
    #expect(await remoteWaitAsync { (try? await engine.evaluate("String(window.__passwordEnters)")) == "1" })
    #expect(try await engine.evaluate("String(window.__passwordClicks)") == clicksBeforeEnter)
    #expect(fixture.counters.docked == 0)
    #expect(fixture.counters.secureDocked == 0, "手机回车不应呼出 secure 屏幕键盘")
    #expect(fixture.counters.canvas == 0)
}

// MARK: - 5. 画布目标活跃时仍不放宽 OTP/cc/number/readonly 安全边界（1.4.0：password 允许）

@Test(.timeLimit(.minutes(2))) @MainActor func phoneCanvasTargetStillRejectsProtectedFields() async throws {
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false }
    let fixture = try await makeRemotePage(html: remoteCanvasProtectedFixture, title: "remote-keyboard-protected")
    let engine = fixture.engine, controller = fixture.controller, window = fixture.window
    defer { controller.shutdown(); window.close() }
    remoteActivate(window)

    // 先让手机点按落在画布上，激活“手机画布输入目标”。
    controller.noteRemoteInteraction()
    controller.debugSetCursor(position: CGPoint(x: 400, y: 320), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)
    #expect(await remoteWait { controller.isRemoteCanvasTargetActive })
    #expect(fixture.counters.canvas == 0)
    let baselineKeys = await keyLog(engine)

    // 1.4.0：密码框允许手机文本框写入（画布目标活跃时也不拒绝），且不产生真实按键/退格事件。
    _ = try? await engine.evaluate("var e=document.getElementById('pw'); e.focus(); e.setSelectionRange(6,6); 'ok'")
    #expect(await remoteWaitAsync { await inputState(engine, id: "pw").active })
    #expect(await controller.handle(.remoteText("ss", backspaces: 0)) == .textInserted)
    let passwordState = await inputState(engine, id: "pw")
    #expect(passwordState.value == "secretss")
    #expect(passwordState.start == 8 && passwordState.end == 8)
    #expect(try await engine.evaluate("JSON.stringify(window.__inputEvents)") == "[\"pw\"]")
    _ = try? await engine.evaluate("window.__inputEvents = []; 'ok'")

    for (id, secret) in [("otp", "123456"), ("pwotp", "654321"), ("cc", "4111"), ("num", "12"), ("ro", "readonly")] {
        _ = try? await engine.evaluate("document.getElementById('\(id)').focus(); 'ok'")
        #expect(await remoteWaitAsync { await inputState(engine, id: id).active })
        #expect(await controller.handle(.remoteText("X", backspaces: 0)) == .ignored,
                "\(id) 字段不得被画布兜底写入")
        #expect(await controller.handle(.remoteText("", backspaces: 1)) == .ignored,
                "\(id) 字段不得被画布兜底退格")
        if id == "ro" {
            // readonly 的 pressEnter 在既有脚本中返回 not-editable；画布兜底不得绕过。
            #expect(await controller.handle(.pressEnter) == .ignored)
        }
        let state = await inputState(engine, id: id)
        #expect(state.value == secret, "\(id) 字段值不应变化")
        #expect(try await engine.evaluate("JSON.stringify(window.__inputEvents)") == "[]")
    }
    // 被拒绝的输入不应产生任何真实按键或退格事件。
    #expect(await keyLog(engine) == baselineKeys)

    // 安全边界只在焦点落回画布/页面本身时让位：此时画布兜底仍可用。
    _ = try? await engine.evaluate("document.activeElement && document.activeElement.blur(); 'ok'")
    #expect(await remoteWaitAsync { await inputState(engine, id: "ro").active == false })
    #expect(await controller.handle(.remoteText("z", backspaces: 0)) == .textInserted)
    #expect(await remoteWaitAsync { (await keyLog(engine)).contains("keydown:z:90:0:") })
    #expect(fixture.counters.canvas == 0)
}

// MARK: - 6. 抑制语义：一次消费 / 2s 窗口 / 导航与关页清除 / 显式屏幕键盘不消费

@Test(.timeLimit(.minutes(1))) @MainActor func remoteMarkLifecycleConsumesOnceAndClearsOnNavigation() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    defer { controller.shutdown() }

    // 无标记：不抑制；画布目标未激活时手机文字/回车不改走按键兜底。
    #expect(!controller.consumeRemoteKeyboardSuppression())
    #expect(!controller.isRemoteCanvasTargetActive)
    #expect(await controller.handle(.remoteText("x", backspaces: 0)) == .ignored)
    #expect(await controller.handle(.pressEnter) == .ignored)

    // mark：2s 窗口内只抑制一次；消费后同一窗口内不再抑制（不误伤随后的物理输入）。
    controller.noteRemoteCanvasTarget()
    #expect(controller.isRemoteCanvasTargetActive)
    controller.noteRemoteInteraction()
    #expect(!controller.isRemoteCanvasTargetActive, "noteRemoteInteraction() 应清除旧的画布输入目标")
    #expect(controller.consumeRemoteKeyboardSuppression())
    #expect(!controller.consumeRemoteKeyboardSuppression())

    // 超过 2s 窗口：标记失效。
    controller.noteRemoteInteraction()
    try await Task.sleep(for: .milliseconds(2150))
    #expect(!controller.consumeRemoteKeyboardSuppression(), "超过约 2s 窗口后不再抑制")

    // 用户导航（回首页）清除画布目标。
    controller.noteRemoteCanvasTarget()
    #expect(controller.isRemoteCanvasTargetActive)
    controller.openHome()
    #expect(!controller.isRemoteCanvasTargetActive)

    // 页面导航开始（didStartProvisionalNavigation → .started）清除画布目标。
    controller.noteRemoteCanvasTarget()
    #expect(controller.isRemoteCanvasTargetActive)
    engine.loadHTML("<!doctype html><title>remote-keyboard-nav</title><body>nav</body>", baseURL: nil)
    #expect(await remoteWait { !controller.isRemoteCanvasTargetActive }, "导航开始应清除画布输入目标")
    try #require(await remoteWaitAsync { (try? await engine.evaluate("document.title")) == "remote-keyboard-nav" })

    // 关闭网页（closePage）清除画布目标。
    controller.noteRemoteCanvasTarget()
    #expect(controller.isRemoteCanvasTargetActive)
    controller.closePage()
    #expect(!controller.isRemoteCanvasTargetActive)
}

@Test(.timeLimit(.minutes(2))) @MainActor func explicitSummonKeyboardStillWorksAndLeavesRemoteMarkForNextTap() async throws {
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer { WKWebEngine.debugPermitInactiveNativeClick = false }
    let fixture = try await makeRemotePage(html: remoteDomFixture, title: "remote-keyboard-dom")
    let engine = fixture.engine, controller = fixture.controller, window = fixture.window
    let content = fixture.content
    defer { controller.shutdown(); window.close() }

    // 快捷菜单「呼出屏幕键盘」/ L3 走 BrowserView.summonKeyboard：不消费手机标记，仍正常呼出。
    controller.noteRemoteInteraction()
    await controller.onSummonKeyboard?()
    #expect(fixture.counters.canvas == 1, "显式 summonKeyboard 仍应呼出屏幕键盘，不因手机标记失效")
    #expect(fixture.counters.docked == 0)
    try await Task.sleep(for: .milliseconds(200))

    // 标记未被 explicit summon 消费：紧接着的手机点按仍被抑制。
    let viewportPoint = CGPoint(x: 200, y: 104)
    let windowPoint = CGPoint(x: viewportPoint.x, y: content.bounds.height - 56 - viewportPoint.y)
    _ = await controller.tap(atWindowPoint: windowPoint, in: window)
    #expect(await remoteWaitAsync { await inputState(engine, id: "f").active })
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.counters.docked == 0, "显式呼出屏幕键盘不应消费手机标记")
    #expect(fixture.counters.canvas == 1)

    // 手机文字仍可写入聚焦字段。
    _ = try await engine.evaluate("var e=document.getElementById('f'); e.setSelectionRange(3,3); 'ok'")
    #expect(await controller.handle(.remoteText("ok", backspaces: 0)) == .textInserted)
    let state = await inputState(engine, id: "f")
    #expect(state.value == "oldok")
    #expect(state.active)
}
#endif
