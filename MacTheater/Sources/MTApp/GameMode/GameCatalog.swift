// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// A registered application, not a command. Recheck identity at launch even if
/// isInstalled is true. Icons are loaded from the application by the UI adapter.
struct GameCard: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    let bundleID: String
    let app: URL
    let signingRequirement: String?

    var isInstalled: Bool {
        guard let bundle = Bundle(url: app) else { return false }
        return bundle.bundleIdentifier == bundleID && bundle.executableURL != nil
    }
}

struct GameCatalog {
    enum Issue: Error { case invalid, duplicate, unsupported, changed }
    private struct Document: Codable { let version: Int; let cards: [GameCard] }
    private let file: URL
    private var lastRead: Data?
    private(set) var cards: [GameCard]

    init(file: URL) throws {
        self.file = file
        let bytes = try Self.read(file)
        lastRead = bytes
        guard let bytes else { cards = []; return }
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([GameCard].self, from: bytes) {
            cards = legacy
        } else {
            let document = try decoder.decode(Document.self, from: bytes)
            guard document.version == 1 else { throw Issue.unsupported }
            cards = document.cards
        }
        try Self.validate(cards)
    }

    private static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private static func validate(_ cards: [GameCard]) throws {
        guard cards.count <= 256 else { throw Issue.invalid }
        var ids = Set<UUID>(), paths = Set<String>()
        for card in cards {
            guard !card.name.isEmpty, card.name.count <= 80,
                  card.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !card.bundleID.isEmpty, card.bundleID.utf8.count <= 255,
                  card.app.isFileURL, card.app.host?.isEmpty != false,
                  card.app.pathExtension.lowercased() == "app",
                  card.app.query == nil, card.app.fragment == nil else { throw Issue.invalid }
            guard ids.insert(card.id).inserted,
                  paths.insert(card.app.standardizedFileURL.path).inserted else { throw Issue.duplicate }
        }
    }

    /// Only the UI catalog owner may commit. Never silently overwrite a newer
    /// catalog opened by another instance or reset an unreadable document.
    private mutating func commit(_ updated: [GameCard]) throws {
        try Self.validate(updated)
        let bytes = try JSONEncoder().encode(Document(version: 1, cards: updated))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw Issue.changed }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Issue.changed }
        guard try Self.read(file) == lastRead else { throw Issue.changed }
        try bytes.write(to: file, options: .atomic)
        lastRead = bytes; cards = updated
    }

    @discardableResult
    mutating func add(name: String, bundleID: String, app: URL, signingRequirement: String? = nil) throws -> GameCard {
        let card = GameCard(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            bundleID: bundleID, app: app.standardizedFileURL, signingRequirement: signingRequirement)
        try commit(cards + [card])
        return card
    }

    private func index(_ id: UUID) throws -> Int {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { throw Issue.invalid }
        return index
    }

    mutating func rename(_ id: UUID, to name: String) throws {
        var next = cards
        next[try index(id)].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try commit(next)
    }

    mutating func move(_ id: UUID, to destination: Int) throws {
        guard cards.indices.contains(destination) else { throw Issue.invalid }
        var next = cards
        let item = next.remove(at: try index(id))
        next.insert(item, at: destination)
        try commit(next)
    }

    mutating func remove(_ id: UUID) throws {
        var next = cards
        next.remove(at: try index(id))
        try commit(next)
    }
}
