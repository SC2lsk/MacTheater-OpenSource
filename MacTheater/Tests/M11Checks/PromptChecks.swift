// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M11AI

private func temporaryPromptFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mt-prompt-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

@Test func promptVersionRoundTrip() throws {
    let dir = try temporaryPromptFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    var catalog = try PromptCatalog(directory: dir)
    let context = PromptContext(route: "home", tools: [.playback], isPhone: false)
    #expect(try catalog.rendered(context) == "")
    let id = try catalog.save(id: nil, name: "家庭", text: "回答简洁。", enabled: true)
    let copy = try catalog.duplicate(id)
    #expect(copy != id && catalog.entries.count == 2)
    #expect(try catalog.rendered(context) == "回答简洁。")
    try catalog.save(id: id, name: "影院", text: "当前 {{route}}", enabled: true)
    #expect(try catalog.rendered(context) == "当前 home")
    try catalog.restore(id, version: 1)
    let reopened = try PromptCatalog(directory: dir)
    #expect(reopened.entries[0].versions.map(\.number) == [1, 2, 3])
    #expect(reopened.entries[0].latest.name == "家庭")
    #expect(!reopened.entries[1].latest.enabled)
    #expect(try reopened.rendered(context) == "回答简洁。")
    try catalog.save(id: id, name: "家庭", text: "回答简洁。", enabled: false)
    #expect(try catalog.rendered(context) == "")
}

@Test func promptSafeVariables() throws {
    let context = PromptContext(route: "player", tools: [.pause, .appState], isPhone: true,
                                time: Date(timeIntervalSince1970: 0))
    let output = try PromptTemplate.render("{{route}} {{device}} {{tools}} {{time}}", context)
    #expect(output == "player 手机 get_app_state, set_paused 1970-01-01T00:00:00Z")
    let unsafe = PromptContext(route: "file:///private/secret", tools: [], isPhone: false)
    #expect(try PromptTemplate.render("{{route}}", unsafe) == "unknown")
    for invalid in ["{{password}}", "{{device.name}}", "{{route", "route}}", "{{}}", "{{{{route}}}}", "a\0b", String(repeating: "a", count: 4097)] {
        #expect(throws: PromptIssue.self) { try PromptTemplate.render(invalid, context) }
    }
}

@Test func promptRejectsConflicts() throws {
    let empty = Data("{\"id\":\"\(UUID())\",\"versions\":[]}".utf8)
    #expect(throws: PromptIssue.storage) { try JSONDecoder().decode(PromptCatalog.Entry.self, from: empty) }
    let dir = try temporaryPromptFolder()
    defer { try? FileManager.default.removeItem(at: dir) }
    var first = try PromptCatalog(directory: dir)
    var second = try PromptCatalog(directory: dir)
    let id = try first.save(id: nil, name: "only", text: "first", enabled: true)
    #expect(throws: PromptIssue.changed) { try second.save(id: nil, name: "old", text: "stale", enabled: true) }
    #expect(throws: PromptIssue.self) { try first.restore(id, version: 999) }
    #expect(throws: PromptIssue.self) { try first.save(id: id, name: "new", text: "{{secret}}", enabled: true) }
    let reopened = try PromptCatalog(directory: dir)
    #expect(reopened.entries[0].versions.count == 1)
    #expect(reopened.entries[0].latest.text == "first")
    let corrupt = dir.appendingPathComponent("templates.json")
    try Data("invalid".utf8).write(to: corrupt)
    #expect(throws: PromptIssue.self) { try PromptCatalog(directory: dir) }
    #expect(try Data(contentsOf: corrupt) == Data("invalid".utf8))
}
