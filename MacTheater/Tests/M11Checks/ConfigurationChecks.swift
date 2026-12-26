import Darwin
import Foundation
import Testing
@testable import M11AI

private final class MemorySecrets: AISecrets, @unchecked Sendable {
    let lock = NSLock()
    private var items: [String: String] = [:]
    func read(_ account: String) throws -> String {
        guard let value = lock.withLock({ items[account] }) else { throw AIError.configuration }
        return value
    }
    func write(_ key: String?, account: String) throws { lock.withLock { items[account] = key } }
}

@Test func credentialsAreBoundToExactEndpoint() throws {
    let a = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "demo")
    let b = try AIEndpoint(url: URL(string: "https://example.invalid/other")!, model: "demo")
    let c = try AIEndpoint(url: URL(string: "https://second.invalid/api")!, model: "demo")
    let vault = AIVault(store: MemorySecrets())
    try vault.save("test-fixture", for: a)
    #expect(try vault.key(for: a) == "test-fixture")
    for kind in [AIProtocol.gemini, .claude] {
        let other = try AIEndpoint(url: a.url, model: a.model, kind: kind)
        #expect(throws: AIError.configuration) { try vault.key(for: other) }
    }
    #expect(throws: AIError.configuration) { try vault.key(for: b) }
    #expect(throws: AIError.configuration) { try vault.key(for: c) }
    #expect(throws: AIError.configuration) { try vault.save("bad\nkey", for: a) }
    try vault.save("new-fixture", for: a)
    #expect(try vault.key(for: a) == "new-fixture")
    try vault.remove(for: a)
    #expect(throws: AIError.configuration) { try vault.key(for: a) }
}

@Test func fileVaultStoresAPIKeyWithoutKeychain() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-secrets-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let endpoint = try AIEndpoint(url: URL(string: "https://example.invalid/api")!, model: "demo")
    let vault = AIVault(directory: root)
    try vault.save("sk-test-fixture", for: endpoint)
    let reopened = AIVault(directory: root)
    #expect(try reopened.key(for: endpoint) == "sk-test-fixture")
    let file = root.appendingPathComponent("keys.json")
    var info = stat()
    #expect(lstat(file.path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    try reopened.remove(for: endpoint)
    #expect(throws: AIError.configuration) { try reopened.key(for: endpoint) }
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func auditIsMetadataOnly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let audit = AIAudit(directory: root)
    let key = TurnKey(device: UUID(), session: UUID(), request: UUID())
    try await audit.record(key, tool: .pause, event: .intent)
    try await audit.record(key, tool: .pause, event: .verified)
    let rows = try await audit.recent()
    #expect(rows.map(\.event) == [.verified, .intent])
    #expect(rows.allSatisfy { $0.request == key.request && $0.tool == "set_paused" })
}
