// SPDX-License-Identifier: GPL-3.0-or-later
// P0 security regression: switching or revoking a workspace root must invalidate every grant
// taken from the old root. A queued/in-flight old operation must be refused and the new root
// must never receive a write or leak a read from the previous root.
import Foundation
import Testing
@testable import M11AI
@testable import PanelSupport

private func securityScratch() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("mt-security-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // The store walks every component with O_NOFOLLOW; macOS /var is a symlink, so use the
    // real path (the same reason Tests/Workspace normalises its fixture root with realpath).
    guard let raw = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(raw) }
    let resolved = URL(fileURLWithPath: String(cString: raw), isDirectory: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resolved.path)
    return resolved
}

private func securityRoot(_ name: String, in scratch: URL) throws -> URL {
    let url = scratch.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
}

@MainActor
private func securityWait(upTo seconds: Double = 3, _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now >= deadline { return }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Test func switchingRootRejectsOldGrantsAndNeverTouchesNewRoot() async throws {
    let scratch = try securityScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let rootA = try securityRoot("rootA", in: scratch)
    let rootB = try securityRoot("rootB", in: scratch)
    let ledger = try ActionLedger(directory: scratch.appendingPathComponent("ledger"))
    let device = UUID(), session = UUID()
    let model = WorkspacePanelModel(ledger: ledger, device: device, session: session)
    try model.adopt(rootA)
    #expect(model.directory == rootA)

    model.path = "note.md"; model.mode = .write; model.approved = true
    let old = try #require(model.takeGrant())
    #expect(model.takeGrant() == nil, "a grant is single use")

    // Queue a write for root A, then switch root before the task gets to run.
    let key1 = TurnKey(device: device, session: session, request: UUID())
    let queued = Task { try await model.perform(old, command: .writeText("来自旧根"), key: key1, ledger: ledger) }
    try model.adopt(rootB)
    #expect(model.directory == rootB)
    await #expect(throws: AIError.self) { try await queued.value }
    // Even a direct, non-queued use of the old grant is refused after the switch.
    let key2 = TurnKey(device: device, session: session, request: UUID())
    await #expect(throws: AIError.self) {
        try await model.perform(old, command: .writeText("旧授权再次尝试"), key: key2, ledger: ledger)
    }
    #expect(!FileManager.default.fileExists(atPath: rootA.appendingPathComponent("note.md").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: rootB.path).isEmpty)
    #expect(try await ledger.uncertain().isEmpty, "a pre-effect refusal must not become 待核对")

    // A fresh grant for the new root works and writes only into the new root.
    model.path = "note.md"; model.mode = .write; model.approved = true
    let fresh = try #require(model.takeGrant())
    let key3 = TurnKey(device: device, session: session, request: UUID())
    let result = try await model.perform(fresh, command: .writeText("新根内容"), key: key3, ledger: ledger)
    #expect(result.contains("写入"))
    #expect(try String(contentsOf: rootB.appendingPathComponent("note.md"), encoding: .utf8) == "新根内容")
    #expect(!FileManager.default.fileExists(atPath: rootA.appendingPathComponent("note.md").path))
    #expect(try await ledger.uncertain().isEmpty)
}

@MainActor @Test func revokeAndRootSwitchRejectStaleGrantReads() async throws {
    let scratch = try securityScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let rootA = try securityRoot("rootA", in: scratch)
    let rootB = try securityRoot("rootB", in: scratch)
    let seedA = try WorkspaceStore(root: rootA)
    try seedA.write("来自 A 的机密", to: "secret.md", authorized: { true })
    let seedB = try WorkspaceStore(root: rootB)
    try seedB.write("来自 B 的机密", to: "secret.md", authorized: { true })
    let ledger = try ActionLedger(directory: scratch.appendingPathComponent("ledger"))
    let device = UUID(), session = UUID()
    let model = WorkspacePanelModel(ledger: ledger, device: device, session: session)

    try model.adopt(rootA)
    model.path = "secret.md"; model.mode = .read; model.approved = true
    let readGrant = try #require(model.takeGrant())
    model.revoke()
    #expect(model.directory == nil && model.files.isEmpty)
    #expect(model.takeGrant() == nil, "revoke clears approval and the store")
    let key1 = TurnKey(device: device, session: session, request: UUID())
    await #expect(throws: AIError.self) { _ = try await model.perform(readGrant, command: .readText, key: key1, ledger: ledger) }

    // Switch directly from an active root (without an explicit revoke): the old read grant is
    // refused and the old-root text is never returned.
    try model.adopt(rootA)
    model.path = "secret.md"; model.mode = .read; model.approved = true
    let grantA = try #require(model.takeGrant())
    try model.adopt(rootB)
    let key2 = TurnKey(device: device, session: session, request: UUID())
    await #expect(throws: AIError.self) { _ = try await model.perform(grantA, command: .readText, key: key2, ledger: ledger) }

    // A fresh read grant on the new root read only the new root.
    model.path = "secret.md"; model.mode = .read; model.approved = true
    let grantB = try #require(model.takeGrant())
    let key3 = TurnKey(device: device, session: session, request: UUID())
    let text = try await model.perform(grantB, command: .readText, key: key3, ledger: ledger)
    #expect(text == "来自 B 的机密")
}

@MainActor @Test func manageQueuedBeforeSwitchIsRejectedAndNewRootIsUsed() async throws {
    let scratch = try securityScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let rootA = try securityRoot("rootA", in: scratch)
    let rootB = try securityRoot("rootB", in: scratch)
    let seedA = try WorkspaceStore(root: rootA)
    try seedA.write("A 内容", to: "a.md", authorized: { true })
    let seedB = try WorkspaceStore(root: rootB)
    try seedB.write("B 内容", to: "b.md", authorized: { true })
    let ledger = try ActionLedger(directory: scratch.appendingPathComponent("ledger"))
    let model = WorkspacePanelModel(ledger: ledger, device: UUID(), session: UUID())

    try model.adopt(rootA)
    model.path = "a.md"; model.target = "copy.md"
    model.manage(.workspaceCopy)
    #expect(model.managing)
    // The root changes while the queued manual copy is still waiting for its first await.
    try model.adopt(rootB)
    try await securityWait { !model.managing }
    #expect(!model.managing)
    #expect(!FileManager.default.fileExists(atPath: rootA.appendingPathComponent("copy.md").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: rootB.path).sorted() == ["b.md"])
    #expect(try await ledger.uncertain().isEmpty)

    // Manual copy now runs against the new root only.
    model.path = "b.md"; model.target = "copy-b.md"
    model.manage(.workspaceCopy)
    try await securityWait { !model.managing && FileManager.default.fileExists(atPath: rootB.appendingPathComponent("copy-b.md").path) }
    #expect(!model.managing)
    #expect(FileManager.default.fileExists(atPath: rootB.appendingPathComponent("copy-b.md").path))
    #expect(!FileManager.default.fileExists(atPath: rootA.appendingPathComponent("copy-b.md").path))
    #expect(try await ledger.uncertain().isEmpty)
}

@MainActor @Test func takeGrantIsSingleUseAndClearedByEdits() throws {
    let scratch = try securityScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let rootA = try securityRoot("rootA", in: scratch)
    let ledger = try ActionLedger(directory: scratch.appendingPathComponent("ledger"))
    let model = WorkspacePanelModel(ledger: ledger, device: UUID(), session: UUID())
    try model.adopt(rootA)

    #expect(model.takeGrant() == nil, "nothing is approved yet")
    model.path = "note.md"; model.mode = .write; model.approved = true
    #expect(model.takeGrant() != nil)
    #expect(model.takeGrant() == nil, "taking the grant consumes the approval")
    model.approved = true
    model.path = "other.md"
    #expect(!model.approved)
    #expect(model.takeGrant() == nil, "editing the path clears approval")
    model.approved = true
    model.mode = .read
    #expect(!model.approved)
    #expect(model.takeGrant() == nil, "editing the mode clears approval")
    model.path = ""; model.approved = true
    #expect(model.takeGrant() == nil, "an empty target never yields a grant")
    model.approved = true
    model.clear()
    #expect(!model.approved && model.takeGrant() == nil)
    model.approved = true
    model.revoke()
    #expect(model.takeGrant() == nil && model.directory == nil)
}
