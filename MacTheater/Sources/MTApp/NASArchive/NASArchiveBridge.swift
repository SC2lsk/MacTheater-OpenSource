// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import Darwin
import M05Nas

/// UI-only preview. No grant, mounted share, local absolute path or credential
/// can be reconstructed from display fields. Replanning always gets fresh IDs.
struct NASArchivePlan: Identifiable, Sendable {
    let id: UUID
    let sourceID: UUID
    let name: String
    let target: [String]
    let bytes: Int64
    let sha256: String
    let generation: UUID
    var previewOnly: Bool { true }
    fileprivate let source: LocalArchive.Item
    fileprivate let rootIdentity: LocalArchive.Identity
    fileprivate let digest: Data
}

enum NASArchiveBridge {
    typealias Authorization = @Sendable (_ generation: UUID) -> Bool
    private static let chunk = 512 * 1024
    private static let quota: Int64 = 64 << 30
    private static let flags = O_NOFOLLOW | O_CLOEXEC | O_RDONLY

    private static func target(_ directory: [String], name: String) throws -> [String] {
        guard directory.count < 32 else { throw M05AddIssue.unsafe }
        let path = directory + [name]
        guard path.allSatisfy({ s in
            !s.isEmpty && s.utf8.count <= 255 && !s.hasPrefix(".") && !s.hasSuffix(".") &&
            s.trimmingCharacters(in: .whitespacesAndNewlines) == s &&
            s.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)) == nil
        }) else { throw M05AddIssue.unsafe }
        return path
    }

    /// Call after an explicit user selection. No remote call is performed.
    /// A caller managing revocable grants should pass its generation registry
    /// and discard a stale result even if the task happened to finish first.
    static func preview(root: LocalArchive.Root, path: [String], directory: [String],
                        authorized: @escaping Authorization = { _ in true }) async throws -> NASArchivePlan {
        try Task.checkCancellation()
        guard let name = path.last else { throw M05AddIssue.unsafe }
        let destination = try target(directory, name: name)
        let worker = Task.detached(priority: .utility) {
            try validate(root.generation, authorized)
            let item = try root.inspect(path)
            guard item.bytes > 0, item.bytes <= quota else { throw M05AddIssue.limit }
            let fd = try openSource(root: root, item: item)
            defer { close(fd) }
            var hash = SHA256(), offset: Int64 = 0
            while offset < item.bytes {
                try validate(root.generation, authorized)
                let bytes = try block(fd, offset: offset, limit: Int(min(Int64(chunk), item.bytes - offset)))
                guard !bytes.isEmpty else { throw LocalArchive.Issue.changed }
                hash.update(data: bytes); offset += Int64(bytes.count)
            }
            guard try block(fd, offset: offset, limit: 1).isEmpty else { throw LocalArchive.Issue.changed }
            try verify(fd, root: root, item: item)
            try validate(root.generation, authorized)
            let digest = Data(hash.finalize())
            return NASArchivePlan(id: UUID(), sourceID: UUID(), name: name, target: destination, bytes: item.bytes,
                                  sha256: digest.map { String(format: "%02x", $0) }.joined(), generation: root.generation,
                                  source: item, rootIdentity: root.identity, digest: digest)
        }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try validate(root.generation, authorized)
        return result
    }

    static func request(_ plan: NASArchivePlan) -> M05AddRequest {
        M05AddRequest(id: plan.id, sourceID: plan.sourceID, path: plan.target, bytes: plan.bytes, sha256: plan.digest)
    }

    /// Supplied to M05AddOnlyService.upload by a future trusted host, never the
    /// model. The plan binds both the actual local inode and the root generation.
    /// Opening a new descriptor for each bounded chunk also revalidates ancestors.
    static func reader(_ plan: NASArchivePlan, root: LocalArchive.Root,
                       authorized: @escaping Authorization) throws -> M05AddOnlyService.Reader {
        guard root.generation == plan.generation, root.identity == plan.rootIdentity else { throw M05AddIssue.stale }
        try validate(plan.generation, authorized)
        return { offset, limit in
            try validate(plan.generation, authorized)
            guard offset >= 0, offset <= plan.bytes, (1...chunk).contains(limit) else { throw M05AddIssue.limit }
            let fd = try openSource(root: root, item: plan.source)
            defer { close(fd) }
            let bytes = try block(fd, offset: offset, limit: limit)
            guard offset + Int64(bytes.count) <= plan.bytes, bytes.isEmpty == (offset == plan.bytes) else { throw LocalArchive.Issue.changed }
            try verify(fd, root: root, item: plan.source)
            try validate(plan.generation, authorized)
            return bytes
        }
    }

    private static func validate(_ generation: UUID, _ authorized: Authorization) throws {
        try Task.checkCancellation()
        guard authorized(generation) else { throw M05AddIssue.stale }
    }

    private static func block(_ fd: Int32, offset: Int64, limit: Int) throws -> Data {
        var data = Data(count: limit)
        while true {
            try Task.checkCancellation()
            let size = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, limit, offset) }
            if size < 0 && errno == EINTR { continue }
            guard size >= 0 else { throw LocalArchive.Issue.io }
            data.count = size
            return data
        }
    }

    // LocalArchive.Root.withFile is fileprivate. Preserve its no-follow
    // descriptor semantics here rather than converting a relative path to a URL.
    private static func openSource(root: LocalArchive.Root, item: LocalArchive.Item) throws -> Int32 {
        guard try root.inspect(item.path) == item, let leaf = item.path.last else { throw LocalArchive.Issue.changed }
        var dir = open("/", flags | O_DIRECTORY)
        guard dir >= 0 else { throw LocalArchive.Issue.io }
        defer { close(dir) }
        var info = stat()
        func descend(_ name: String) throws {
            let next = openat(dir, name, flags | O_DIRECTORY)
            guard next >= 0 else { throw LocalArchive.Issue.unsafe }
            close(dir); dir = next
        }
        for name in root.url.pathComponents.dropFirst() { try descend(name) }
        guard fstat(dir, &info) == 0, LocalArchive.Identity(info) == root.identity else { throw LocalArchive.Issue.changed }
        for name in item.path.dropLast() {
            try descend(name)
            guard fstat(dir, &info) == 0, info.st_dev == root.identity.volume else { throw LocalArchive.Issue.unsafe }
        }
        let fd = openat(dir, leaf, flags | O_NONBLOCK)
        guard fd >= 0 else { throw LocalArchive.Issue.unsafe }
        do { try verify(fd, root: root, item: item); return fd }
        catch { close(fd); throw error }
    }

    private static func verify(_ fd: Int32, root: LocalArchive.Root, item: LocalArchive.Item) throws {
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
              s.st_dev == item.identity.volume, s.st_ino == item.identity.inode, s.st_size == item.bytes,
              s.st_mtimespec.tv_sec == item.modified, s.st_mtimespec.tv_nsec == item.nanos,
              try root.inspect(item.path) == item else { throw LocalArchive.Issue.changed }
    }
}
