// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

private typealias Object = [String: Any]

/// Shared request limits for the 1.5.0 multimodal path. Screenshot attachments are sent as
/// base64 and can exceed 256 KiB, so the whole-body cap is 8 MiB for every protocol.
enum AIRequestLimit {
    static let body = 8 * 1024 * 1024
}

/// Validates and base64-encodes `AIImage` attachments for the three wire formats.
enum AIImageEncoding {
    static let maxBytes = 6 * 1024 * 1024
    static func base64(_ image: AIImage) throws -> String {
        guard image.mimeType.range(of: #"^image/[a-z0-9][a-z0-9.+-]{0,63}$"#, options: .regularExpression) != nil else {
            throw AIError.badResponse
        }
        guard !image.data.isEmpty, image.data.count <= maxBytes else { throw AIError.limit }
        return image.data.base64EncodedString()
    }
}

enum NativeRequest {
    /// Legacy accessor kept for callers/tests; the default system prompt lives in
    /// `PromptTemplate.defaultSystem` and can be overridden per request.
    static let system = PromptTemplate.defaultSystem

    static func make(_ endpoint: AIEndpoint, _ key: String, _ messages: [AIMessage], _ allowed: Set<CinemaTool>, system: String) throws -> URLRequest {
        let gemini = endpoint.kind == .gemini
        let partsKey = gemini ? "parts" : "content"
        var history: [Object] = [], results: [Object] = [], calls: [String: ModelCall] = [:]
        func flush() {
            if !results.isEmpty { history.append(["role":"user", partsKey:results]); results = [] }
        }
        for message in messages {
            switch message {
            case .user(let text):
                flush()
                if gemini { history.append(["role":"user", "parts":[["text":text]]]) }
                else { history.append(["role":"user", "content":text]) }
            case .assistant(let reply):
                flush()
                var blocks: [Object] = []
                for call in reply.calls { calls[call.id] = call }
                if gemini {
                    guard let data = reply.geminiParts, let parts = try JSONSerialization.jsonObject(with: data) as? [Object] else { throw AIError.badResponse }
                    blocks = parts
                } else {
                    if !reply.text.isEmpty { blocks.append(["type":"text", "text":reply.text]) }
                    for call in reply.calls {
                        let input = try JSONSerialization.jsonObject(with: Data(call.arguments.utf8))
                        blocks.append(["type":"tool_use", "id":call.id, "name":call.command.tool.rawValue, "input":input])
                    }
                }
                history.append(["role":gemini ? "model" : "assistant", partsKey:blocks])
            case .result(let id, let value):
                guard let call = calls.removeValue(forKey: id) else { throw AIError.badResponse }
                if gemini {
                    var response: Object = ["name":call.command.tool.rawValue, "response":["result":value]]
                    if let providerID = call.geminiID { response["id"] = providerID }
                    results.append(["functionResponse":response])
                } else { results.append(["type":"tool_result", "tool_use_id":id, "content":value]) }
            case .image(let image):
                // Images are sent as their own user turn after the tool result they belong to;
                // flush pending tool results first so the ordering is result → image.
                flush()
                let base64 = try AIImageEncoding.base64(image)
                if gemini {
                    history.append(["role":"user", "parts":[["inlineData":["mimeType":image.mimeType, "data":base64]]]])
                } else {
                    history.append(["role":"user", "content":[["type":"image", "source":["type":"base64", "media_type":image.mimeType, "data":base64]]]])
                }
            }
        }
        flush()
        guard calls.isEmpty else { throw AIError.incomplete }
        let tools: [Object] = CinemaTool.allCases.filter(allowed.contains).map { tool in
            var declaration: Object = ["name":tool.rawValue, "description":tool.description]
            declaration[gemini ? "parametersJsonSchema" : "input_schema"] = tool.schema
            return declaration
        }
        var request = URLRequest(url: endpoint.requestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        var payload: Object
        if gemini {
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            payload = ["systemInstruction":["parts":[["text":system]]], "contents":history, "generationConfig":["maxOutputTokens":1024]]
            if !tools.isEmpty { payload["tools"] = [["functionDeclarations":tools]] }
        } else {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            payload = ["system":system, "model":endpoint.model, "max_tokens":1024, "stream":true, "messages":history]
            if !tools.isEmpty { payload["tools"] = tools }
        }
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        guard data.count <= AIRequestLimit.body else { throw AIError.limit }
        request.httpBody = data
        return request
    }
}

struct ProviderStream {
    private var open = OpenAIStream(), reader = SSEReader()
    private let kind: AIProtocol
    private var text = "", calls: [ModelCall] = [], parts: [Object] = []
    private var tokens: Int?, inputTokens = 0
    private var started = false, finish: String?, block: String?, nextIndex = 0
    private var id = "", name = "", arguments = ""
    private(set) var done = false
    init(_ kind: AIProtocol) { self.kind = kind }

    mutating func push(_ bytes: Data) throws -> String {
        if kind == .openAI {
            let piece = try open.push(bytes); done = open.done; return piece
        }
        var piece = ""
        for raw in try reader.push(bytes) {
            guard !done, let frame = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? Object,
                  frame["error"] == nil else { throw AIError.badResponse }
            let delta = try kind == .gemini ? google(frame) : anthropic(frame)
            guard text.utf8.count + delta.utf8.count <= 65536 else { throw AIError.limit }
            piece += delta; text += delta
        }
        return piece
    }

    private mutating func addCall(_ name: String, _ input: String, _ id: String, geminiID: String? = nil) throws {
        guard calls.count < 6, !id.isEmpty, id.utf8.count <= 200, !calls.contains(where: { $0.id == id }) else { throw AIError.invalidTool }
        let command = try CinemaCommand.parse(name: name, arguments: input)
        calls.append(ModelCall(id: id, command: command, arguments: input, geminiID: geminiID))
    }

    private mutating func google(_ frame: Object) throws -> String {
        if let usage = frame["usageMetadata"] as? Object, let n = usage["totalTokenCount"] as? Int { tokens = n }
        guard let candidates = frame["candidates"] as? [Object], candidates.count == 1, let choice = candidates.first,
              (choice["index"] as? Int ?? 0) == 0 else { throw AIError.badResponse }
        var piece = ""
        if let content = choice["content"] as? Object, let blocks = content["parts"] as? [Object] {
            for part in blocks {
                guard parts.count < 4096 else { throw AIError.limit }
                parts.append(part)
                if part["thought"] as? Bool == true { continue }
                if let value = part["text"] as? String { piece += value }
                if let call = part["functionCall"] as? Object {
                    guard let name = call["name"] as? String, let args = call["args"] as? Object else { throw AIError.invalidTool }
                    let providerID = call["id"] as? String
                    let json = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
                    try addCall(name, String(decoding: json, as: UTF8.self), providerID ?? UUID().uuidString, geminiID: providerID)
                }
            }
        }
        if let reason = choice["finishReason"] as? String { finish = reason; done = true }
        return piece
    }

    private mutating func anthropic(_ frame: Object) throws -> String {
        guard let type = frame["type"] as? String else { throw AIError.badResponse }
        if type == "ping" { return "" }
        if type == "message_start" {
            guard !started else { throw AIError.badResponse }; started = true
            let usage = (frame["message"] as? Object)?["usage"] as? Object
            inputTokens = usage?["input_tokens"] as? Int ?? 0
            guard (0...1_000_000).contains(inputTokens) else { throw AIError.limit }
            return ""
        }
        guard started else { throw AIError.incomplete }
        if type.hasPrefix("content_block_") {
            guard finish == nil, frame["index"] as? Int == nextIndex else { throw AIError.badResponse }
        }
        switch type {
        case "content_block_start":
            guard block == nil, let value = frame["content_block"] as? Object,
                  let kind = value["type"] as? String else { throw AIError.badResponse }
            block = kind
            if kind == "text" { return value["text"] as? String ?? "" }
            if kind == "tool_use" {
                guard let toolID = value["id"] as? String, let tool = value["name"] as? String,
                      let args = value["input"] as? Object, args.isEmpty else { throw AIError.invalidTool }
                id = toolID; name = tool; arguments = ""
            } else { throw AIError.badResponse }
        case "content_block_delta":
            guard let change = frame["delta"] as? Object, let tag = change["type"] as? String else { throw AIError.badResponse }
            if block == "text", tag == "text_delta", let value = change["text"] as? String { return value }
            guard block == "tool_use", tag == "input_json_delta", let part = change["partial_json"] as? String else { throw AIError.badResponse }
            arguments += part
            guard arguments.utf8.count <= 4096 else { throw AIError.limit }
        case "content_block_stop":
            guard let block else { throw AIError.incomplete }
            if block == "tool_use" { try addCall(name, arguments.isEmpty ? "{}" : arguments, id) }
            self.block = nil; nextIndex += 1
        case "message_delta":
            guard block == nil, finish == nil, let delta = frame["delta"] as? Object else { throw AIError.incomplete }
            finish = delta["stop_reason"] as? String
            if let usage = frame["usage"] as? Object, let output = usage["output_tokens"] as? Int {
                guard (0...1_000_000).contains(output) else { throw AIError.limit }
                tokens = inputTokens + output
            }
        case "message_stop": done = true
        default: throw AIError.badResponse
        }
        return ""
    }

    func result() throws -> ModelReply {
        if kind == .openAI { return try open.result() }
        guard done, block == nil, !calls.isEmpty || !text.isEmpty else { throw AIError.incomplete }
        if kind == .gemini {
            guard finish == "STOP" else { throw AIError.incomplete }
            return ModelReply(text: text, calls: calls, tokens: tokens, geminiParts: try JSONSerialization.data(withJSONObject: parts))
        }
        guard finish == (calls.isEmpty ? "end_turn" : "tool_use") else { throw AIError.incomplete }
        return ModelReply(text: text, calls: calls, tokens: tokens)
    }
}
