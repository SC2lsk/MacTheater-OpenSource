// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M11AI

private func auditFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("audit-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder.resolvingSymlinksInPath()
}

@Test func auditRotationBoundary() async throws {
    let root = try auditFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let audit = AIAudit(directory: root)
    let now = Date(timeIntervalSinceReferenceDate: 900_000_000)
    let cutoff = now.addingTimeInterval(-30 * 86400)
    try await audit.record(key, tool: nil, event: .requested, now: cutoff.addingTimeInterval(-1))
    try await audit.record(key, tool: .pause, event: .intent, now: cutoff)
    try await audit.record(key, tool: .pause, event: .verified, now: now)
    let persisted = try await AIAudit(directory: root).query(session: nil, tool: nil, event: nil, now: now.addingTimeInterval(-1))
    #expect(persisted.map(\.event) == [.verified, .intent])
}

@Test func auditLegacyReadOnly() async throws {
    let root = try auditFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let audit = AIAudit(directory: root)
    for (event, seconds) in [(AIAudit.Event.requested, -31.0 * 86400), (.denied, -1)] {
        let row = AIAudit.Row(id: UUID(), device: key.device, session: key.session, request: key.request,
                              date: Date().addingTimeInterval(seconds), tool: nil, event: event)
        try JSONEncoder().encode(row).write(to: root.appendingPathComponent(row.id.uuidString + ".json"))
    }
    let unrelated = root.appendingPathComponent(UUID().uuidString + ".json")
    try Data("unknown".utf8).write(to: unrelated)
    try await audit.record(key, event: .finished)
    #expect(try await audit.recent().map(\.event) == [.finished, .denied])
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".json") }.count == 3)
    #expect(try Data(contentsOf: unrelated) == Data("unknown".utf8))
}

@Test func auditFilterBeforeLimit() async throws {
    let root = try auditFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let audit = AIAudit(directory: root)
    let first = TurnKey(device: UUID(), session: UUID(), request: UUID())
    let second = TurnKey(device: UUID(), session: UUID(), request: UUID())
    try await audit.record(first, tool: .pause, event: .denied)
    for _ in 0..<101 { try await audit.record(second, tool: .appState, event: .verified) }
    #expect(try await audit.recent().count == 100)
    let filtered = try await audit.query(session: first.session, tool: .pause, event: .denied)
    #expect(filtered.map(\.request) == [first.request])
    #expect(try await audit.query(session: first.session, tool: .appState, event: .denied).isEmpty)
}
