// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Handles LF, CRLF and CR without decoding a partial UTF-8 scalar. Limit both
/// individual events and the whole stream, including comments and empty lines.
struct SSEReader {
    private var line = Data()
    private var lastCR = false
    private var event = ""
    private var total = 0
    private var first = true
    mutating func push(_ bytes: Data) throws -> [String] {
        guard bytes.count <= 2_097_152 - total else { throw AIError.limit }
        total += bytes.count
        var output: [String] = []
        for byte in bytes {
            defer { lastCR = byte == 13 }
            if lastCR && byte == 10 { continue }
            guard byte == 13 || byte == 10 else {
                guard line.count < 65_536 else { throw AIError.limit }
                line.append(byte); continue
            }
            guard var value = String(data: line, encoding: .utf8) else { throw AIError.badResponse }
            line.removeAll(keepingCapacity: true)
            if first { first = false; if value.first == "\u{feff}" { value.removeFirst() } }
            if value.isEmpty {
                if !event.isEmpty { event.removeLast(); output.append(event); event = "" }
            } else if value.hasPrefix("data:") || value == "data" {
                var body = value.dropFirst(5)
                if body.first == " " { body = body.dropFirst() }
                guard event.utf8.count + body.utf8.count < 131_072 else { throw AIError.limit }
                event += body + "\n"
            }
        }
        return output
    }
}

struct OpenAIStream {
    private struct Frame: Decodable {
        struct Usage: Decodable { let total_tokens: Int? }
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct Call: Decodable {
                    struct Function: Decodable { let name: String?; let arguments: String? }
                    let index: Int; let id: String?; let type: String?; let function: Function?
                }
                let content: String?; let tool_calls: [Call]?; let refusal: String?
            }
            let index: Int; let delta: Delta; let finish_reason: String?
        }
        let choices: [Choice]; let usage: Usage?
    }
    private struct Partial { var id = "", name = "", args = "" }
    private var reader = SSEReader()
    private var partial: [Int: Partial] = [:]
    private var finish: String?
    private var text = ""
    private var usage: Int?
    private(set) var done = false

    mutating func push(_ bytes: Data) throws -> String {
        var delta = ""
        for data in try reader.push(bytes) {
            guard !done else { throw AIError.badResponse }
            if data == "[DONE]" { done = true; continue }
            guard let frame = try? JSONDecoder().decode(Frame.self, from: Data(data.utf8)) else { throw AIError.badResponse }
            if let tokens = frame.usage?.total_tokens {
                guard tokens >= 0 else { throw AIError.badResponse }
                usage = tokens
            }
            if frame.choices.isEmpty { continue }
            guard finish == nil, frame.choices.count == 1, let choice = frame.choices.first, choice.index == 0,
                  choice.delta.refusal == nil else { throw AIError.badResponse }
            if let piece = choice.delta.content {
                guard text.utf8.count + piece.utf8.count <= 65_536 else { throw AIError.limit }
                text += piece; delta += piece
            }
            for piece in choice.delta.tool_calls ?? [] {
                guard (0..<6).contains(piece.index), piece.type == nil || piece.type == "function" else { throw AIError.invalidTool }
                var item = partial[piece.index] ?? Partial()
                if let id = piece.id {
                    guard item.id.isEmpty || item.id == id, id.utf8.count <= 200 else { throw AIError.invalidTool }
                    item.id = id
                }
                item.name += piece.function?.name ?? ""
                item.args += piece.function?.arguments ?? ""
                guard item.name.utf8.count <= 80, item.args.utf8.count <= 4096 else { throw AIError.limit }
                partial[piece.index] = item
            }
            finish = choice.finish_reason
        }
        return delta
    }

    func result() throws -> ModelReply {
        guard done, finish == (partial.isEmpty ? "stop" : "tool_calls") else { throw AIError.incomplete }
        var ids = Set<String>()
        let calls = try (0..<partial.count).map { index -> ModelCall in
            guard let item = partial[index], !item.id.isEmpty, ids.insert(item.id).inserted else { throw AIError.invalidTool }
            let command = try CinemaCommand.parse(name: item.name, arguments: item.args)
            return ModelCall(id: item.id, command: command, arguments: item.args)
        }
        return ModelReply(text: text, calls: calls, tokens: usage)
    }
}
