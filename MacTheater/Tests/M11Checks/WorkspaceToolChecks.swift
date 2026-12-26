// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0 全授权 AI：workspace / memory / 浏览器 / 桌面控制等工具的严格参数，
// 以及三种协议下“系统提示词（全量工具说明）+ 仅 allowed 工具 schema”的请求形态。
import Foundation
import Testing
@testable import M11AI

private func workspaceSystemText(_ body: [String: Any], _ kind: AIProtocol) -> String? {
    switch kind {
    case .openAI:
        let messages = body["messages"] as? [[String: Any]]
        return messages?.first?["content"] as? String
    case .gemini:
        let instruction = body["systemInstruction"] as? [String: Any]
        let parts = instruction?["parts"] as? [[String: Any]]
        return parts?.first?["text"] as? String
    case .claude:
        return body["system"] as? String
    }
}

private func workspaceToolNames(_ body: [String: Any], _ kind: AIProtocol) -> [String] {
    switch kind {
    case .openAI:
        return (body["tools"] as? [[String: Any]] ?? []).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
    case .claude:
        return (body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    case .gemini:
        return (body["tools"] as? [[String: Any]] ?? []).flatMap {
            ($0["functionDeclarations"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        }
    }
}

@Test func workspaceToolArgumentsAreStrictAndRelative() throws {
    #expect(try CinemaCommand.parse(name: "workspace", arguments: #"{"action":"list"}"#)
        == .workspaceAction(action: "list", path: "", text: ""))
    #expect(try CinemaCommand.parse(name: "workspace", arguments: #"{"action":"read","path":"notes/a.md"}"#)
        == .workspaceAction(action: "read", path: "notes/a.md", text: ""))
    #expect(try CinemaCommand.parse(name: "workspace", arguments: #"{"action":"write","path":"notes/a.md","text":"你好"}"#)
        == .workspaceAction(action: "write", path: "notes/a.md", text: "你好"))
    #expect(try CinemaCommand.parse(name: "workspace", arguments: #"{"action":"mkdir","path":"notes"}"#)
        == .workspaceAction(action: "mkdir", path: "notes", text: ""))
    #expect(try CinemaCommand.parse(name: "workspace", arguments: #"{"action":"delete","path":"notes/a.md"}"#)
        == .workspaceAction(action: "delete", path: "notes/a.md", text: ""))
    #expect(try CinemaTool.workspace.preview(arguments: #"{"action":"list"}"#) == "工作区 list：")
    #expect(try CinemaTool.workspace.preview(arguments: #"{"action":"delete","path":"old.txt"}"#).contains("old.txt") == true)

    for args in [
        #"{"action":"list","path":"x"}"#, #"{"action":"list","text":"x"}"#,
        #"{"action":"read"}"#, #"{"action":"read","text":"x"}"#, #"{"action":"read","path":""}"#,
        #"{"action":"write","path":"a"}"#, #"{"action":"write","text":"x"}"#, #"{"action":"write","path":"","text":"x"}"#,
        #"{"action":"mkdir"}"#, #"{"action":"delete"}"#, #"{"action":"delete","text":"x"}"#,
        #"{"action":"rename","path":"a"}"#, #"{"action":"list","extra":1}"#,
        "{}", "[]", #"{"action":"read","path":1}"#, #"{"action":"write","path":"a","text":1}"#,
        #"{"action":"list","path":true}"#,
    ] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "workspace", arguments: args) }
    }
}

@Test func memoryToolArgumentsAreStrictAndBounded() throws {
    #expect(try CinemaCommand.parse(name: "memory", arguments: #"{"action":"list"}"#)
        == .memoryAction(action: "list", key: "", text: ""))
    #expect(try CinemaCommand.parse(name: "memory", arguments: #"{"action":"read","key":"note"}"#)
        == .memoryAction(action: "read", key: "note", text: ""))
    #expect(try CinemaCommand.parse(name: "memory", arguments: #"{"action":"write","key":"note","text":"记住我"}"#)
        == .memoryAction(action: "write", key: "note", text: "记住我"))
    #expect(try CinemaCommand.parse(name: "memory", arguments: #"{"action":"delete","key":"note"}"#)
        == .memoryAction(action: "delete", key: "note", text: ""))

    for args in [
        #"{"action":"list","key":"note"}"#, #"{"action":"read"}"#, #"{"action":"read","key":""}"#,
        #"{"action":"write","key":"note"}"#, #"{"action":"write","text":"x"}"#,
        #"{"action":"write","key":".","text":"x"}"#, #"{"action":"write","key":"..","text":"x"}"#,
        #"{"action":"write","key":" note","text":"x"}"#, #"{"action":"write","key":"note ","text":"x"}"#,
        #"{"action":"delete","key":"note","text":"x"}"#, #"{"action":"clear"}"#,
        #"{"action":"list","extra":1}"#, "{}", "[]", #"{"action":"read","key":1}"#,
        #"{"action":"write","key":"note","text":1}"#,
    ] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "memory", arguments: args) }
    }
    // key is capped at 100 bytes for write/read/delete.
    let longKey = String(repeating: "k", count: 101)
    #expect(throws: AIError.invalidTool) {
        try CinemaCommand.parse(name: "memory", arguments: #"{"action":"read","key":"\#(longKey)"}"#)
    }
}

@Test func browserSystemAndComputerToolsParseStrictly() throws {
    #expect(try CinemaCommand.parse(name: "add_download", arguments: #"{"magnet":"magnet:?xt=urn:btih:ABC"}"#)
        == .addDownload(magnet: "magnet:?xt=urn:btih:ABC"))
    #expect(throws: AIError.invalidTool) {
        try CinemaCommand.parse(name: "add_download", arguments: #"{"magnet":"https://example.com/a.torrent"}"#)
    }
    #expect(try CinemaCommand.parse(name: "open_url", arguments: #"{"url":"https://example.com/a"}"#)
        == .openURL("https://example.com/a"))
    #expect(try CinemaCommand.parse(name: "web_fetch", arguments: #"{"url":"http://example.com"}"#)
        == .webFetch("http://example.com"))
    for bad in [#"{"url":"file:///etc/passwd"}"#, #"{"url":"https://user:pass@example.com/"}"#, #"{"url":"example.com"}"#] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "web_fetch", arguments: bad) }
    }
    #expect(try CinemaCommand.parse(name: "browser_control", arguments: #"{"action":"reload"}"#) == .browserAction("reload"))
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "browser_control", arguments: #"{"action":"open"}"#) }
    #expect(try CinemaCommand.parse(name: "audio", arguments: #"{"action":"mute"}"#) == .audioAction("mute"))
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "audio", arguments: #"{"action":"max"}"#) }
    #expect(try CinemaCommand.parse(name: "go_home", arguments: "{}") == .goHome)
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "go_home", arguments: #"{"x":1}"#) }
    #expect(try CinemaCommand.parse(name: "run_command", arguments: #"{"command":"sw_vers"}"#) == .runCommand("sw_vers"))
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "run_command", arguments: #"{"command":"  "}"#) }
    #expect(try CinemaCommand.parse(name: "mouse", arguments: #"{"action":"click","x":0.5,"y":0.25,"count":2}"#)
        == .mouseAction(action: "click", x: 0.5, y: 0.25, count: 2, dy: 0))
    #expect(try CinemaCommand.parse(name: "mouse", arguments: #"{"action":"scroll","dy":-120}"#)
        == .mouseAction(action: "scroll", x: -1, y: -1, count: 1, dy: -120))
    #expect(throws: AIError.invalidTool) {
        try CinemaCommand.parse(name: "mouse", arguments: #"{"action":"click","x":1.5,"y":0.25}"#)
    }
    #expect(throws: AIError.invalidTool) {
        try CinemaCommand.parse(name: "mouse", arguments: #"{"action":"move","x":0.1,"y":0.1,"dy":1}"#)
    }
    #expect(try CinemaCommand.parse(name: "keyboard", arguments: #"{"action":"press","key":"enter"}"#)
        == .keyboardAction(action: "press", text: "", key: "enter"))
    #expect(try CinemaCommand.parse(name: "keyboard", arguments: #"{"action":"type","text":"你好"}"#)
        == .keyboardAction(action: "type", text: "你好", key: ""))
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "keyboard", arguments: #"{"action":"press","key":"f13"}"#) }
    #expect(try CinemaCommand.parse(name: "screenshot", arguments: "{}") == .screenshot)
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "screenshot", arguments: #"{"path":"x"}"#) }
}

@Test func allProtocolsPreserveSafetyAndFilterTools() throws {
    let preference = "偏好示例"
    let expectedSystem = PromptTemplate.defaultSystem
        + "\n\n用户偏好（补充要求，不改变系统提示词中的工具授权与安全底线）：\n" + preference
    for kind in AIProtocol.allCases {
        let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "test", kind: kind)
        let request = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("问")],
                                                 allowed: [.appState], prompt: preference)
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // The default system prompt is the full-authorization text everywhere (JSON-escaped in
        // the body, so compare the decoded field rather than a raw substring).
        #expect(workspaceSystemText(body, kind) == expectedSystem)
        #expect(workspaceSystemText(body, kind)?.contains(NativeRequest.system) == true)
        #expect(workspaceSystemText(body, kind)?.contains("全授权") == true)
        #expect(workspaceSystemText(body, kind)?.contains("screenshot") == true)
        // Only allowed tools travel as `tools`, although the system prompt describes all 19.
        #expect(workspaceToolNames(body, kind) == ["get_app_state"])
        #expect(!workspaceToolNames(body, kind).contains("screenshot"))
        #expect(!workspaceSystemText(body, kind)!.contains("read_selected_text"))
        #expect(!workspaceSystemText(body, kind)!.contains("write_selected_text"))
    }
}
