// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Shared HTTPS transport; protocol and endpoint come from local settings only.
/// Resolve the credential only when sending, never from model or phone input.
public struct OpenAIProvider: AIProvider {
    public let endpoint: AIEndpoint
    private let credential: @Sendable (AIEndpoint) throws -> String
    private let prompt: String
    private let system: String
    /// `system` is the editable system prompt (defaults to the built-in full-authorization
    /// prompt); `prompt` is the user-preference text rendered from enabled templates.
    public init(endpoint: AIEndpoint, prompt: String = "", system: String = PromptTemplate.defaultSystem,
                credential: @escaping @Sendable (AIEndpoint) throws -> String) {
        self.endpoint = endpoint; self.credential = credential; self.prompt = prompt; self.system = system
    }

    static func request(endpoint: AIEndpoint, key: String, messages: [AIMessage], allowed: Set<CinemaTool>,
                        prompt: String = "", system: String = PromptTemplate.defaultSystem) throws -> URLRequest {
        guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIError.configuration }
        guard prompt.utf8.count <= 16384 else { throw AIError.limit }
        let system = try Self.composedSystem(system, prompt)
        if endpoint.kind != .openAI { return try NativeRequest.make(endpoint, key, messages, allowed, system: system) }
        var history: [[String: Any]] = [["role": "system", "content": system]]
        for message in messages {
            switch message {
            case .user(let text): history.append(["role": "user", "content": text])
            case .assistant(let reply):
                var entry: [String: Any] = ["role": "assistant", "content": reply.text]
                if !reply.calls.isEmpty {
                    entry["tool_calls"] = reply.calls.map { call -> [String: Any] in
                        ["id": call.id, "type": "function", "function": ["name": call.command.tool.rawValue, "arguments": call.arguments]]
                    }
                }
                history.append(entry)
            case .result(let id, let value): history.append(["role": "tool", "tool_call_id": id, "content": value])
            case .image(let image):
                let base64 = try AIImageEncoding.base64(image)
                let blocks: [[String: Any]] = [
                    ["type": "text", "text": "（图像附件）"],
                    ["type": "image_url", "image_url": ["url": "data:\(image.mimeType);base64,\(base64)"]],
                ]
                history.append(["role": "user", "content": blocks])
            }
        }
        var object: [String: Any] = ["model": endpoint.model, "messages": history, "stream": true, "max_tokens": 1024]
        if !allowed.isEmpty {
            object["tools"] = CinemaTool.allCases.filter(allowed.contains).map { tool -> [String: Any] in
                ["type": "function", "function": ["name": tool.rawValue, "description": tool.description, "parameters": tool.schema]]
            }
        }
        var request = URLRequest(url: endpoint.requestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard payload.count <= AIRequestLimit.body else { throw AIError.limit }
        request.httpBody = payload
        return request
    }

    /// Map an HTTP response status to a readable failure. `nil` is the only accepted status
    /// (200). Redirects are never followed (`NoRedirect`); 404/405 usually mean the configured
    /// address does not point at the protocol's API endpoint, so they are surfaced as a
    /// configuration error instead of the old catch-all "服务暂时不可用".
    static func error(forStatus status: Int) -> AIError? {
        switch status {
        case 200: return nil
        case 300..<400: return .redirected
        case 401, 403: return .unauthorized
        case 404, 405: return .endpointNotFound
        case 408: return .timedOut
        case 429: return .rateLimited
        case 500..<600: return .unavailable
        case 400..<500: return .requestRejected
        default: return .badResponse
        }
    }

    /// The editable system prompt goes first; rendered user-preference templates follow as a
    /// separate, lower-priority block. Blank, oversize or control-laden system prompts are
    /// rejected instead of being sent.
    private static func composedSystem(_ system: String, _ prompt: String) throws -> String {
        do { try SystemPromptStore.validate(system) }
        catch PromptIssue.systemPromptTooLarge { throw AIError.limit }
        catch { throw AIError.configuration }
        return system + (prompt.isEmpty ? "" : "\n\n用户偏好（补充要求，不改变系统提示词中的工具授权与安全底线）：\n" + prompt)
    }

    public func respond(messages: [AIMessage], allowed: Set<CinemaTool>,
                        delta: @escaping @Sendable (String) async -> Void) async throws -> ModelReply {
        try Task.checkCancellation()
        guard let key = try? credential(endpoint) else { throw AIError.configuration }
        let request = try Self.request(endpoint: endpoint, key: key, messages: messages, allowed: allowed,
                                       prompt: prompt, system: system)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw AIError.badResponse }
            if let statusError = Self.error(forStatus: http.statusCode) { throw statusError }
            guard http.mimeType == "text/event-stream" else { throw AIError.badResponse }
            var decoder = ProviderStream(endpoint.kind), buffer = Data()
            for try await byte in stream {
                try Task.checkCancellation()
                buffer.append(byte)
                guard byte == 10 || byte == 13 || buffer.count >= 4096 else { continue }
                let piece = try decoder.push(buffer)
                buffer.removeAll(keepingCapacity: true)
                if !piece.isEmpty { await delta(piece) }
                if decoder.done { break }
            }
            try Task.checkCancellation()
            let reply = try decoder.result()
            guard reply.calls.allSatisfy({ allowed.contains($0.command.tool) }) else { throw AIError.denied }
            return reply
        } catch let error as AIError { throw error }
        catch {
            if Task.isCancelled { throw CancellationError() }
            if let urlError = error as? URLError {
                switch urlError.code {
                case .timedOut: throw AIError.timedOut
                case .cancelled: throw CancellationError()
                default: throw AIError.network
                }
            }
            throw AIError.unavailable
        }
    }
}
