// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS
import Foundation
import Testing
@testable import M08Browser

@Test func m08AuditStreamsReplayThenClose() async {
    let states = BrowserStateHub()
    let events = BrowserEventHub()
    let initial = MTBrowserState(url: nil, title: "first", canGoBack: false, isLoading: true, lastError: nil)
    let next = MTBrowserState(url: nil, title: "second", canGoBack: false, isLoading: false, lastError: nil)
    states.publish(initial)
    var active = states.subscribe().makeAsyncIterator()
    var updates = events.subscribe().makeAsyncIterator()
    states.publish(next)
    events.publish(.exitRequested)
    states.finish()
    events.finish()
    states.publish(initial)
    #expect(await active.next()?.title == initial.title)
    #expect(await active.next()?.title == next.title)
    #expect(await active.next() == nil)
    #expect(await updates.next() == .exitRequested)
    #expect(await updates.next() == nil)
    #expect(states.snapshot().title == next.title)
    #expect(await m08AuditEndsPromptly(states.subscribe()))
    #expect(await m08AuditEndsPromptly(events.subscribe()))
}

private func m08AuditEndsPromptly<T: Sendable>(_ stream: AsyncStream<T>) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() == nil
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(1))
            return false
        }
        let finished = await group.next() ?? false
        group.cancelAll()
        return finished
    }
}

@Test func m08AuditRecentsNeverStoreURLCredentialsAndTrimLegacyEntries() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("m08-audit-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("recents.json")
    let credentialed = try #require(URL(string: "https://username:synthetic-password@example.test/"))
    let normal = try #require(URL(string: "https://example.test/watch?q=1"))
    var fresh = BrowserRecentsStore(fileURL: file)
    let privateRecorded = fresh.record(credentialed, title: "private")
    let publicRecorded = fresh.record(normal, title: "public")
    let saved = fresh.save()
    #expect(!privateRecorded)
    #expect(publicRecorded)
    try #require(saved)
    #expect(BrowserRecentsStore(fileURL: file).visits.map(\.url) == [normal.absoluteString])

    func entry(_ url: String) -> [String: String] {
        ["url": url, "title": "fixture", "visitedAt": "2026-01-01T00:00:00Z"]
    }
    let ordered = (0..<55).map { "https://example.test/\($0)" }
    let legacyEntries = [entry("about:blank"), entry(ordered[0])] + ordered.map(entry) + [entry(credentialed.absoluteString)]
    try JSONSerialization.data(withJSONObject: ["version": 1, "visits": legacyEntries]).write(to: file)
    let cleaned = BrowserRecentsStore(fileURL: file)
    #expect(cleaned.visits.map(\.url) == Array(ordered.prefix(BrowserRecentsStore.limit)))
    #expect(!((try String(contentsOf: file, encoding: .utf8)).contains("synthetic-password")))
    #expect(BrowserRecentsStore(fileURL: file).visits == cleaned.visits)
}
#endif
