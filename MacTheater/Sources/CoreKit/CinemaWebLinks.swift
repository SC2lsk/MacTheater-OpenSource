// SPDX-License-Identifier: GPL-3.0-or-later
// Local, shared website shortcuts for the browser and the cinema home screen.

import Combine
import Foundation

public struct CinemaWebLink: Codable, Equatable, Identifiable, Sendable {
    public let url: URL
    public let title: String
    public var id: String { url.absoluteString }

    fileprivate init(url: URL, title: String) {
        self.url = url
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = title.isEmpty ? (url.host ?? url.absoluteString) : String(title.prefix(200))
    }
}

/// One main-actor store shared by the browser and cinema shell. Changes commit atomically before publication.
@MainActor
public final class CinemaWebLinks: ObservableObject {
    public static let shared = CinemaWebLinks(fileURL: defaultFileURL)

    @Published public private(set) var favorites: [CinemaWebLink]
    @Published public private(set) var pinnedSites: [CinemaWebLink]
    private let fileURL: URL?

    public enum StoreError: Error { case invalidURL }

    public static var defaultFileURL: URL {
        MTConfigPath.fileURL.deletingLastPathComponent()
            .appendingPathComponent("browser", isDirectory: true)
            .appendingPathComponent("web-links.json", isDirectory: false)
    }

    /// Use `nil` for isolated, in-memory sessions and tests.
    public init(fileURL: URL?) {
        self.fileURL = fileURL
        let payload = fileURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Payload.self, from: $0) }
        favorites = Self.clean(payload?.favorites ?? [])
        pinnedSites = Self.clean(payload?.pinnedSites ?? [])
    }

    /// Only absolute HTTP(S) links with a host and without embedded credentials can be shared.
    public nonisolated static func isSupported(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host?.isEmpty == false && url.user == nil && url.password == nil
    }

    public func isFavorite(_ url: URL) -> Bool { favorites.contains { $0.url == url } }
    public func isPinned(_ url: URL) -> Bool { pinnedSites.contains { $0.url == url } }

    public func setFavorite(_ enabled: Bool, url: URL, title: String) throws {
        let next = try Self.updating(favorites, enabled: enabled, url: url, title: title)
        guard next != favorites else { return }
        try persist(Payload(favorites: next, pinnedSites: pinnedSites))
        favorites = next
    }

    public func setPinned(_ enabled: Bool, url: URL, title: String) throws {
        let next = try Self.updating(pinnedSites, enabled: enabled, url: url, title: title)
        guard next != pinnedSites else { return }
        try persist(Payload(favorites: favorites, pinnedSites: next))
        pinnedSites = next
    }

    private struct Payload: Codable {
        let favorites: [CinemaWebLink]
        let pinnedSites: [CinemaWebLink]
    }

    private static func clean(_ values: [CinemaWebLink]) -> [CinemaWebLink] {
        var seen = Set<String>()
        return values.compactMap { link in
            guard isSupported(link.url), seen.insert(link.id).inserted else { return nil }
            return CinemaWebLink(url: link.url, title: link.title)
        }
    }

    private static func updating(_ values: [CinemaWebLink], enabled: Bool, url: URL, title: String) throws -> [CinemaWebLink] {
        guard isSupported(url) else { throw StoreError.invalidURL }
        var next = values
        if let index = next.firstIndex(where: { $0.url == url }) {
            if enabled { next[index] = CinemaWebLink(url: url, title: title) }
            else { next.remove(at: index) }
        } else if enabled {
            next.insert(CinemaWebLink(url: url, title: title), at: 0)
        }
        return next
    }

    private func persist(_ payload: Payload) throws {
        guard let fileURL else { return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(payload).write(to: fileURL, options: .atomic)
    }
}
