// SPDX-License-Identifier: GPL-3.0-or-later
// Full-authorization workspace model: configurable quota (persisted, applied to a rebuilt
// store) and the new aiWorkspaceAction / workspace* APIs, which need a chosen root and a
// live generation but no per-turn approved/path/mode grant.
import Foundation
import Testing
@testable import M11AI
@testable import PanelSupport

private func quotaScratch() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("mt-security-quota-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // The store walks every component with O_NOFOLLOW; macOS /var is a symlink.
    guard let raw = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(raw) }
    let resolved = URL(fileURLWithPath: String(cString: raw), isDirectory: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resolved.path)
    return resolved
}

private func quotaRoot(_ name: String, in scratch: URL) throws -> URL {
    let url = scratch.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    return url
}

@MainActor
private func quotaWait(upTo seconds: Double = 3, _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        if ContinuousClock.now >= deadline { return }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Test func workspaceQuotaPersistsAppliesAndRebuildsStore() async throws {
    let scratch = try quotaScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let root = try quotaRoot("root", in: scratch)
    let suite = "mt.security.quota.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let ledger = try ActionLedger(directory: scratch.appendingPathComponent("ledger"))
    let device = UUID(), session = UUID()
    let model = WorkspacePanelModel(ledger: ledger, device: device, session: session, defaults: defaults)

    #expect(WorkspacePanelModel.quotaChoicesMB == [64, 256, 1024, 2048, 4096])
    #expect(WorkspacePanelModel.quotaLabel(64) == "64 MB" && WorkspacePanelModel.quotaLabel(1024) == "1 GB")
    #expect(model.quotaMB == 64 && model.quotaBytes == 64 << 20)
    #expect(!model.canEditQuota && defaults.object(forKey: "workspace.quotaMB") == nil)
    // Without a chosen root the quota cannot be changed (the UI disables the same controls).
    #expect(!model.setQuotaMB(256))
    #expect(model.quotaMB == 64 && defaults.object(forKey: "workspace.quotaMB") == nil)
    #expect(!model.setQuotaMB(0) && !model.setQuotaMB(4097))

    try model.adopt(root)
    #expect(model.canEditQuota && model.quotaMB == 64)

    // 1 MiB: 600 kB fits, a further 500 kB does not, and no partial file is left behind.
    #expect(model.setQuotaMB(1))
    #expect(model.quotaMB == 1 && model.quotaBytes == 1 << 20)
    #expect(defaults.integer(forKey: "workspace.quotaMB") == 1)
    let half = String(repeating: "a", count: 600_000)
    _ = try await model.workspaceWrite("half.md", text: half)
    await #expect(throws: WorkspaceStore.Issue.self) {
        _ = try await model.workspaceWrite("over.md", text: String(repeating: "b", count: 500_000))
    }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("over.md").path))

    // Changing the quota rebuilds the store with a fresh generation and takes effect at once.
    #expect(model.setQuotaMB(2))
    #expect(model.quotaMB == 2 && model.quotaBytes == 2 << 20)
    #expect(defaults.integer(forKey: "workspace.quotaMB") == 2)
    _ = try await model.workspaceWrite("over.md", text: String(repeating: "b", count: 500_000))
    let overRead = try await model.workspaceRead("over.md")
    #expect(overRead.hasPrefix("bbbb") && overRead.contains("已截断"))
    #expect(try await model.workspaceList() == ["half.md", "over.md"])

    // Lowering below what is already stored is refused and the working store is kept.
    #expect(!model.setQuotaMB(1))
    #expect(model.quotaMB == 2)
    #expect(try await model.workspaceList() == ["half.md", "over.md"])

    // Persistence: a fresh model in the same defaults domain reads the saved quota, and the
    // rebuilt store enforces it (1.1 MB used + 600 kB fits under 2 MiB; + 500 kB does not).
    let reopened = WorkspacePanelModel(ledger: ledger, device: device, session: session, defaults: defaults)
    #expect(reopened.quotaMB == 2)
    try reopened.adopt(root)
    #expect(reopened.quotaBytes == 2 << 20)
    #expect(try await reopened.workspaceList() == ["half.md", "over.md"])
    _ = try await reopened.workspaceWrite("fits.md", text: String(repeating: "c", count: 600_000))
    await #expect(throws: WorkspaceStore.Issue.self) {
        _ = try await reopened.workspaceWrite("too-much.md", text: String(repeating: "d", count: 500_000))
    }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("too-much.md").path))

    // A quota change invalidates a legacy per-turn grant taken against the old generation.
    let legacy = WorkspacePanelModel(ledger: ledger, device: device, session: session, defaults: defaults)
    try legacy.adopt(root)
    legacy.path = "fresh.md"; legacy.mode = .write; legacy.approved = true
    let oldGrant = try #require(legacy.takeGrant())
    #expect(legacy.setQuotaMB(2))
    let key = TurnKey(device: device, session: session, request: UUID())
    await #expect(throws: AIError.self) {
        _ = try await legacy.perform(oldGrant, command: .writeText("stale"), key: key, ledger: ledger)
    }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("fresh.md").path))

    reopened.revoke()
    #expect(!reopened.canEditQuota && !reopened.hasWorkspace)
    #expect(!reopened.setQuotaMB(4))
    #expect(reopened.quotaMB == 2)

    // A corrupted/out-of-range stored value falls back to the 64 MB default.
    defaults.set(9999, forKey: "workspace.quotaMB")
    let fallback = WorkspacePanelModel(ledger: ledger, device: device, session: session, defaults: defaults)
    #expect(fallback.quotaMB == 64)
}

@MainActor @Test func workspaceFullAccessUsesLiveRootWithoutPerTurnApproval() async throws {
    let scratch = try quotaScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }
    let rootA = try quotaRoot("rootA", in: scratch)
    let rootB = try quotaRoot("rootB", in: scratch)
    let suite = "mt.security.full.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    // No ledger at all: full-access workspace operations never touch the per-turn ledger/approval.
    let model = WorkspacePanelModel(ledger: nil, device: UUID(), session: UUID(), defaults: defaults)

    #expect(!model.hasWorkspace)
    await #expect(throws: AIError.self) { _ = try await model.workspaceList() }
    await #expect(throws: AIError.self) { _ = try await model.workspaceRead("x.md") }
    await #expect(throws: AIError.self) { _ = try await model.workspaceWrite("x.md", text: "x") }
    await #expect(throws: AIError.self) { _ = try await model.workspaceCreateDirectory("dir") }
    await #expect(throws: AIError.self) { _ = try await model.workspaceDelete("x.md") }
    await #expect(throws: AIError.self) { _ = try await model.aiWorkspaceAction(action: "list", path: "", text: "") }

    try model.adopt(rootA)
    #expect(model.directory == rootA && model.hasWorkspace)
    #expect(!model.approved && model.path.isEmpty, "full access never sets the legacy per-turn approval")

    let made = try await model.aiWorkspaceAction(action: "mkdir", path: "计划/草稿", text: "")
    #expect(made.contains("计划/草稿"))
    let wrote = try await model.aiWorkspaceAction(action: "write", path: "计划/草稿/观影.md", text: "# 第一版")
    #expect(wrote.contains("已写入") && wrote.contains("计划/草稿/观影.md"))
    #expect(try await model.workspaceRead("计划/草稿/观影.md") == "# 第一版")
    _ = try await model.aiWorkspaceAction(action: "write", path: "计划/草稿/观影.md", text: "# 第二版")
    #expect(try await model.workspaceRead("计划/草稿/观影.md") == "# 第二版")
    let listing = try await model.aiWorkspaceAction(action: "list", path: "", text: "")
    #expect(listing.contains("计划/草稿/观影.md") && listing.contains("工作区文件（1 项）"))
    #expect(try await model.workspaceList() == ["计划/草稿/观影.md"])
    let versions = try FileManager.default.contentsOfDirectory(atPath: rootA.appendingPathComponent("计划/草稿").path)
        .filter { $0.hasPrefix(".mt-version-") }
    #expect(versions.count == 1, "overwriting keeps the old text as one hidden version")
    try await quotaWait { model.files == ["计划/草稿/观影.md"] }
    #expect(model.files == ["计划/草稿/观影.md"])

    // Deleting a file through the full-access API removes it (and its own hidden versions);
    // the model list refreshes and a later list reflects the change.
    let deleted = try await model.aiWorkspaceAction(action: "delete", path: "计划/草稿/观影.md", text: "")
    #expect(deleted.contains("已删除") && deleted.contains("观影.md"))
    #expect(try await model.workspaceList().isEmpty)
    let afterDelete = try FileManager.default.contentsOfDirectory(atPath: rootA.appendingPathComponent("计划/草稿").path)
    #expect(afterDelete.isEmpty, "deleting the file also removes its hidden version")
    try await quotaWait { model.files.isEmpty }
    #expect(model.files.isEmpty)

    _ = try await model.workspaceWrite("计划/草稿/另一篇.md", text: "留在这里")
    let deletedTree = try await model.workspaceDelete("计划/草稿")
    #expect(deletedTree.contains("已删除目录") && deletedTree.contains("计划/草稿"))
    #expect(try await model.workspaceList().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: rootA.appendingPathComponent("计划/草稿").path))

    // Path/type safety is the store's, not weakened by the full-authorization entry point.
    await #expect(throws: WorkspaceStore.Issue.self) { _ = try await model.workspaceRead("../outside.txt") }
    await #expect(throws: WorkspaceStore.Issue.self) { _ = try await model.workspaceWrite("x.sh", text: "#!/bin/sh") }
    await #expect(throws: WorkspaceStore.Issue.self) { _ = try await model.workspaceDelete("") }
    // The action dispatcher enforces the same closed argument grammar as the contract.
    await #expect(throws: AIError.self) { _ = try await model.aiWorkspaceAction(action: "list", path: "x", text: "") }
    await #expect(throws: AIError.self) { _ = try await model.aiWorkspaceAction(action: "read", path: "", text: "") }
    await #expect(throws: AIError.self) { _ = try await model.aiWorkspaceAction(action: "delete", path: "x.md", text: "text") }
    await #expect(throws: AIError.self) { _ = try await model.aiWorkspaceAction(action: "nope", path: "", text: "") }

    // A root switch drops the old store/generation; revoke refuses every full-access call.
    try model.adopt(rootB)
    _ = try await model.workspaceWrite("b.md", text: "B")
    model.revoke()
    #expect(!model.hasWorkspace && model.directory == nil)
    await #expect(throws: AIError.self) { _ = try await model.workspaceList() }
    await #expect(throws: AIError.self) { _ = try await model.workspaceRead("b.md") }
    await #expect(throws: AIError.self) { _ = try await model.workspaceWrite("b.md", text: "x") }
    await #expect(throws: AIError.self) { _ = try await model.workspaceDelete("b.md") }
    #expect(try String(contentsOf: rootB.appendingPathComponent("b.md"), encoding: .utf8) == "B")

    // Model-bound reads stay within 8 KiB (the TurnEngine per-result cap) and say so when cut.
    try model.adopt(rootB)
    let long = String(repeating: "长", count: 4000)
    #expect(long.utf8.count == 12_000)
    _ = try await model.workspaceWrite("long.md", text: long)
    let clipped = try await model.workspaceRead("long.md")
    #expect(clipped.utf8.count <= 8192 && clipped.contains("已截断") && clipped.hasPrefix("长"))
    let actionClip = try await model.aiWorkspaceAction(action: "read", path: "long.md", text: "")
    #expect(actionClip.utf8.count <= 8192 && actionClip.contains("已截断"))
    let capped = WorkspacePanelModel.bounded(String(repeating: "长", count: 5000))
    #expect(capped.utf8.count <= 8192 && capped.contains("已截断"))

    // A long listing is also capped below the 8192-byte result limit, with an explicit tail.
    let manyNames = (0..<400).map { "目录/很长的文件名用于验证列表输出不会超过模型单结果上限-\($0).md" }
    let cappedListing = WorkspacePanelModel.listing(manyNames)
    #expect(cappedListing.utf8.count <= 8192)
    #expect(cappedListing.contains("未显示") && cappedListing.contains("工作区文件（400 项）"))
}
