// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CoreKit
import ContractKit

/// Each application process enumerates at most one authorized NAS directory at a time.
private actor NASModuleScanGate {
    static let shared = NASModuleScanGate()
    private var busy = false
    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        guard !busy else { throw MTModuleError(210, "已有 NAS 扫描正在进行，请稍后刷新") }
        busy = true; defer { busy = false }; return try await work()
    }
}

/// The caller supplies a root from the private M05 grants channel, never a mount path.
/// Browse metadata is only a hint; localPath from a browse row is never consumed.
package struct MTNASModuleSource: Sendable {
    package struct Candidate: Sendable {
        package let uri, name, sha256: String
        fileprivate let identity: MTReadIdentity
        fileprivate let originURI: String
    }
    private let root: String
    private let stat: @Sendable (String) async throws -> MTBrowseEntry
    private let browse: @Sendable (String, Int) async throws -> [MTBrowseEntry]
    private static let limit = 50 * 1024 * 1024
    private static let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static var lost: MTModuleError { MTModuleError(210, "NAS 目录离线、已撤销或来源已改变，请重新扫描") }
    private static var budget: MTModuleError { MTModuleError(205, "NAS 扫描预算超限，请选择更小的授权目录") }
    package init(root: String, stat: @escaping @Sendable (String) async throws -> MTBrowseEntry,
                 browse: @escaping @Sendable (String, Int) async throws -> [MTBrowseEntry]) {
        self.root = root; self.stat = stat; self.browse = browse
    }

    private func checkedStat(_ uri: String, directory: Bool) async throws -> MTBrowseEntry {
        let entry = try await stat(uri)
        guard entry.path.utf8.elementsEqual(uri.utf8), entry.isDir == directory, entry.readable,
              entry.readIdentity?.authorizationGeneration != nil else { throw Self.lost }
        return entry
    }
    private func open(_ uri: String, expected: MTReadIdentity) async throws -> ReadOnlyMediaFile {
        try await ReadOnlyMediaFile.open {
            let entry = try await checkedStat(uri, directory: false)
            guard entry.readIdentity == expected else { throw Self.lost }; return entry
        }
    }
    // Byte-exact, direct child only. Neither a sibling URI nor a normalized Unicode alias can
    // turn untrusted browse metadata into a request outside this particular grant.
    private func child(_ entry: MTBrowseEntry, of parent: String) throws -> String {
        let n = entry.name
        guard !n.isEmpty, n != ".", n != "..", n.utf8.count <= 255,
              !n.contains("/"), !n.contains("\\"), !n.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let escaped = n.addingPercentEncoding(withAllowedCharacters: Self.safe),
              entry.path.utf8.elementsEqual((parent + "/" + escaped).utf8) else { throw Self.lost }
        return entry.path
    }
    package func scan() async throws -> [Candidate] {
        try await NASModuleScanGate.shared.run { try await enumerate() }
    }
    private func enumerate() async throws -> [Candidate] {
        guard let url = URLComponents(string: root), url.scheme == "smb", url.host != nil,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil else { throw Self.lost }
        let grant = try await checkedStat(root, directory: true)
        guard let origin = grant.readIdentity else { throw Self.lost }
        var directories = [(root, 0)], seen = Set<Data>(), visited = 0, bytes = 0, found = [Candidate]()
        while let (dir, depth) = directories.popLast() {
            var page = 1
            while true {
                try Task.checkCancellation()
                let entries = try await browse(dir, page)
                visited += entries.count
                guard entries.count <= 200, visited <= 20_000 else { throw Self.budget }
                for entry in entries {
                    let uri = try child(entry, of: dir)
                    guard seen.insert(Data(uri.utf8)).inserted else { throw Self.lost }
                    if entry.name.hasPrefix(".") { continue }
                    if entry.isDir { if depth < 3 { directories.append((uri, depth + 1)) }; continue }
                    guard entry.name.lowercased().hasSuffix(".mtmod") else { continue }
                    let file = try await checkedStat(uri, directory: false)
                    guard let identity = file.readIdentity, identity.device == origin.device,
                          identity.mountGeneration == origin.mountGeneration,
                          identity.authorizationGeneration == origin.authorizationGeneration else { throw Self.lost }
                    let fd = try await open(uri, expected: identity)
                    guard fd.size > 0, fd.size <= Self.limit, bytes + Int(fd.size) <= 100 * 1024 * 1024,
                          found.count < 256 else { throw Self.budget }
                    let data = try await fd.data(limit: Self.limit); bytes += data.count
                    found.append(Candidate(uri: uri, name: entry.name, sha256: mtSHA(data), identity: identity, originURI: root))
                }
                if entries.count < 200 { break }; page += 1
            }
        }
        guard try await checkedStat(root, directory: true).readIdentity == origin else { throw Self.lost }
        return found.sorted { $0.uri.utf8.lexicographicallyPrecedes($1.uri.utf8) }
    }
    package func validate(_ item: Candidate) async throws {
        guard item.originURI.utf8.elementsEqual(root.utf8),
              try await checkedStat(item.uri, directory: false).readIdentity == item.identity else { throw Self.lost }
    }
    /// Reopen the same file in the same grant on every preview and every confirmed import.
    /// The snapshot is deliberately not retained in Candidate or any persistent inbox.
    package func snapshot(_ item: Candidate) async throws -> MTModuleSnapshot {
        guard item.originURI.utf8.elementsEqual(root.utf8) else { throw Self.lost }
        let fd = try await open(item.uri, expected: item.identity)
        let snapshot = try MTModuleSnapshot(data: try await fd.data(limit: Self.limit), sourceName: "NAS · " + item.name)
        guard snapshot.sha256 == item.sha256 else { throw MTModuleError(204, "NAS 模块摘要已改变，请重新扫描并确认") }
        try await fd.validate()
        return snapshot
    }
}
