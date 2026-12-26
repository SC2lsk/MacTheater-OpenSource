// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0 AI 工具（T084 子集）：用真实 M11AI 的逐轮 allowed 策略 / TurnEngine 与真实 ActionLedger，
// 验证新写工具的暴露边界、R1 账本闸门（consume → preflight → abandon/unknown）与不重放。
// 说明：执行器由测试夹具实现（与 CinemaAI 各 R1 分支同形），不是 CinemaAI 本体；
// CinemaAI 的 SwiftUI/真模型路径只做编译验证；本测试覆盖策略与账本边界。
import Foundation
import Testing
@testable import M11AI
@testable import AIToolSupport

private func toolFrame(_ name: String, _ arguments: String, id: String = "call_gate") throws -> String {
    let object: [String: Any] = ["choices": [[
        "index": 0,
        "delta": ["tool_calls": [[
            "index": 0, "id": id, "type": "function",
            "function": ["name": name, "arguments": arguments],
        ]]],
        "finish_reason": "tool_calls",
    ]]]
    let data = try JSONSerialization.data(withJSONObject: object)
    return "data: " + String(decoding: data, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
}


/// Providers include the editable system prompt (which names every tool) in the body, so
/// "was this tool offered?" must inspect the `tools` array, not the raw JSON text.
private func offeredToolNames(_ body: Data) -> [String] {
    guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
          let tools = object["tools"] as? [[String: Any]] else { return [] }
    return tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
}

private let endFrame = #"data: {"choices":[{"index":0,"delta":{"content":"完成"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"

private actor GateProvider: AIProvider {
    var frames: [String]
    var requests = 0
    init(_ frames: [String]) { self.frames = frames }
    func respond(messages: [AIMessage], allowed: Set<CinemaTool>,
                 delta: @escaping @Sendable (String) async -> Void) async throws -> ModelReply {
        guard requests < frames.count else { throw AIError.unavailable }
        let frame = frames[requests]; requests += 1
        var stream = OpenAIStream()
        _ = try stream.push(Data(frame.utf8))
        return try stream.result()
    }
}

private func tempRoot() -> URL {
    // macOS `NSTemporaryDirectory()` starts with the `/var` symlink and Foundation's
    // `resolvingSymlinksInPath()` leaves it alone here; ActionLedger opens its files with
    // O_NOFOLLOW/sqlite NOFOLLOW, so resolve the real `/private/var` path with realpath.
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("mt-aitools-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    guard let raw = realpath(url.path, nil) else { return url }
    defer { free(raw) }
    return URL(fileURLWithPath: String(cString: raw), isDirectory: true)
}

/// Mirrors the shape of CinemaAI's new R1 branches: real ActionLedger consume → recheck →
/// dispatch → readback → complete/abandon. Grant/key/current checks are the host's job and
/// are only exercised structurally by the M13Shell/CinemaAI review (see report).
@MainActor private final class LedgerExecutor {
    let ledger: ActionLedger
    let device = UUID(), session = UUID(), grant = UUID(), player = UUID()
    var dispatched: [CinemaCommand] = []
    var failReadback = false
    init(ledger: ActionLedger) { self.ledger = ledger }

    func execute(_ key: TurnKey, _ command: CinemaCommand) async throws -> String {
        let effect: ActionLedger.Effect
        let digest: String
        switch command {
        case .seekPlayback(let delta): effect = .seek; digest = "seek:\(delta)"
        case .downloadAction(let index, let pause): effect = pause ? .downloadPause : .downloadResume; digest = "download:\(index):\(pause)"
        default: throw AIError.denied
        }
        let binding = ActionLedger.Binding(device: device, session: session, request: key.request,
                                           effect: effect, target: player, grant: grant,
                                           parameterDigest: Data(digest.utf8))
        try await ledger.consume(binding)
        if Task.isCancelled {
            try? await ledger.abandon(binding)
            throw CancellationError()
        }
        // Preflight would recheck key == current, authorized, grant, switch and target here.
        do {
            dispatched.append(command)
            if failReadback { throw AIError.unavailable }
        } catch {
            try? await ledger.complete(binding, confirmed: false)
            throw error
        }
        try await ledger.complete(binding, confirmed: true)
        return "已确认"
    }
}

@MainActor @Test func policyControlsWhichNewWritesTheProviderSees() async throws {
    let seekFrame = try toolFrame("seek_playback", #"{"deltaSeconds":10}"#)
    let downloadFrame = try toolFrame("download_action", #"{"index":2,"pause":true}"#)
    let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/v1/chat/completions")!, model: "demo")

    // 1.5.0 全授权：默认全部工具开放；被用户在工具页停用的工具才不给模型。
    let off = CinemaToolAccess(disabled: [.seekPlayback, .downloadAction]).allowed()
    #expect(!off.contains(.seekPlayback) && !off.contains(.downloadAction))
    #expect(off.isSuperset(of: [.appState, .playback, .downloads, .pause, .workspace, .runCommand]))
    let offRequest = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("前进 10 秒")], allowed: off)
    let offRaw = String(decoding: try #require(offRequest.httpBody), as: UTF8.self)
    let offOffered = offeredToolNames(try #require(offRequest.httpBody))
    #expect(!offOffered.contains("seek_playback") && !offOffered.contains("download_action"))
    let offLedger = try ActionLedger(directory: tempRoot())
    let offExecutor = LedgerExecutor(ledger: offLedger)
    let offProvider = GateProvider([seekFrame])
    let offEngine = TurnEngine(provider: offProvider) { key, command in try await offExecutor.execute(key, command) }
    await #expect(throws: AIError.self) {
        try await offEngine.send(TurnKey(device: UUID(), session: UUID(), request: UUID()), text: "前进 10 秒", allowed: off)
    }
    #expect(offExecutor.dispatched.isEmpty, "a fabricated call is refused before execution")
    #expect(try await offLedger.uncertain().isEmpty, "refused-before-ledger leaves no intent")

    // 默认全开：seek / download 等工具无需逐轮开关即可出现并执行一次（仍走账本）。
    let on = CinemaToolAccess().allowed()
    #expect(on.isSuperset(of: Set<CinemaTool>([.seekPlayback, .downloadAction, .pause])))
    let onRequest = try OpenAIProvider.request(endpoint: endpoint, key: "fixture", messages: [.user("前进 10 秒")], allowed: on)
    let _ = String(decoding: try #require(onRequest.httpBody), as: UTF8.self)
    let onOffered = offeredToolNames(try #require(onRequest.httpBody))
    #expect(onOffered.contains("seek_playback") && onOffered.contains("download_action"))
    let ledger = try ActionLedger(directory: tempRoot())
    let executor = LedgerExecutor(ledger: ledger)
    let provider = GateProvider([seekFrame, endFrame])
    let engine = TurnEngine(provider: provider) { key, command in try await executor.execute(key, command) }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let reply = try await engine.send(key, text: "前进 10 秒", allowed: on)
    #expect(reply.text == "完成" && reply.results == ["已确认"])
    #expect(executor.dispatched == [.seekPlayback(10)])
    #expect(try await ledger.uncertain().isEmpty)

    // The same per-turn engine + ledger also runs a download control call (a different slot).
    let downloadProvider = GateProvider([downloadFrame, endFrame])
    let downloadEngine = TurnEngine(provider: downloadProvider) { key, command in try await executor.execute(key, command) }
    let downloadKey = TurnKey(device: key.device, session: key.session, request: UUID())
    let downloadReply = try await downloadEngine.send(downloadKey, text: "暂停第二个", allowed: on)
    #expect(downloadReply.text == "完成" && executor.dispatched == [.seekPlayback(10), .downloadAction(index: 2, pause: true)])
    #expect(try await ledger.uncertain().isEmpty)
    // A second call of the same write tool in one turn is refused by TurnEngine (no duplicate write).
    let repeatProvider = GateProvider([
        try toolFrame("download_action", #"{"index":2,"pause":true}"#, id: "call_gate_d1"),
        try toolFrame("download_action", #"{"index":2,"pause":true}"#, id: "call_gate_d2"),
    ])
    let repeatEngine = TurnEngine(provider: repeatProvider) { key, command in try await executor.execute(key, command) }
    let beforeRepeat = executor.dispatched.count
    _ = try? await repeatEngine.send(TurnKey(device: key.device, session: key.session, request: UUID()),
                                     text: "连按两次", allowed: on)
    #expect(executor.dispatched.count == beforeRepeat + 1, "duplicate write call in one turn is not executed")
}

@MainActor @Test func r1GateConflictsCancellationAndUnconfirmedAreConservative() async throws {
    let ledger = try ActionLedger(directory: tempRoot())
    let device = UUID(), session = UUID(), target = UUID(), grant = UUID()
    func binding(_ request: UUID, _ effect: ActionLedger.Effect, digest: Data? = nil) -> ActionLedger.Binding {
        var value = ActionLedger.Binding(device: device, session: session, request: request,
                                         effect: effect, target: target, grant: grant)
        value.parameterDigest = digest
        return value
    }

    let request = UUID()
    let seek = binding(request, .seek, digest: Data([1]))
    try await ledger.consume(seek)
    #expect(try await ledger.uncertain().isEmpty)
    // Same turn + same slot, changed params: primary-key conflict (cannot re-enter the ledger).
    await #expect(throws: ActionLedger.Issue.self) { try await ledger.consume(binding(request, .seek, digest: Data([2]))) }
    // Pause/resume slot `playback` is distinct from `seek`: both may be consumed in the same turn.
    let pause = binding(request, .pause)
    try await ledger.consume(pause)
    try await ledger.complete(pause, confirmed: true)

    // Pre-dispatch cancel: abandon => terminal cancelled, never unknown, not replayable or completable.
    try await ledger.abandon(seek)
    #expect(try await ledger.uncertain().isEmpty)
    await #expect(throws: ActionLedger.Issue.self) { try await ledger.consume(seek) }
    await #expect(throws: ActionLedger.Issue.self) { try await ledger.complete(seek, confirmed: true) }

    // Dispatched but unconfirmed: complete(false) => unknown; no later completion or replay.
    let request2 = UUID()
    let download = binding(request2, .downloadPause)
    try await ledger.consume(download)
    try await ledger.complete(download, confirmed: false)
    #expect(try await ledger.uncertain() == [download])
    await #expect(throws: ActionLedger.Issue.self) { try await ledger.complete(download, confirmed: true) }
    await #expect(throws: ActionLedger.Issue.self) { try await ledger.consume(download) }
    // downloadPause/downloadResume share the `download` slot (cannot flip twice in one turn)...
    await #expect(throws: ActionLedger.Issue.self) { try await ledger.consume(binding(request2, .downloadResume)) }
    // ...while seek in that same turn has its own slot and still succeeds.
    let seek2 = binding(request2, .seek)
    try await ledger.consume(seek2)
    try await ledger.complete(seek2, confirmed: true)

    // A cancelled consumer cannot create a new intent. Since nothing was inserted, a live retry
    // of the same binding is still allowed exactly once (no phantom approval/intent).
    let cancelledRequest = UUID()
    let cancelled = binding(cancelledRequest, .seek)
    let observed = await Task { () -> Bool in
        withUnsafeCurrentTask { $0?.cancel() }
        do { try await ledger.consume(cancelled); return false }
        catch is CancellationError { return true }
        catch { return false }
    }.value
    #expect(observed)
    #expect(try await ledger.uncertain() == [download])
    try await ledger.consume(cancelled)
    try await ledger.complete(cancelled, confirmed: true)
    #expect(try await ledger.uncertain() == [download])
    await ledger.close()
}

@MainActor @Test func turnEngineSeekChainVerifiesOrStaysUnknown() async throws {
    let seekFrame = try toolFrame("seek_playback", #"{"deltaSeconds":10}"#)
    let allowed = CinemaToolAccess().allowed()
    let ledger = try ActionLedger(directory: tempRoot())
    let executor = LedgerExecutor(ledger: ledger)
    let provider = GateProvider([seekFrame, endFrame])
    let engine = TurnEngine(provider: provider) { key, command in try await executor.execute(key, command) }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let reply = try await engine.send(key, text: "前进 10 秒", allowed: allowed)
    #expect(reply.text == "完成" && reply.results == ["已确认"])
    #expect(executor.dispatched == [.seekPlayback(10)])
    #expect(try await ledger.uncertain().isEmpty)
    // Same turn replay is answered from the TurnEngine receipt, never re-executed.
    _ = try await engine.send(key, text: "前进 10 秒", allowed: allowed)
    let replayRequests = await provider.requests
    #expect(executor.dispatched == [.seekPlayback(10)] && replayRequests == 2)

    // Dispatched then readback-failed: TurnEngine reports failure, ledger keeps `unknown`, and a
    // same-key retry is refused from history without a second dispatch.
    executor.failReadback = true
    let failKey = TurnKey(device: key.device, session: key.session, request: UUID())
    let failProvider = GateProvider([seekFrame])
    let failEngine = TurnEngine(provider: failProvider) { key, command in try await executor.execute(key, command) }
    await #expect(throws: AIError.self) { try await failEngine.send(failKey, text: "再前进 10 秒", allowed: allowed) }
    #expect(executor.dispatched == [.seekPlayback(10), .seekPlayback(10)])
    let unknown = try await ledger.uncertain()
    #expect(unknown.count == 1 && unknown[0].effect == .seek && unknown[0].request == failKey.request)
    await #expect(throws: AIError.self) { try await failEngine.send(failKey, text: "再前进 10 秒", allowed: allowed) }
    #expect(executor.dispatched.count == 2, "unknown write is never retried")
    #expect(await failProvider.requests == 1)
    #expect(try await ledger.uncertain() == unknown)
}
