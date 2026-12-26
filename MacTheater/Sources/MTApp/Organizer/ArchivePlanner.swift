// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin

struct ArchivePlanner: Sendable {
    struct Source: Hashable, Sendable {
        let task: String
        let path: [String]
        let bytes: Int64
        var completedAt: Date? = nil
    }
    struct Plan: Identifiable, Sendable {
        let id: String
        let source: Source
        let item: LocalArchive.Item
        let folder: [String]?
        let reason: String
        let stable: Bool
        let state: ArchiveJournal.State?
        var ready: Bool { stable && folder != nil && state != .verified && state != .existing }
        var automatic: Bool { ready && state == nil }
        var name: String { source.path.last ?? "" }
        var status: String {
            switch state {
            case .verified: return "已归档 · 校验通过"
            case .existing: return "已有相同副本"
            case .intent: return "中断待核对"
            case .conflict: return "同名冲突 · 未覆盖"
            case .failed: return "未完成 · 请检查授权与空间"
            case nil: return stable ? reason : "等待文件稳定（30 秒）"
            }
        }
    }
    private var stability = ArchiveStability()
    private(set) var folders: [[String]] = []
    private(set) var skipped = 0
    private struct Key: Encodable {
        let source, destination: UUID
        let task: String
        let item: LocalArchive.Item
        let folder: [String]?
    }
    static func identifier(_ archive: LocalArchive, task: String, item: LocalArchive.Item, folder: [String]?) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let key = Key(source: archive.source.generation, destination: archive.destination.generation, task: task, item: item, folder: folder)
        return SHA256.hash(data: try encoder.encode(key)).map { String(format: "%02x", $0) }.joined()
    }
    mutating func scan(_ archive: LocalArchive, files: [Source], journal: ArchiveJournal,
                       choices: [Source: [String]] = [:], now: ContinuousClock.Instant = .now) throws -> [Plan] {
        guard files.count <= 5000 else { throw LocalArchive.Issue.quota }
        folders = try archive.destination.folders()
        skipped = 0
        var seen = Set<Source>(), live = [String: Set<[String]>]()
        var valid = [(Source, LocalArchive.Item, Bool)]()
        for file in files where seen.insert(file).inserted {
            try Task.checkCancellation()
            guard let name = file.path.last, file.bytes > 0,
                  ["srt","vtt","ass","mkv","mov","mp4","avi","m4v"].contains((name as NSString).pathExtension.lowercased()),
                  let item = try? archive.source.inspect(file.path), item.bytes == file.bytes else { skipped += 1; continue }
            live[file.task, default: []].insert(file.path)
            valid.append((file, item, stability.observe(task: file.task, item: item, now: now)))
        }
        stability.retain(live)
        let suggestions = ArchiveMatcher.plans(names: valid.map { $0.0.path.last! }, folders: folders)
        return try zip(valid, suggestions).map { entry, suggestion in
            let (file, item, stable) = entry
            let choice = choices[file]
            let folder = choice.map { folders.contains($0) ? $0 : nil } ?? suggestion.folder
            let id = try Self.identifier(archive, task: file.task, item: item, folder: folder)
            return Plan(id: id, source: file, item: item, folder: folder,
                        reason: choice == nil ? suggestion.reason : folder == nil ? "指定目录已变化" : "手动指定",
                        stable: stable, state: try journal.state(id))
        }
    }
}

/// Private local receipts contain no user filenames. Unknown writes are never
/// retried automatically: manual verification uses the same no-replace path.
struct ArchiveJournal: Sendable {
    enum State: String, Codable { case intent, conflict, failed, verified, existing }
    struct Entry: Codable { let state: State; let date: Date; let digest: String?; let bytes: Int64 }
    let directory: URL
    func state(_ id: String) throws -> State? {
        let path = directory.appendingPathComponent(id + ".json")
        do { return try JSONDecoder().decode(Entry.self, from: Data(contentsOf: path)).state }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }
    func mark(_ plan: ArchivePlanner.Plan, state: State, digest: String? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let entry = Entry(state: state, date: Date(), digest: digest, bytes: plan.item.bytes)
        try JSONEncoder().encode(entry).write(to: directory.appendingPathComponent(plan.id + ".json"), options: .atomic)
    }
    func commit(_ plan: ArchivePlanner.Plan, archive: LocalArchive, authorized: () -> Bool) throws {
        guard let folder = plan.folder, plan.ready, authorized(),
              plan.id == (try ArchivePlanner.identifier(archive, task: plan.source.task, item: plan.item, folder: folder)) else { throw LocalArchive.Issue.revoked }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(directory.appendingPathComponent("writer.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw LocalArchive.Issue.io }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0, try state(plan.id) == plan.state else { throw LocalArchive.Issue.changed }
        try mark(plan, state: .intent)
        let receipt: LocalArchive.Receipt
        do { receipt = try archive.copy(plan.item, to: folder + [plan.name], authorized: authorized) }
        catch LocalArchive.Issue.uncertain { throw LocalArchive.Issue.uncertain }
        catch {
            try mark(plan, state: (error as? LocalArchive.Issue) == .conflict ? .conflict : .failed)
            throw error
        }
        try mark(plan, state: receipt.existing ? .existing : .verified, digest: receipt.digest)
    }
}
