// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation
import WebKit
import Testing
@testable import M08Browser

#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
@MainActor private func remoteTextWebView(_ html: String, title: String) async throws -> WKWebView {
    _ = NSApplication.shared
    let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
    web.loadHTMLString(html, baseURL: URL(string: "https://remote-text.invalid/"))
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        let pageTitle = try await web.evaluateJavaScript("document.title") as? String
        let readyState = try await web.evaluateJavaScript("document.readyState") as? String
        if pageTitle == title && readyState == "complete" { return web }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw CancellationError()
}

@MainActor private func resetTextEvents(_ web: WKWebView) async throws {
    _ = try await web.evaluateJavaScript("window.__events = []; window.__topEvents = []; 'ok'")
}

@MainActor private func textEvents(_ web: WKWebView, _ key: String = "__events") async throws -> [String] {
    try await web.evaluateJavaScript("window.\(key)") as? [String] ?? []
}

@MainActor private func fieldState(_ web: WKWebView, document: String = "document",
                                   id: String) async throws -> (value: String, start: Int, end: Int) {
    let raw = try await web.evaluateJavaScript("""
    JSON.stringify((function () {
      var d = \(document), e = d.getElementById('\(id)');
      return { value: e.value, start: e.selectionStart, end: e.selectionEnd };
    })())
    """)
    guard let data = (raw as? String)?.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ("", -1, -1) }
    return (object["value"] as? String ?? "",
            (object["start"] as? NSNumber)?.intValue ?? -1,
            (object["end"] as? NSNumber)?.intValue ?? -1)
}

@MainActor private func editableState(_ web: WKWebView, document: String = "document",
                                      id: String) async throws -> (text: String, collapsed: Bool, caret: Int) {
    let raw = try await web.evaluateJavaScript("""
    JSON.stringify((function () {
      var d = \(document), e = d.getElementById('\(id)'), s = d.getSelection();
      var r = s && s.rangeCount ? s.getRangeAt(0) : null;
      return { text: e.textContent, collapsed: r ? r.collapsed : false, caret: r ? r.startOffset : -1 };
    })())
    """)
    guard let data = (raw as? String)?.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ("", false, -1) }
    return (object["text"] as? String ?? "",
            (object["collapsed"] as? NSNumber)?.boolValue ?? false,
            (object["caret"] as? NSNumber)?.intValue ?? -1)
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteTextInsertsAtSelectionAndDeletesBackward() async throws {
    let web = try await remoteTextWebView(#"""
    <title>text</title>
    <input id="f" value="old"><input id="sel" value="abcdef"><input id="del" value="abcdef">
    <input id="emoji" value="a😀12">
    <input id="otp" autocomplete="one-time-code" value="123456">
    <input id="num" type="number" value="12">
    <input id="ro" type="text" value="readonly" readonly>
    <script>
    window.__events = [];
    for (const type of ["beforeinput", "input", "change"]) {
      document.addEventListener(type, function (event) {
        window.__events.push(type + ":" + (event.target.id || event.target.tagName) + ":" +
          (event.inputType || "") + ":" + (event.data === null ? "null" : event.data));
      }, true);
    }
    </script>
    """#, title: "text")
    _ = try await web.evaluateJavaScript("var f=document.getElementById('f'); f.focus(); f.setSelectionRange(3,3); 'ok'")
    try await resetTextEvents(web)
    let inserted = try await web.evaluateJavaScript(BrowserScripts.remoteText("X", backspaces: 0))
    #expect(inserted as? String == "input")
    var fState = try await fieldState(web, id: "f")
    #expect(fState.value == "oldX")
    // 每次输入恰好 1× beforeinput + 1× input；不派发 change。
    var events = try await textEvents(web)
    #expect(events == ["beforeinput:f:insertText:X", "input:f:insertText:X"])
    try await resetTextEvents(web)
    let deleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(deleted as? String == "input")
    fState = try await fieldState(web, id: "f")
    #expect(fState.value == "old")
    events = try await textEvents(web)
    #expect(events == ["beforeinput:f:deleteContentBackward:null", "input:f:deleteContentBackward:null"])

    // 选区 2..4 + 退格 1：只删选区得 "abef"（旧行为 "aef" 多删了光标前 1 个字符）。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('sel'); e.focus(); e.setSelectionRange(2,4); 'ok'")
    try await resetTextEvents(web)
    let selectionDeleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(selectionDeleted as? String == "input")
    let selAfterDelete = try await fieldState(web, id: "sel")
    #expect(selAfterDelete.value == "abef")
    #expect(selAfterDelete.start == 2 && selAfterDelete.end == 2)
    events = try await textEvents(web)
    #expect(events == ["beforeinput:sel:deleteContentBackward:null", "input:sel:deleteContentBackward:null"])

    // 有选区时插入文本：替换选区（保持 insert/replace 语义）。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('sel'); e.value='abcdef'; e.focus(); e.setSelectionRange(2,4); 'ok'")
    try await resetTextEvents(web)
    let selectionReplaced = try await web.evaluateJavaScript(BrowserScripts.remoteText("Z", backspaces: 0))
    #expect(selectionReplaced as? String == "input")
    let selAfterReplace = try await fieldState(web, id: "sel")
    #expect(selAfterReplace.value == "abZef")
    #expect(selAfterReplace.start == 3 && selAfterReplace.end == 3)

    // 无选区：退格 N 才删光标前 N 个字符。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('del'); e.focus(); e.setSelectionRange(6,6); 'ok'")
    try await resetTextEvents(web)
    let deletedThree = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 3))
    #expect(deletedThree as? String == "input")
    var delState = try await fieldState(web, id: "del")
    #expect(delState.value == "abc")
    #expect(delState.start == 3 && delState.end == 3)
    events = try await textEvents(web)
    #expect(events == ["beforeinput:del:deleteContentBackward:null", "input:del:deleteContentBackward:null"])

    _ = try await web.evaluateJavaScript("var e=document.getElementById('del'); e.value='abcdef'; e.focus(); e.setSelectionRange(4,4); 'ok'")
    try await resetTextEvents(web)
    let deletedMiddle = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 2))
    #expect(deletedMiddle as? String == "input")
    delState = try await fieldState(web, id: "del")
    #expect(delState.value == "abef")
    #expect(delState.start == 2 && delState.end == 2)

    _ = try await web.evaluateJavaScript("var e=document.getElementById('del'); e.value='abc'; e.focus(); e.setSelectionRange(1,1); 'ok'")
    let deletedBeyondStart = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 5))
    #expect(deletedBeyondStart as? String == "input")
    delState = try await fieldState(web, id: "del")
    #expect(delState.value == "bc")
    #expect(delState.start == 0 && delState.end == 0)

    // 无选区退格 1（光标在中间）。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('del'); e.value='abcdef'; e.focus(); e.setSelectionRange(3,3); 'ok'")
    let deletedOne = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(deletedOne as? String == "input")
    delState = try await fieldState(web, id: "del")
    #expect(delState.value == "abdef")

    // 退格按用户可见字符计数：不得把 emoji 代理对拆成半个。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('emoji'); e.focus(); e.setSelectionRange(5,5); 'ok'")
    let emojiDeleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 2))
    #expect(emojiDeleted as? String == "input")
    var emojiState = try await fieldState(web, id: "emoji")
    #expect(emojiState.value == "a😀")
    #expect(emojiState.start == 3 && emojiState.end == 3)
    let emojiDeletedAgain = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(emojiDeletedAgain as? String == "input")
    emojiState = try await fieldState(web, id: "emoji")
    #expect(emojiState.value == "a")
    #expect(emojiState.start == 1 && emojiState.end == 1)

    // OTP / number / readonly 仍拒绝，且不派发任何事件。
    // （1.4.0 起 password 允许手机文本框写入/退格，见 remoteTextEditsPasswordFieldsAndKeepsProtectedFieldsRejected。）
    _ = try await web.evaluateJavaScript("var e=document.getElementById('otp'); e.focus(); e.setSelectionRange(6,6); 'ok'")
    try await resetTextEvents(web)
    let otpInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("9", backspaces: 0))
    #expect(otpInsert as? String == "not-editable")
    let otpState = try await fieldState(web, id: "otp")
    #expect(otpState.value == "123456")
    #expect(try await textEvents(web).isEmpty)

    _ = try await web.evaluateJavaScript("var e=document.getElementById('num'); e.focus(); 'ok'")
    try await resetTextEvents(web)
    let numberInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("3", backspaces: 0))
    #expect(numberInsert as? String == "not-editable")
    let numberState = try await fieldState(web, id: "num")
    #expect(numberState.value == "12")
    #expect(try await textEvents(web).isEmpty)

    _ = try await web.evaluateJavaScript("var e=document.getElementById('ro'); e.focus(); e.setSelectionRange(8,8); 'ok'")
    try await resetTextEvents(web)
    let readonlyInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("X", backspaces: 0))
    #expect(readonlyInsert as? String == "not-editable")
    let readonlyState = try await fieldState(web, id: "ro")
    #expect(readonlyState.value == "readonly")
    #expect(try await textEvents(web).isEmpty)
}

// MARK: - 1.4.0：密码框支持手机文本框转发（用户要求「密码也能直接走手机文本框」）

@Test(.timeLimit(.minutes(1))) @MainActor func remoteTextEditsPasswordFieldsAndKeepsProtectedFieldsRejected() async throws {
    let web = try await remoteTextWebView(#"""
    <title>password</title>
    <input id="pw" type="password" value="old-secret">
    <input id="pwauto" type="text" autocomplete="current-password" value="abc">
    <input id="pwnew" type="password" autocomplete="new-password" value="">
    <input id="otp" autocomplete="one-time-code" value="123456">
    <input id="otp-pw" type="password" autocomplete="one-time-code" value="654321">
    <input id="cc" autocomplete="cc-number" value="4111">
    <input id="num" type="number" value="12">
    <input id="ro" type="text" value="readonly" readonly>
    <script>
    window.__events = [];
    window.__enters = 0;
    window.__clicks = 0;
    for (const type of ["beforeinput", "input", "change"]) {
      document.addEventListener(type, function (event) {
        window.__events.push(type + ":" + (event.target.id || event.target.tagName) + ":" +
          (event.inputType || "") + ":" + (event.data === null ? "null" : event.data));
      }, true);
    }
    document.getElementById("pw").addEventListener("keydown", function (event) {
      if (event.key === "Enter") window.__enters++;
    });
    document.getElementById("pw").addEventListener("click", function () { window.__clicks++; });
    </script>
    """#, title: "password")

    // 1) type=password：在光标处插入，行为与普通 input 一致（beforeinput + input，不派发 change）。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('pw'); e.focus(); e.setSelectionRange(10,10); 'ok'")
    try await resetTextEvents(web)
    let passwordInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("NEW", backspaces: 0))
    #expect(passwordInsert as? String == "input")
    var passwordState = try await fieldState(web, id: "pw")
    #expect(passwordState.value == "old-secretNEW")
    #expect(passwordState.start == 13 && passwordState.end == 13)
    #expect(try await textEvents(web) == ["beforeinput:pw:insertText:NEW", "input:pw:insertText:NEW"])

    // 2) 密码框退格：无选区删光标前 1 个字符。
    try await resetTextEvents(web)
    let passwordBackspace = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(passwordBackspace as? String == "input")
    passwordState = try await fieldState(web, id: "pw")
    #expect(passwordState.value == "old-secretNE")
    #expect(passwordState.start == 12 && passwordState.end == 12)
    #expect(try await textEvents(web) == ["beforeinput:pw:deleteContentBackward:null", "input:pw:deleteContentBackward:null"])

    // 3) 密码框选区替换与选区退格：与普通 input 一致。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('pw'); e.value='abcdef'; e.focus(); e.setSelectionRange(2,4); 'ok'")
    try await resetTextEvents(web)
    let passwordReplace = try await web.evaluateJavaScript(BrowserScripts.remoteText("Z", backspaces: 0))
    #expect(passwordReplace as? String == "input")
    passwordState = try await fieldState(web, id: "pw")
    #expect(passwordState.value == "abZef")
    #expect(passwordState.start == 3 && passwordState.end == 3)
    #expect(try await textEvents(web) == ["beforeinput:pw:insertText:Z", "input:pw:insertText:Z"])

    _ = try await web.evaluateJavaScript("var e=document.getElementById('pw'); e.value='abcdef'; e.focus(); e.setSelectionRange(2,4); 'ok'")
    try await resetTextEvents(web)
    let passwordSelectionDelete = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(passwordSelectionDelete as? String == "input")
    passwordState = try await fieldState(web, id: "pw")
    #expect(passwordState.value == "abef")
    #expect(try await textEvents(web) == ["beforeinput:pw:deleteContentBackward:null", "input:pw:deleteContentBackward:null"])

    // 4) autocomplete 含 password（current-password / new-password）：type=text 与 type=password 均允许。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('pwauto'); e.focus(); e.setSelectionRange(3,3); 'ok'")
    try await resetTextEvents(web)
    let autoInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("X", backspaces: 0))
    #expect(autoInsert as? String == "input")
    let autoState = try await fieldState(web, id: "pwauto")
    #expect(autoState.value == "abcX")
    #expect(try await textEvents(web) == ["beforeinput:pwauto:insertText:X", "input:pwauto:insertText:X"])

    _ = try await web.evaluateJavaScript("var e=document.getElementById('pwnew'); e.focus(); e.setSelectionRange(0,0); 'ok'")
    try await resetTextEvents(web)
    let newInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("p@ss-1", backspaces: 0))
    #expect(newInsert as? String == "input")
    let newState = try await fieldState(web, id: "pwnew")
    #expect(newState.value == "p@ss-1")
    #expect(newState.start == 6 && newState.end == 6)
    #expect(try await textEvents(web) == ["beforeinput:pwnew:insertText:p@ss-1", "input:pwnew:insertText:p@ss-1"])

    // 5) 密码框回车：pressEnter 仍派发 Enter，不触发 click。
    _ = try await web.evaluateJavaScript("var e=document.getElementById('pw'); e.focus(); e.setSelectionRange(0,0); 'ok'")
    let enter = try await web.evaluateJavaScript(BrowserScripts.pressEnter)
    #expect(enter as? String == "enter")
    #expect(try await web.evaluateJavaScript("window.__enters") as? Int == 1)
    #expect(try await web.evaluateJavaScript("window.__clicks") as? Int == 0)

    // 6) OTP / type=password+one-time-code / 信用卡 / number / readonly 仍拒绝，且不派发任何事件。
    for (id, secret) in [("otp", "123456"), ("otp-pw", "654321"), ("cc", "4111"), ("num", "12"), ("ro", "readonly")] {
        _ = try await web.evaluateJavaScript("var e=document.getElementById('\(id)'); e.focus(); 'ok'")
        try await resetTextEvents(web)
        let inserted = try await web.evaluateJavaScript(BrowserScripts.remoteText("9", backspaces: 0))
        #expect(inserted as? String == "not-editable", "\(id) 应继续拒绝手机文本")
        let deleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
        #expect(deleted as? String == "not-editable", "\(id) 应继续拒绝退格")
        let state = try await fieldState(web, id: id)
        #expect(state.value == secret, "\(id) 的值不应变化")
        #expect(try await textEvents(web).isEmpty, "\(id) 被拒绝时不应派发 input/beforeinput/change")
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteTextEditsSameOriginFrameContentEditable() async throws {
    let web = try await remoteTextWebView(#"""
    <title>frame</title><div id="top" contenteditable="true">top</div>
    <div id="ce" contenteditable="true">abcdef</div>
    <div id="rich" contenteditable="true"><p id="p1">abc</p><p id="p2">def</p></div>
    <iframe id="frame" srcdoc="<div id='inside' contenteditable='true'>frame</div><div id='ce2' contenteditable='true'>abcdef</div><input id='fi' value='iframe value'>"></iframe>
    <script>
    window.__events = [];
    window.__topEvents = [];
    function record(prefix) {
      return function (event) {
        window.__events.push(prefix + event.type + ":" + (event.inputType || "") + ":" +
          (event.data === null ? "null" : event.data));
      };
    }
    for (const id of ["top", "ce", "rich"]) {
      const el = document.getElementById(id);
      for (const type of ["beforeinput", "input", "change"]) el.addEventListener(type, record("top:"));
    }
    for (const type of ["beforeinput", "input", "change"]) {
      document.addEventListener(type, function (event) {
        window.__topEvents.push(type + ":" + (event.target.id || event.target.tagName));
      }, true);
    }
    </script>
    """#, title: "frame")
    let deadline = ContinuousClock.now + .seconds(3)
    while ContinuousClock.now < deadline {
        let ready = try await web.evaluateJavaScript("!!document.getElementById('frame').contentDocument?.getElementById('inside')")
        if ready as? Bool == true { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    _ = try await web.evaluateJavaScript("""
    var d=document.getElementById('frame').contentDocument;
    for (const id of ['inside','ce2','fi']) {
      const el=d.getElementById(id);
      for (const type of ['beforeinput','input','change']) el.addEventListener(type, function (event) {
        window.__events.push('frame:' + event.type + ':' + (event.inputType || '') + ':' +
          (event.data === null ? 'null' : event.data));
      });
    }
    var e=d.getElementById('inside');
    e.focus(); var r=d.createRange(); r.selectNodeContents(e); r.collapse(false);
    var s=d.getSelection(); s.removeAllRanges(); s.addRange(r);
    window.__events = []; window.__topEvents = [];
    'ok'
    """)
    let result = try await web.evaluateJavaScript(BrowserScripts.remoteText("中", backspaces: 0))
    #expect(result as? String == "editable")
    var insideState = try await editableState(web, document: "document.getElementById('frame').contentDocument", id: "inside")
    let topStateAfterFrameInsert = try await editableState(web, id: "top")
    #expect(insideState.text == "frame中")
    #expect(topStateAfterFrameInsert.text == "top")
    // iframe 内 contenteditable：只依赖 execCommand 原生事件（1× beforeinput + 1× input），
    // 且事件不冒到顶层文档。
    var events = try await textEvents(web)
    #expect(events == ["frame:beforeinput:insertText:中", "frame:input:insertText:中"])
    #expect(try await textEvents(web, "__topEvents").isEmpty)

    // 顶层 contenteditable：光标处插入，原生事件恰好 1 组、不触发 change。
    _ = try await web.evaluateJavaScript("""
    var e=document.getElementById('ce'); e.textContent='abcdef'; e.focus();
    var r=document.createRange(); r.setStart(e.firstChild,3); r.collapse(true);
    var s=window.getSelection(); s.removeAllRanges(); s.addRange(r); 'ok'
    """)
    try await resetTextEvents(web)
    let ceInsert = try await web.evaluateJavaScript(BrowserScripts.remoteText("XY", backspaces: 0))
    #expect(ceInsert as? String == "editable")
    var ceState = try await editableState(web, id: "ce")
    #expect(ceState.text == "abcXYdef")
    events = try await textEvents(web)
    #expect(events == ["top:beforeinput:insertText:XY", "top:input:insertText:XY"])

    // 顶层 contenteditable 选区 2..4 + 退格 1：只删选区得 "abef"，光标落在删除处。
    _ = try await web.evaluateJavaScript("""
    var e=document.getElementById('ce'); e.textContent='abcdef'; e.focus();
    var r=document.createRange(); r.setStart(e.firstChild,2); r.setEnd(e.firstChild,4);
    var s=window.getSelection(); s.removeAllRanges(); s.addRange(r); 'ok'
    """)
    try await resetTextEvents(web)
    let ceSelectionDeleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(ceSelectionDeleted as? String == "editable")
    ceState = try await editableState(web, id: "ce")
    #expect(ceState.text == "abef")
    #expect(ceState.collapsed && ceState.caret == 2)
    events = try await textEvents(web)
    #expect(events == ["top:beforeinput:deleteContentBackward:null", "top:input:deleteContentBackward:null"])

    // 顶层 contenteditable 无选区退格 N：只删光标前 N 个字符，且每次命令仍只产生 1 组事件。
    _ = try await web.evaluateJavaScript("""
    var e=document.getElementById('ce'); e.textContent='abcdef'; e.focus();
    var r=document.createRange(); r.setStart(e.firstChild,6); r.collapse(true);
    var s=window.getSelection(); s.removeAllRanges(); s.addRange(r); 'ok'
    """)
    try await resetTextEvents(web)
    let ceDeletedThree = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 3))
    #expect(ceDeletedThree as? String == "editable")
    ceState = try await editableState(web, id: "ce")
    #expect(ceState.text == "abc")
    events = try await textEvents(web)
    #expect(events == ["top:beforeinput:deleteContentBackward:null", "top:input:deleteContentBackward:null"])

    _ = try await web.evaluateJavaScript("""
    var e=document.getElementById('ce'); e.textContent='abcdef'; e.focus();
    var r=document.createRange(); r.setStart(e.firstChild,3); r.collapse(true);
    var s=window.getSelection(); s.removeAllRanges(); s.addRange(r); 'ok'
    """)
    try await resetTextEvents(web)
    let ceDeletedMiddle = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(ceDeletedMiddle as? String == "editable")
    ceState = try await editableState(web, id: "ce")
    #expect(ceState.text == "abdef")
    events = try await textEvents(web)
    #expect(events == ["top:beforeinput:deleteContentBackward:null", "top:input:deleteContentBackward:null"])

    // 顶层 contenteditable 选区替换。
    _ = try await web.evaluateJavaScript("""
    var e=document.getElementById('ce'); e.textContent='abcdef'; e.focus();
    var r=document.createRange(); r.setStart(e.firstChild,2); r.setEnd(e.firstChild,4);
    var s=window.getSelection(); s.removeAllRanges(); s.addRange(r); 'ok'
    """)
    try await resetTextEvents(web)
    let ceReplaced = try await web.evaluateJavaScript(BrowserScripts.remoteText("Z", backspaces: 0))
    #expect(ceReplaced as? String == "editable")
    ceState = try await editableState(web, id: "ce")
    #expect(ceState.text == "abZef")
    events = try await textEvents(web)
    #expect(events == ["top:beforeinput:insertText:Z", "top:input:insertText:Z"])

    // 跨段落无选区退格 N：逐字向前数（含段落边界），仍只产生 1 组原生事件且不越出可编辑元素。
    _ = try await web.evaluateJavaScript("""
    var e=document.getElementById('rich'); e.innerHTML='<p id="p1">abc</p><p id="p2">def</p>'; e.focus();
    var p2=document.getElementById('p2');
    var r=document.createRange(); r.setStart(p2.firstChild,1); r.collapse(true);
    var s=window.getSelection(); s.removeAllRanges(); s.addRange(r); 'ok'
    """)
    try await resetTextEvents(web)
    let richDeleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 3))
    #expect(richDeleted as? String == "editable")
    let richState = try await editableState(web, id: "rich")
    #expect(richState.text == "abef")
    events = try await textEvents(web)
    #expect(events == ["top:beforeinput:deleteContentBackward:null", "top:input:deleteContentBackward:null"])

    // iframe 内 contenteditable 选区 2..4 + 退格 1：只删选区；事件留在 iframe，顶层不变。
    _ = try await web.evaluateJavaScript("""
    document.getElementById('top').textContent='top';
    var f=document.getElementById('frame'); f.focus(); f.contentWindow.focus();
    var d=f.contentDocument; var e=d.getElementById('ce2'); e.textContent='abcdef'; e.focus();
    var r=d.createRange(); r.setStart(e.firstChild,2); r.setEnd(e.firstChild,4);
    var s=d.getSelection(); s.removeAllRanges(); s.addRange(r);
    window.__events=[]; window.__topEvents=[]; 'ok'
    """)
    let frameSelectionDeleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(frameSelectionDeleted as? String == "editable")
    insideState = try await editableState(web, document: "document.getElementById('frame').contentDocument", id: "ce2")
    let topAfterFrameSelection = try await editableState(web, id: "top")
    #expect(insideState.text == "abef")
    #expect(insideState.collapsed && insideState.caret == 2)
    #expect(topAfterFrameSelection.text == "top")
    events = try await textEvents(web)
    #expect(events == ["frame:beforeinput:deleteContentBackward:null", "frame:input:deleteContentBackward:null"])
    #expect(try await textEvents(web, "__topEvents").isEmpty)

    // iframe 内 contenteditable 无选区退格 N。
    _ = try await web.evaluateJavaScript("""
    var f=document.getElementById('frame'); f.focus(); f.contentWindow.focus();
    var d=f.contentDocument; var e=d.getElementById('ce2'); e.textContent='abcdef'; e.focus();
    var r=d.createRange(); r.setStart(e.firstChild,6); r.collapse(true);
    var s=d.getSelection(); s.removeAllRanges(); s.addRange(r);
    window.__events=[]; window.__topEvents=[]; 'ok'
    """)
    let frameDeletedThree = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 3))
    #expect(frameDeletedThree as? String == "editable")
    insideState = try await editableState(web, document: "document.getElementById('frame').contentDocument", id: "ce2")
    #expect(insideState.text == "abc")
    events = try await textEvents(web)
    #expect(events == ["frame:beforeinput:deleteContentBackward:null", "frame:input:deleteContentBackward:null"])
    #expect(try await textEvents(web, "__topEvents").isEmpty)

    // iframe 内 input 选区 2..4 + 退格 1：只删选区；事件留在 iframe，顶层不变。
    _ = try await web.evaluateJavaScript("""
    var f=document.getElementById('frame'); f.focus(); f.contentWindow.focus();
    var d=f.contentDocument; var e=d.getElementById('fi'); e.value='abcdef'; e.focus(); e.setSelectionRange(2,4);
    window.__events=[]; window.__topEvents=[]; 'ok'
    """)
    let frameInputDeleted = try await web.evaluateJavaScript(BrowserScripts.remoteText("", backspaces: 1))
    #expect(frameInputDeleted as? String == "input")
    let frameInputState = try await fieldState(web, document: "document.getElementById('frame').contentDocument", id: "fi")
    #expect(frameInputState.value == "abef")
    #expect(frameInputState.start == 2 && frameInputState.end == 2)
    events = try await textEvents(web)
    #expect(events == ["frame:beforeinput:deleteContentBackward:null", "frame:input:deleteContentBackward:null"])
    #expect(try await textEvents(web, "__topEvents").isEmpty)
}

@Test(.timeLimit(.minutes(1))) @MainActor func remoteSubmitDispatchesEnterWithoutClicking() async throws {
    let web = try await remoteTextWebView(#"""
    <title>submit</title><input id="f"><script>
    window.enters=0; window.clicks=0;
    document.getElementById('f').addEventListener('keydown',e=>{if(e.key==='Enter')window.enters++});
    document.getElementById('f').addEventListener('click',()=>window.clicks++);
    </script>
    """#, title: "submit")
    _ = try await web.evaluateJavaScript("document.getElementById('f').focus(); 'ok'")
    let result = try await web.evaluateJavaScript(BrowserScripts.pressEnter)
    #expect(result as? String == "enter")
    let enters = try await web.evaluateJavaScript("window.enters")
    let clicks = try await web.evaluateJavaScript("window.clicks")
    #expect(enters as? Int == 1)
    #expect(clicks as? Int == 0)
}
#endif
