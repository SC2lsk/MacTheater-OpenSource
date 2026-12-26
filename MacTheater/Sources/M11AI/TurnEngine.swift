// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit

public struct TurnKey: Hashable, Sendable {
    public let device, session, request: UUID
    public init(device: UUID, session: UUID, request: UUID) {
        self.device = device; self.session = session; self.request = request
    }
}

public struct TurnReply: Sendable {
    public let text: String
    /// Authoritative readbacks, separate from model-authored prose.
    public let results: [String]
    public let issue: AIError?
    /// The assistant/user/tool transcript after this turn (including any compression summary).
    /// CinemaAI passes it back as `history` on the next turn so context survives engine rebuilds.
    public var context: [AIMessage] = []
}

/// In-process A1 only. One active turn, no implicit retries, no persistent chat.
/// A durable action ledger is required before exposing any write to remote users.
///
/// Turn receipts are bounded so a long-lived engine cannot wedge after a fixed number of turns:
/// at most `historyLimit` full results are kept (FIFO). Evicting a terminal result leaves a
/// tombstone with the keyed request digest and allowed tool set, so replaying the same
/// (device, session, request, text, allowed) after eviction is still recognised:
///   * same digest + allowed -> `AIError.resultExpired` (never calls the model or a tool again)
///   * different digest/allowed -> `AIError.conflict`
/// Once the tombstone budget is exhausted, new turns fail with `AIError.sessionFull` rather than
/// silently forgetting a request and re-executing it. A new engine (new prompt/endpoint) starts
/// a new in-memory window.
public actor TurnEngine {
    /// The 1.5.0.15 context window: 128k tokens (131072), checked against each provider call's
    /// reported total_tokens. `context_usage` reports progress against this budget.
    public static let contextTokenLimit = 131_072
    public static let maxToolCallsPerTurn = 24
    public static let turnDeadline: Duration = .seconds(300)

    public typealias Execute = @Sendable (TurnKey, CinemaCommand) async throws -> String
    /// 可选：为一次刚执行的工具调用取回要随下一轮模型请求发送的图片（1.5.0 多模态）。
    public typealias Attachments = @Sendable (TurnKey, CinemaCommand) async -> [AIImage]
    private let provider: any AIProvider
    private let execute: Execute
    private let attachments: Attachments?
    private let digestKey = SymmetricKey(size: .bits256)
    private struct Record {
        let digest: Data
        let allowed: Set<CinemaTool>
        let result: Result<TurnReply, any Error>
    }
    private struct Tombstone {
        let digest: Data
        let allowed: Set<CinemaTool>
    }
    private var history: [TurnKey: Record] = [:]
    private var order: [TurnKey] = []
    private var tombstones: [TurnKey: Tombstone] = [:]
    private var active: (TurnKey, Task<TurnReply, any Error>)?
    private let historyLimit: Int
    private let tombstoneLimit: Int

    public init(provider: any AIProvider, execute: @escaping Execute, attachments: Attachments? = nil,
                historyLimit: Int = 128, tombstoneLimit: Int = 8192) {
        self.provider = provider; self.execute = execute; self.attachments = attachments
        self.historyLimit = max(1, historyLimit)
        self.tombstoneLimit = max(1, tombstoneLimit)
    }

    /// Full turn receipts retained; bounded by `historyLimit`.
    var recordCount: Int { history.count }
    /// Compact terminal tombstones retained; bounded by `tombstoneLimit`.
    var tombstoneCount: Int { tombstones.count }

    public func cancel(_ key: TurnKey) {
        if active?.0 == key { active?.1.cancel() }
    }

    /// Moves the oldest full result into a digest-only tombstone. Only terminal records are in
    /// `history` (a record is stored after its task has finished), so this can never evict a
    /// turn whose side effects are still being decided.
    private func evictOldest() throws {
        guard let oldest = order.first, let row = history[oldest] else { throw AIError.sessionFull }
        guard tombstones.count < tombstoneLimit else { throw AIError.sessionFull }
        order.removeFirst()
        history[oldest] = nil
        tombstones[oldest] = Tombstone(digest: row.digest, allowed: row.allowed)
    }

    public func send(_ key: TurnKey, text: String, allowed: Set<CinemaTool>,
                     conversation: [AIMessage] = [],
                     delta: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> TurnReply {
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 8192 else { throw AIError.limit }
        let digest = Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: digestKey))
        if let previous = history[key] {
            guard previous.digest == digest, previous.allowed == allowed else { throw AIError.conflict }
            return try previous.result.get()
        }
        if let old = tombstones[key] {
            guard old.digest == digest, old.allowed == allowed else { throw AIError.conflict }
            throw AIError.resultExpired
        }
        guard active == nil else { throw AIError.busy }
        if history.count >= historyLimit { try evictOldest() }
        let task = Task { [provider, execute, attachments] in
            try await Self.run(key, text: text, allowed: allowed, history: conversation,
                                provider: provider, execute: execute,
                                attachments: attachments, delta: delta)
        }
        active = (key, task)
        let value = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        history[key] = Record(digest: digest, allowed: allowed, result: value)
        order.append(key)
        active = nil
        return try value.get()
    }

    private static func run(_ key: TurnKey, text: String, allowed: Set<CinemaTool>,
                            history: [AIMessage], provider: any AIProvider,
                            execute: Execute, attachments: Attachments? = nil,
                            delta: @escaping @Sendable (String) async -> Void) async throws -> TurnReply {
        let deadline = ContinuousClock.now + Self.turnDeadline
        var messages: [AIMessage] = history + [.user(text)]
        var seen = Set<String>(), results: [String] = []
        var writes = Set<CinemaTool>()
        var pendingCompression = false
        do {
            while true {
                try Task.checkCancellation()
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero else { throw AIError.timedOut }
                let history = messages
                let reply = try await withThrowingTaskGroup(of: ModelReply.self) { group in
                    group.addTask { try await provider.respond(messages: history, allowed: allowed, delta: delta) }
                    group.addTask {
                        try await Task.sleep(for: min(remaining, .seconds(30)))
                        throw AIError.timedOut
                    }
                    defer { group.cancelAll() }
                    guard let reply = try await group.next() else { throw AIError.incomplete }
                    return reply
                }
                try Task.checkCancellation()
                if let count = reply.tokens {
                    guard count >= 0, count <= Self.contextTokenLimit else { throw AIError.limit }
                }
                if reply.calls.isEmpty {
                    // Keep the final assistant answer in the returned transcript; CinemaAI feeds
                    // it back on the next user turn so the conversation has real memory.
                    messages.append(.assistant(reply))
                    return TurnReply(text: reply.text, results: results, issue: nil, context: messages)
                }
                guard reply.calls.count <= Self.maxToolCallsPerTurn - seen.count else { throw AIError.limit }
                // Validate the entire batch before the first effect, including duplicate writes.
                for call in reply.calls {
                    guard allowed.contains(call.command.tool) else { throw AIError.denied }
                    guard seen.insert(call.id).inserted else { throw AIError.invalidTool }
                    if call.command.tool.writes, !call.command.repeatableInTurn,
                       !writes.insert(call.command.tool).inserted { throw AIError.invalidTool }
                }
                messages.append(.assistant(reply))
                for call in reply.calls {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw AIError.timedOut }
                    let result: String
                    var attachmentImages: [AIImage] = []
                    switch call.command {
                    case .contextUsage:
                        result = Self.contextUsageText(messages: messages, replyTokens: reply.tokens)
                    case .compressContext:
                        result = "已收到压缩请求；正在生成本轮上下文的摘要，随后继续当前任务。"
                        pendingCompression = true
                    default:
                        result = try await execute(key, call.command)
                        attachmentImages = await attachments?(key, call.command) ?? []
                    }
                    results.append(result)
                    guard result.utf8.count <= 8192 else { throw AIError.limit }
                    messages.append(.result(id: call.id, value: result))
                    for image in attachmentImages { messages.append(.image(image)) }
                }
                if pendingCompression {
                    pendingCompression = false
                    let before = messages.count
                    let instruction = """
                    请把以上全部对话上下文压缩成一份可继续工作的中文摘要，供后续模型轮次继续使用。保留：用户目标与未完成事项；已执行的操作和工具结果（不得编造）；待确认步骤以及约束。删除寒暄、重复内容和冗长工具原文。直接用要点输出摘要正文，不要调用工具，也不要说明你在压缩。
                    """
                    if let compressed = try? await provider.respond(
                        messages: messages + [.user(instruction)], allowed: [], delta: { _ in }
                    ), !compressed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        let summary = String(compressed.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20_000))
                        messages = [.user("""
                        【上下文压缩摘要】（压缩前上下文 \(before) 条消息）
                        \(summary)

                        请基于以上摘要继续完成当前任务；若摘要与最新工具结果冲突，以最新结果为准。
                        """)]
                    } else {
                        messages.append(.user("上下文压缩失败，原上下文仍然保留。请稍后重试，或继续当前任务。"))
                    }
                }
            }
        } catch {
            if error is CancellationError { throw CancellationError() }
            let issue = error as? AIError ?? .unavailable
            guard !results.isEmpty else { throw issue }
            // A partially executed tool batch can leave assistant tool_calls without matching
            // results. Never hand that protocol-invalid transcript to CinemaAI as saved context.
            return TurnReply(text: "", results: results, issue: issue)
        }
    }

    /// Last provider-reported total_tokens (input + output) is the most trustworthy occupancy
    /// signal. Providers without usage frames fall back to a deliberately rough UTF-8 estimate.
    private static func contextUsageText(messages: [AIMessage], replyTokens: Int?) -> String {
        let used: Int
        let source: String
        if let replyTokens {
            used = min(Self.contextTokenLimit, max(0, replyTokens))
            source = "模型上报 total_tokens"
        } else {
            used = min(Self.contextTokenLimit, Self.estimatedTokens(messages) + 3_800)
            source = "估算（消息估算 + 约 3800 系统提示词与工具开销）"
        }
        let percent = Int((Double(used) / Double(Self.contextTokenLimit) * 100).rounded())
        let remaining = max(0, Self.contextTokenLimit - used)
        return "上下文占用：约 \(used) / \(Self.contextTokenLimit) tokens（\(percent)%）；来源：\(source)；当前消息 \(messages.count) 条；距上限约 \(remaining) tokens。接近上限或继续长任务前请调用 compress_context。"
    }

    private static func estimatedTokens(_ messages: [AIMessage]) -> Int {
        var bytes = 0, images = 0
        func add(_ text: String) { bytes += text.utf8.count }
        for message in messages {
            switch message {
            case .user(let text), .result(_, let text): add(text)
            case .assistant(let reply):
                add(reply.text)
                for call in reply.calls { add(call.arguments) }
            case .image(let image):
                // Image tokens do not equal JPEG bytes; use a small fixed allowance instead.
                _ = image
                images += 1
            }
        }
        return bytes / 3 + images * 1_024
    }
}
