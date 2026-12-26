// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M11AI

private func decode(_ kind: AIProtocol, _ events: [String]) throws -> ModelReply {
    var decoder = ProviderStream(kind)
    let bytes = events.map { "data: " + $0 + "\n\n" }.joined().utf8
    for b in bytes { _ = try decoder.push(Data([b])) }
    return try decoder.result()
}

@Test func geminiRoundTrip() throws {
    let reply = try decode(.gemini, [
        #"{"candidates":[{"content":{"parts":[{"text":"处理中"},{"text":"private","thought":true}]}}]}"#,
        #"{"candidates":[{"content":{"parts":[{"thoughtSignature":"fixture-signature","functionCall":{"name":"set_paused","args":{"paused":true}}}]},"finishReason":"STOP"}],"usageMetadata":{"totalTokenCount":15}}"#
    ])
    #expect(reply.text == "处理中" && reply.tokens == 15)
    let call = try #require(reply.calls.first)
    #expect(call.command == .setPaused(true))
    let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/v1beta")!, model: "gemini-test", kind: .gemini)
    let request = try OpenAIProvider.request(endpoint: endpoint, key: "secret-fixture", messages: [.user("暂停"), .assistant(reply), .result(id: call.id, value: "ok")], allowed: [.pause])
    #expect(request.url?.absoluteString == "https://example.invalid/v1beta/models/gemini-test:streamGenerateContent?alt=sse")
    #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "secret-fixture")
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    let text = String(decoding: request.httpBody!, as: UTF8.self)
    #expect(text.contains("fixture-signature") && text.contains("functionResponse") && !text.contains("secret-fixture"))
}

@Test func claudeRoundTrip() throws {
    let reply = try decode(.claude, [
        #"{"type":"message_start","message":{"usage":{"input_tokens":12}}}"#,
        #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tool1","name":"set_paused","input":{}}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"paused\":"}}"#,
        #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"false}"}}"#,
        #"{"type":"content_block_stop","index":0}"#,
        #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":4}}"#,
        #"{"type":"message_stop"}"#
    ])
    #expect(reply.calls.map(\.command) == [.setPaused(false)] && reply.tokens == 16)
    let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/v1/messages")!, model: "claude-test", kind: .claude)
    let req = try OpenAIProvider.request(endpoint: endpoint, key: "secret-fixture", messages: [.user("继续"),.assistant(reply),.result(id: "tool1", value: "ok")], allowed: [.pause])
    #expect(req.value(forHTTPHeaderField: "x-api-key") == "secret-fixture")
    #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    let body = String(decoding: req.httpBody!, as: UTF8.self)
    #expect(body.contains("tool_result") && body.contains("tool1") && !body.contains("secret-fixture"))
}

@Test func nativeRejectsIncompleteOrUnknownTools() {
    #expect(throws: AIError.self) { try decode(.claude, [#"{"type":"message_stop"}"#]) }
    #expect(throws: AIError.self) { try decode(.gemini, [#"{"candidates":[{"finishReason":"MAX_TOKENS"}]}"#]) }
    #expect(throws: AIError.self) { try decode(.gemini, [#"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"shell","args":{}}}]},"finishReason":"STOP"}]}"#]) }
    #expect(throws: AIError.self) { try decode(.claude, [#"{"type":"error"}"#]) }
    #expect(throws: AIError.self) { try AIEndpoint(url: URL(string:"https://example.invalid")!, model:"../bad", kind:.gemini) }
}
