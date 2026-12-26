// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M11AI

/// Byte stream rather than decoded events: exercise real provider decoders with
/// arbitrarily split UTF-8. No sockets, secrets, timers or tool execution.
actor ScriptedProvider {
    enum Failure: Error { case disconnected }
    enum Step: Sendable { case bytes(Data), disconnect, waitForCancel }
    private let script: [Step]
    private(set) var delivered = 0
    init(_ script: [Step]) { self.script = script }

    func replay(_ receive: @Sendable (Data) async throws -> Void) async throws {
        for step in script {
            try Task.checkCancellation()
            switch step {
            case .bytes(let bytes): try await receive(bytes); delivered += 1
            case .disconnect: throw Failure.disconnected
            case .waitForCancel: try await Task.sleep(for: .seconds(5)); throw Failure.disconnected
            }
        }
        try Task.checkCancellation()
    }
}

private actor Sink {
    var data = Data()
    func append(_ bytes: Data) { data.append(bytes) }
}

private let frame = Data("data: {\"tool\":\"播放状态\"}\n\ndata: [DONE]\n\n".utf8)

@Test func completeResponse() async throws {
    let sink = Sink(), provider = ScriptedProvider([.bytes(frame)])
    try await provider.replay { await sink.append($0) }
    #expect(await sink.data == frame)
    #expect(await provider.delivered == 1)
}

@Test func fragmentedResponse() async throws {
    let sink = Sink(), provider = ScriptedProvider(frame.map { .bytes(Data([$0])) })
    try await provider.replay { await sink.append($0) }
    #expect(await sink.data == frame)
    #expect(await provider.delivered == frame.count)
}

@Test func interruptedResponse() async throws {
    let provider = ScriptedProvider([.bytes(frame.prefix(4)), .disconnect, .bytes(frame)])
    do { try await provider.replay { _ in }; Issue.record("unexpected EOF success") }
    catch ScriptedProvider.Failure.disconnected { }
    #expect(await provider.delivered == 1)
}

@Test func cancelResponse() async throws {
    let provider = ScriptedProvider([.bytes(frame.prefix(4)), .waitForCancel, .bytes(frame)])
    let task = Task { try await provider.replay { _ in } }
    let limit = ContinuousClock.now + .seconds(2)
    while await provider.delivered == 0 && ContinuousClock.now < limit { await Task.yield() }
    task.cancel()
    do { try await task.value; Issue.record("unexpected success after cancellation") }
    catch is CancellationError { }
    #expect(await provider.delivered == 1)
}
