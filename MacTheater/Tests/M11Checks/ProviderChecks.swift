// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M11AI

private func chunk(_ delta: [String: Any], finish: String? = nil) throws -> String {
    var choice: [String: Any] = ["index": 0, "delta": delta]
    if let finish { choice["finish_reason"] = finish }
    let bytes = try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    return "data: " + String(decoding: bytes, as: UTF8.self) + "\r\n\r\n"
}

private func toolChunk(_ args: String, first: Bool) throws -> String {
    var function = ["arguments": args]
    var call: [String: Any] = ["index": 0]
    if first { call["id"] = "call_1"; function["name"] = "set_paused"; call["type"] = "function" }
    call["function"] = function
    return try chunk(["tool_calls": [call]])
}

@Test func toolWaitsForCompleteStream() throws {
    let data = try ": heartbeat\r\n\r\n" + chunk(["content": "暂停"]) + toolChunk("{\"pau", first: true)
        + toolChunk("sed\":true}", first: false) + chunk([:], finish: "tool_calls")
    var decoder = OpenAIStream()
    var text = ""
    for byte in data.utf8 { text += try decoder.push(Data([byte])) }
    #expect(text == "暂停")
    #expect(throws: AIError.incomplete) { try decoder.result() }
    _ = try decoder.push(Data("data: [DONE]\n\n".utf8))
    let completed = try decoder.result()
    #expect(completed.calls.map(\.command) == [.setPaused(true)])
    #expect(completed.calls.first?.id == "call_1")
}

@Test func rejectMalformedToolArguments() throws {
    // Legacy 1.4 tool names are not part of the 19-tool 1.5.0 all-authorized catalog.
    for name in ["open_confirmed_site", "read_selected_text", "write_selected_text", "create_selected_folder"] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: name, arguments: "{}") }
    }
    for args in ["{}", "{\"paused\":1}", "{\"paused\":\"true\"}", "{\"paused\":true,\"extra\":1}"] {
        #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "set_paused", arguments: args) }
    }
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "raw_command", arguments: "{}") }
    #expect(throws: AIError.invalidTool) { try CinemaCommand.parse(name: "list_downloads", arguments: "{\"path\":\"/\"}") }
}

@Test func rejectTruncatedAndOversizeFrames() throws {
    var decoder = OpenAIStream()
    _ = try decoder.push(Data(try chunk(["content": "partial"], finish: "length").utf8))
    _ = try decoder.push(Data("data: [DONE]\n\n".utf8))
    #expect(throws: AIError.incomplete) { try decoder.result() }
    var long = OpenAIStream()
    #expect(throws: AIError.limit) { try long.push(Data(repeating: 65, count: 65537)) }
    var invalid = OpenAIStream()
    #expect(throws: AIError.badResponse) { try invalid.push(Data([0xff,10,10])) }
}

@Test func multipleDataLinesAndUsage() throws {
    var decoder = OpenAIStream()
    let lines = "data: {\"choices\":\rdata: [{\"index\":0,\"delta\":{\"content\":\"你好\"},\"finish_reason\":\"stop\"}]}\r\rdata: {\"choices\":[],\"usage\":{\"total_tokens\":23}}\n\ndata: [DONE]\n\n"
    _ = try decoder.push(Data(lines.utf8))
    let answer = try decoder.result()
    #expect(answer.text == "你好" && answer.tokens == 23 && answer.calls.isEmpty)
}

@Test func providerRejectsRedirects() async throws {
    let delegate: any URLSessionTaskDelegate = NoRedirect()
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let source = URL(string: "https://example.invalid")!
    let destination = URLRequest(url: URL(string: "https://second.invalid")!)
    let task = session.dataTask(with: source)
    let response = HTTPURLResponse(url: source, statusCode: 307, httpVersion: nil, headerFields: nil)!
    let result: URLRequest? = await withCheckedContinuation { continuation in
        let invoked: Void? = delegate.urlSession?(session, task: task, willPerformHTTPRedirection: response, newRequest: destination) {
            continuation.resume(returning: $0)
        }
        if invoked == nil { continuation.resume(returning: destination) }
    }
    #expect(result == nil)
}

@Test func requestUsesOnlyApprovedTools() throws {
    let config = try AIEndpoint(url: URL(string: "https://example.invalid/v1/chat/completions")!, model: "demo")
    let request = try OpenAIProvider.request(endpoint: config, key: "fixture-secret", messages: [.user("查询")], allowed: [.appState, .downloads])
    let body = try #require(request.httpBody)
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let tools = try #require(json["tools"] as? [[String: Any]])
    #expect(tools.count == 2 && json["stream"] as? Bool == true)
    #expect(!String(decoding: body, as: UTF8.self).contains("fixture-secret"))
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-secret")
    for url in ["http://example.invalid", "https://example.invalid/?key=1", "https://user@example.invalid/", "https://example.invalid/#fragment"] {
        #expect(throws: AIError.configuration) { try AIEndpoint(url: URL(string: url)!, model: "demo") }
    }
}
