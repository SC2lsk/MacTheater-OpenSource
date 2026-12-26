import Foundation
import Testing
@testable import M11AI

private actor Fixture: AIProvider {
    let frames: [String]
    var requests = 0
    var executed: [CinemaCommand] = []
    init(_ frames: [String]) { self.frames = frames }
    func respond(messages: [AIMessage], allowed: Set<CinemaTool>, delta: @escaping @Sendable (String) async -> Void) async throws -> ModelReply {
        guard requests < frames.count else { throw AIError.unavailable }
        let frame = frames[requests]; requests += 1
        var stream = OpenAIStream()
        _ = try stream.push(Data(frame.utf8))
        return try stream.result()
    }
    func execute(_ command: CinemaCommand) -> String {
        executed.append(command); return "paused"
    }
}

private let pauseFrame = #"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call1","function":{"name":"set_paused","arguments":"{\"paused\":true}"}}]},"finish_reason":"tool_calls"}]}"# + "\n\ndata: [DONE]\n\n"
private let endFrame = #"data: {"choices":[{"index":0,"delta":{"content":"完成"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"

private actor ScriptedContextProvider: AIProvider {
    var script: [ModelReply]
    private(set) var seen: [[AIMessage]] = []
    init(_ script: [ModelReply]) { self.script = script }
    func respond(messages: [AIMessage], allowed: Set<CinemaTool>,
                 delta: @escaping @Sendable (String) async -> Void) async throws -> ModelReply {
        seen.append(messages)
        guard !script.isEmpty else { throw AIError.unavailable }
        return script.removeFirst()
    }
}

private actor FailSecondTool {
    private var calls = 0
    func run() throws -> String {
        calls += 1
        if calls == 1 { return "first result" }
        throw AIError.unavailable
    }
}

@Test func turnDeduplicatesAndBindsContent() async throws {
    let provider = Fixture([pauseFrame, endFrame])
    let engine = TurnEngine(provider: provider) { _, call in await provider.execute(call) }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let value = try await engine.send(key, text: "暂停", allowed: [.pause])
    #expect(value.text == "完成" && value.results == ["paused"])
    _ = try await engine.send(key, text: "暂停", allowed: [.pause])
    #expect(await provider.executed == [.setPaused(true)])
    #expect(await provider.requests == 2)
    await #expect(throws: AIError.conflict) { try await engine.send(key, text: "重放", allowed: [.pause]) }
}

@Test func noExecutionOnDisconnectOrDisabledTool() async throws {
    for frame in [pauseFrame, String(pauseFrame.dropLast(15))] {
        let provider = Fixture([frame])
        let engine = TurnEngine(provider: provider) { _, call in await provider.execute(call) }
        let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
        await #expect(throws: AIError.self) { try await engine.send(key, text: "暂停", allowed: frame == pauseFrame ? [] : [.pause]) }
        #expect(await provider.executed.isEmpty)
    }
}

@Test func repeatedCallDoesNotRepeatWrite() async throws {
    let provider = Fixture([pauseFrame, pauseFrame])
    let engine = TurnEngine(provider: provider) { _, call in await provider.execute(call) }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let result = try await engine.send(key, text: "暂停", allowed: [.pause])
    #expect(result.issue == .invalidTool && result.results == ["paused"])
    #expect(await provider.executed.count == 1)
}

/// A long-lived engine used to throw `AIError.limit` forever after 128 turns: every new request
/// was rejected and the user had no way to continue. The bounded window must evict only terminal
/// receipts and must still recognise an evicted request so it can never re-run the model/tools.
@Test func longSessionHistoryIsBoundedWithoutWedging() async throws {
    let provider = Fixture(Array(repeating: endFrame, count: 129))
    let engine = TurnEngine(provider: provider) { _, call in await provider.execute(call) }
    let device = UUID(), session = UUID()
    let first = TurnKey(device: device, session: session, request: UUID())
    var last = first
    for index in 0..<129 {
        let key = index == 0 ? first : TurnKey(device: device, session: session, request: UUID())
        _ = try await engine.send(key, text: "turn \(index)", allowed: [])
        last = key
    }
    #expect(await provider.requests == 129)
    let records = await engine.recordCount
    let tombstones = await engine.tombstoneCount
    #expect(records == 128 && tombstones == 1)

    // The evicted request is recognised by its keyed digest and allowed set, but is not re-run.
    let before = await provider.requests
    await #expect(throws: AIError.resultExpired) { try await engine.send(first, text: "turn 0", allowed: []) }
    await #expect(throws: AIError.conflict) { try await engine.send(first, text: "changed", allowed: []) }
    await #expect(throws: AIError.conflict) { try await engine.send(first, text: "turn 0", allowed: [.pause]) }
    #expect(await provider.requests == before)

    // A retained request still returns its original result without a second model call.
    let reply = try await engine.send(last, text: "turn 128", allowed: [])
    #expect(reply.text == "完成")
    #expect(await provider.requests == before)
}

/// Evicting a terminal write receipt must not lose the "already executed" fact, and exhausting
/// both the full-result and tombstone budgets must fail explicitly instead of forgetting a key
/// (which would let a replay execute the write a second time).
@Test func evictedWriteReceiptNeverExecutesAgainAndCapacityIsExplicit() async throws {
    // k1 is a two-step turn (tool call + final text), so it reads pauseFrame and one endFrame.
    let provider = Fixture([pauseFrame, endFrame, endFrame, endFrame, endFrame])
    let engine = TurnEngine(provider: provider, execute: { _, call in await provider.execute(call) },
                            historyLimit: 2, tombstoneLimit: 2)
    let device = UUID(), session = UUID()
    func key() -> TurnKey { TurnKey(device: device, session: session, request: UUID()) }
    let k1 = key(), k2 = key(), k3 = key(), k4 = key(), k5 = key()

    _ = try await engine.send(k1, text: "暂停 1", allowed: [.pause])
    #expect(await provider.executed == [.setPaused(true)])
    _ = try await engine.send(k2, text: "查询 2", allowed: [])
    _ = try await engine.send(k3, text: "查询 3", allowed: [])
    let records = await engine.recordCount
    let tombstones = await engine.tombstoneCount
    #expect(records == 2 && tombstones == 1)

    let before = await provider.requests
    await #expect(throws: AIError.resultExpired) { try await engine.send(k1, text: "暂停 1", allowed: [.pause]) }
    #expect(await provider.executed == [.setPaused(true)])
    #expect(await provider.requests == before)

    _ = try await engine.send(k4, text: "查询 4", allowed: [])
    let tombstonesFull = await engine.tombstoneCount
    #expect(tombstonesFull == 2)
    await #expect(throws: AIError.sessionFull) { try await engine.send(k5, text: "查询 5", allowed: []) }
    #expect(await provider.requests == 5)
    // The retained receipt is still replayable and the refusal created no record.
    let replay = try await engine.send(k4, text: "查询 4", allowed: [])
    #expect(replay.text == "完成")
    #expect(await provider.requests == 5)
    let afterRefusal = await engine.recordCount
    #expect(afterRefusal == 2)
}

@Test func contextUsageAndCompressionManageThe128kWindow() async throws {
    #expect(TurnEngine.contextTokenLimit == 131_072)
    #expect(TurnEngine.maxToolCallsPerTurn == 24)
    let device = UUID(), session = UUID()
    func key() -> TurnKey { TurnKey(device: device, session: session, request: UUID()) }

    // context_usage is handled by TurnEngine itself (no external execute), and its last
    // provider total_tokens is reflected in the tool result.
    let usageCall = ModelReply(text: "", calls: [ModelCall(id: "ctx-1", command: .contextUsage, arguments: "{}")],
                               tokens: 5_000)
    let continuation = ModelReply(text: "继续完成", calls: [], tokens: 6_000)
    let firstProvider = ScriptedContextProvider([usageCall, ModelReply(text: "完成", calls: [], tokens: 5_500), continuation])
    let firstEngine = TurnEngine(provider: firstProvider) { _, _ in "unused" }
    let first = try await firstEngine.send(key(), text: "看看上下文", allowed: [.contextUsage])
    #expect(first.text == "完成" && first.results.count == 1)
    #expect(first.results[0].contains("131072") && first.results[0].contains("5000"))
    #expect(!first.context.isEmpty)
    // The transcript is passed explicitly by CinemaAI to the next user turn.
    let second = try await firstEngine.send(key(), text: "继续", allowed: [.contextUsage],
                                            conversation: first.context)
    #expect(second.text == "继续完成")
    let firstSeen = await firstProvider.seen
    #expect(firstSeen.count == 3)
    #expect(firstSeen[2].count > firstSeen[0].count)
    #expect(firstSeen[2].contains { message in
        if case .user(let text) = message { return text == "看看上下文" }
        return false
    })

    // compress_context asks the same provider for a summary, replaces the old transcript with
    // that summary (so the next request is much smaller), then continues the task.
    let compressCall = ModelReply(text: "", calls: [ModelCall(id: "cmp-1", command: .compressContext, arguments: "{}")],
                                  tokens: 60_000)
    let summary = ModelReply(text: "摘要：用户正在检查下载。", calls: [], tokens: 900)
    let finish = ModelReply(text: "压缩后完成", calls: [], tokens: 1_200)
    let compressProvider = ScriptedContextProvider([compressCall, summary, finish])
    let compressEngine = TurnEngine(provider: compressProvider) { _, _ in "unused" }
    let compressed = try await compressEngine.send(key(), text: "长任务", allowed: [.compressContext])
    #expect(compressed.text == "压缩后完成")
    #expect(compressed.context.count == 2)
    if case .user(let text) = compressed.context[0] {
        #expect(text.contains("上下文压缩摘要") && text.contains("摘要：用户正在检查下载。"))
    } else {
        Issue.record("compressed context should be one user summary message")
    }
    let compressSeen = await compressProvider.seen
    #expect(compressSeen.count == 3)
    #expect(compressSeen[2].count == 1)

    // 24 tool calls are allowed; a 25th in one model response is refused before executing.
    let tooMany = ModelReply(text: "", calls: (0..<25).map { index in
        ModelCall(id: "many-\(index)", command: .contextUsage, arguments: "{}")
    }, tokens: 100)
    let limitEngine = TurnEngine(provider: ScriptedContextProvider([tooMany])) { _, _ in "unused" }
    await #expect(throws: AIError.limit) {
        try await limitEngine.send(key(), text: "太多工具", allowed: [.contextUsage])
    }

    // The 128k window is enforced against provider-reported total_tokens for a single request.
    let oversized = ModelReply(text: "", calls: [], tokens: TurnEngine.contextTokenLimit + 1)
    let overEngine = TurnEngine(provider: ScriptedContextProvider([oversized])) { _, _ in "unused" }
    await #expect(throws: AIError.limit) {
        try await overEngine.send(key(), text: "超长上下文", allowed: [.contextUsage])
    }
}

@Test func partialToolFailureNeverReturnsDanglingContext() async throws {
    let calls = [
        ModelCall(id: "p1", command: .appState, arguments: "{}"),
        ModelCall(id: "p2", command: .appState, arguments: "{}"),
    ]
    let provider = ScriptedContextProvider([ModelReply(text: "", calls: calls, tokens: 100)])
    let failing = FailSecondTool()
    let engine = TurnEngine(provider: provider) { _, _ in try await failing.run() }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let reply = try await engine.send(key, text: "两个工具", allowed: [.appState])
    #expect(reply.issue == .unavailable)
    #expect(reply.results == ["first result"])
    #expect(reply.context.isEmpty, "partial tool batch must not become next-turn history")
}
