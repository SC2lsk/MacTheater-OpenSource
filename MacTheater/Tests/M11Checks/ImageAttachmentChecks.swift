// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0 多模态：AIMessage.image 在 OpenAI / Claude / Gemini 三种协议里的编码、顺序与 body 上限。
import Foundation
import Testing
@testable import M11AI

private func attachmentEndpoint(_ kind: AIProtocol) throws -> AIEndpoint {
    try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "vision-test", kind: kind)
}

private func attachmentBody(_ request: URLRequest) throws -> [String: Any] {
    let data = try #require(request.httpBody)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// A screenshot tool call reply shaped like the one the provider stream would have produced.
private func screenshotReply(_ kind: AIProtocol) throws -> ModelReply {
    if kind == .gemini {
        var decoder = ProviderStream(.gemini)
        let frame = #"{"candidates":[{"content":{"parts":[{"functionCall":{"name":"screenshot","args":{}}}]},"finishReason":"STOP"}]}"#
        _ = try decoder.push(Data(("data: " + frame + "\n\n").utf8))
        return try decoder.result()
    }
    let call = ModelCall(id: "call_img", command: .screenshot, arguments: "{}")
    return ModelReply(text: "", calls: [call], tokens: nil)
}

@Test func imageAttachmentsUseProtocolEncoding() throws {
    let image = AIImage(data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3]), mimeType: "image/png")
    let base64 = image.data.base64EncodedString()
    for kind in AIProtocol.allCases {
        let request = try OpenAIProvider.request(endpoint: try attachmentEndpoint(kind), key: "fixture",
                                                 messages: [.user("看屏幕"), .image(image)], allowed: [.screenshot])
        let body = try attachmentBody(request)
        switch kind {
        case .openAI:
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.count == 3)
            #expect(messages.last?["role"] as? String == "user")
            let blocks = try #require(messages.last?["content"] as? [[String: Any]])
            #expect(blocks.count == 2)
            #expect(blocks[0]["type"] as? String == "text" && blocks[0]["text"] as? String == "（图像附件）")
            #expect(blocks[1]["type"] as? String == "image_url")
            let url = try #require((blocks[1]["image_url"] as? [String: Any])?["url"] as? String)
            #expect(url == "data:image/png;base64," + base64)
        case .claude:
            let messages = try #require(body["messages"] as? [[String: Any]])
            let last = try #require(messages.last)
            #expect(last["role"] as? String == "user")
            let blocks = try #require(last["content"] as? [[String: Any]])
            #expect(blocks.count == 1 && blocks[0]["type"] as? String == "image")
            let source = try #require(blocks[0]["source"] as? [String: Any])
            #expect(source["type"] as? String == "base64")
            #expect(source["media_type"] as? String == "image/png")
            #expect(source["data"] as? String == base64)
        case .gemini:
            let contents = try #require(body["contents"] as? [[String: Any]])
            let last = try #require(contents.last)
            #expect(last["role"] as? String == "user")
            let parts = try #require(last["parts"] as? [[String: Any]])
            let inline = try #require(parts.first?["inlineData"] as? [String: Any])
            #expect(inline["mimeType"] as? String == "image/png")
            #expect(inline["data"] as? String == base64)
        }
    }
}

@Test func imageAttachmentFollowsItsToolResultInOrder() throws {
    let image = AIImage(data: Data([1, 2, 3, 4]), mimeType: "image/jpeg")
    for kind in AIProtocol.allCases {
        let reply = try screenshotReply(kind)
        let callID = try #require(reply.calls.first?.id)
        let messages: [AIMessage] = [.user("截图"), .assistant(reply), .result(id: callID, value: "已截屏"), .image(image)]
        let body = try attachmentBody(try OpenAIProvider.request(endpoint: try attachmentEndpoint(kind), key: "fixture",
                                                                messages: messages, allowed: [.screenshot]))
        switch kind {
        case .openAI:
            let list = try #require(body["messages"] as? [[String: Any]])
            #expect(list.map { $0["role"] as? String } == ["system", "user", "assistant", "tool", "user"])
            #expect(list.last?["content"] is [[String: Any]])
        case .claude:
            let list = try #require(body["messages"] as? [[String: Any]])
            #expect(list.count == 4)
            let result = try #require(list[2]["content"] as? [[String: Any]])
            #expect(result.first?["type"] as? String == "tool_result")
            let blocks = try #require(list[3]["content"] as? [[String: Any]])
            #expect(blocks.first?["type"] as? String == "image")
        case .gemini:
            let list = try #require(body["contents"] as? [[String: Any]])
            #expect(list.count == 4)
            #expect(list.map { $0["role"] as? String } == ["user", "model", "user", "user"])
            let resultParts = try #require(list[2]["parts"] as? [[String: Any]])
            #expect(resultParts.first?["functionResponse"] != nil)
            let imageParts = try #require(list[3]["parts"] as? [[String: Any]])
            #expect(imageParts.first?["inlineData"] != nil)
        }
    }
}

@Test func imageBodiesExceedTheOld256KiBCapButStayUnder8MiB() throws {
    // ~400 KiB of base64: above the old 262_144-byte body cap, well below the new 8 MiB cap.
    let big = AIImage(data: Data(repeating: 0x5A, count: 300_000), mimeType: "image/png")
    for kind in AIProtocol.allCases {
        let request = try OpenAIProvider.request(endpoint: try attachmentEndpoint(kind), key: "fixture",
                                                 messages: [.user("截图"), .image(big)], allowed: [.screenshot])
        let body = try #require(request.httpBody)
        #expect(body.count > 262_144)
        #expect(body.count <= AIRequestLimit.body)
    }
    // Malformed attachments are refused before a request is built.
    #expect(throws: AIError.badResponse) { try AIImageEncoding.base64(AIImage(data: Data([1]), mimeType: "text/plain")) }
    #expect(throws: AIError.badResponse) { try AIImageEncoding.base64(AIImage(data: Data([1]), mimeType: "image/png;base64,x")) }
    #expect(throws: AIError.limit) { try AIImageEncoding.base64(AIImage(data: Data(), mimeType: "image/png")) }
    #expect(throws: AIError.limit) {
        try AIImageEncoding.base64(AIImage(data: Data(repeating: 1, count: AIImageEncoding.maxBytes + 1), mimeType: "image/png"))
    }
    // A single 6 MiB image (the per-image cap) base64-expands past the 8 MiB whole-body cap.
    let maxImage = AIImage(data: Data(repeating: 0x5A, count: AIImageEncoding.maxBytes), mimeType: "image/png")
    #expect(throws: AIError.limit) {
        try OpenAIProvider.request(endpoint: try attachmentEndpoint(.openAI), key: "fixture",
                                   messages: [.user("截图"), .image(maxImage)], allowed: [.screenshot])
    }
}
