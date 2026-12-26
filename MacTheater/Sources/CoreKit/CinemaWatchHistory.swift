// SPDX-License-Identifier: GPL-3.0-or-later
// Local watch history: one record per folder (the latest video watched in it).

import Combine
import Foundation

/// One directory level as the file page saw it. `id` is the browse URI (smb://…), never a mount path.
public struct CinemaWatchFolder: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public init(id: String, title: String) { self.id = id; self.title = title }
}

/// The latest video opened in one folder.
public struct CinemaWatchEntry: Codable, Equatable, Identifiable, Sendable {
    /// Share name from the server catalog; `nil` when the page was opened through the configured default root.
    public let share: String?
    /// Directory stack from the share root (first) to the folder holding the video (last).
    public let chain: [CinemaWatchFolder]
    public let fileID: String
    public let fileTitle: String
    public let watchedAt: Date
    public var id: String { folderID }
    public var folderID: String { chain.last?.id ?? "" }
    public var rootID: String { chain.first?.id ?? "" }
    public var folderTitle: String {
        guard chain.count > 1, let last = chain.last else { return share ?? chain.first?.title ?? "" }
        return last.title
    }
    /// Human-readable location below the share, e.g. `电视剧 / 老友记`.
    public var location: String {
        let names = chain.dropFirst().map(\.title)
        return ([share].compactMap { $0 } + names).joined(separator: " / ")
    }

    public init(share: String?, chain: [CinemaWatchFolder], fileID: String, fileTitle: String, watchedAt: Date) {
        self.share = share; self.chain = chain; self.fileID = fileID; self.fileTitle = fileTitle; self.watchedAt = watchedAt
    }
}

/// Main-actor store shared by the cinema shell and its settings. Writes are atomic before publication.
@MainActor
public final class CinemaWatchHistory: ObservableObject {
    public static let shared = CinemaWatchHistory(fileURL: defaultFileURL)
    public static let capacity = 200

    /// Off by default; Settings → Display turns it on. While off nothing is recorded and Home shows no card.
    @Published public private(set) var enabled: Bool
    /// Newest first; at most one entry per folder.
    @Published public private(set) var entries: [CinemaWatchEntry]
    private let fileURL: URL?

    public static var defaultFileURL: URL {
        MTConfigPath.fileURL.deletingLastPathComponent()
            .appendingPathComponent("history", isDirectory: true)
            .appendingPathComponent("watch-history.json", isDirectory: false)
    }

    /// Use `nil` for isolated, in-memory sessions and tests.
    public init(fileURL: URL?, enabled: Bool = false) {
        self.fileURL = fileURL
        let payload = fileURL.flatMap { try? Data(contentsOf: $0) }.flatMap { $0.count <= 4_000_000 ? $0 : nil }
            .flatMap { try? Self.decoder.decode(Payload.self, from: $0) }
        self.enabled = payload?.enabled ?? enabled
        self.entries = Self.clean(payload?.entries ?? [])
    }

    public func setEnabled(_ value: Bool) throws {
        guard value != enabled else { return }
        try persist(Payload(enabled: value, entries: entries))
        enabled = value
    }

    /// Record that `fileID` started in the last folder of `chain`. A later video in the same folder replaces the older one.
    public func record(share: String?, chain: [CinemaWatchFolder], fileID: String, fileTitle: String, at date: Date = Date()) {
        guard enabled, !chain.isEmpty, !fileID.isEmpty, chain.allSatisfy({ !$0.id.isEmpty }) else { return }
        let entry = CinemaWatchEntry(share: share, chain: chain, fileID: fileID, fileTitle: fileTitle, watchedAt: date)
        var next = entries.filter { $0.folderID != entry.folderID }
        next.insert(entry, at: 0)
        if next.count > Self.capacity { next.removeLast(next.count - Self.capacity) }
        // A failed write keeps the in-memory record for this session; it must not interrupt playback.
        try? persist(Payload(enabled: enabled, entries: next))
        entries = next
    }

    public func remove(folderID: String) throws {
        let next = entries.filter { $0.folderID != folderID }
        guard next != entries else { return }
        try persist(Payload(enabled: enabled, entries: next))
        entries = next
    }

    private struct Payload: Codable {
        let enabled: Bool
        let entries: [CinemaWatchEntry]
    }

    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }

    private static func clean(_ values: [CinemaWatchEntry]) -> [CinemaWatchEntry] {
        var seen = Set<String>()
        let valid = values.filter { !$0.chain.isEmpty && !$0.fileID.isEmpty && seen.insert($0.folderID).inserted }
        return Array(valid.sorted { $0.watchedAt > $1.watchedAt }.prefix(capacity))
    }

    private func persist(_ payload: Payload) throws {
        guard let fileURL else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(payload).write(to: fileURL, options: .atomic)
    }
}
