// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation

public enum M05AddIssue: Error, Equatable, Sendable {
    case unsupported, unsafe, stale, conflict, limit, verification, offline, duplicate, unavailable, uncertain
}

/// Opaque identity of an authenticated server/account, share and descriptor-bound
/// directory. Never infer this from a host or path string. No passwords in this API.
public struct M05AddRoot: Codable, Equatable, Sendable {
    public let server, share, directory: UUID
    public init(server: UUID, share: UUID, directory: UUID) {
        self.server = server; self.share = share; self.directory = directory
    }
}

/// Only a trusted backend can mint a capability. It must independently verify
/// the live grant and session at every operation, not just at upload start.
public final class M05AddGrant: @unchecked Sendable {
    public let root: M05AddRoot
    public let session: UUID
    public let id = UUID()
    private let mutex = NSLock()
    private var revoked = false
    init(root: M05AddRoot, session: UUID) { self.root = root; self.session = session }
    public func revoke() { mutex.withLock { revoked = true } }
    public func check() throws {
        guard !mutex.withLock({ revoked }) else { throw M05AddIssue.stale }
    }
}

public struct M05AddRequest: Sendable {
    public let id, sourceID: UUID
    public let path: [String]
    public let bytes: Int64
    public let sha256: Data
    public init(id: UUID = UUID(), sourceID: UUID, path: [String], bytes: Int64, sha256: Data) {
        self.id = id; self.sourceID = sourceID; self.path = path; self.bytes = bytes; self.sha256 = sha256
    }
}

/// No production conformer until isolated SMB verification and human acceptance.
/// Each call must pin parent directory identity (no symlinks, aliases or crossing
/// shares) and check session/grant validity in the same isolation as the operation.
/// Temporary ownership is a durable backend capability bound to request.id, NOT
/// a guessed pathname. Final reads require proof of the published object's identity.
public protocol M05AddOnlyBackend: Sendable {
    /// Reject unless the server has proven exclusive create, atomic no-replace
    /// publication, identity verification, durable flush and independent readback.
    func validate(_ access: M05AddGrant) async throws
    func createDirectory(_ path: [String], access: M05AddGrant) async throws
    func begin(_ request: M05AddRequest, access: M05AddGrant) async throws
    func append(_ data: Data, offset: Int64, request: M05AddRequest, access: M05AddGrant) async throws
    func read(_ request: M05AddRequest, final: Bool, offset: Int64, limit: Int, access: M05AddGrant) async throws -> Data
    /// Flush stage, verify identity and publish without replace as one backend
    /// operation. Throw .conflict ONLY if no publish and a competing target exists.
    func publishExclusive(_ request: M05AddRequest, access: M05AddGrant) async throws
    func discardOwnedStage(_ request: M05AddRequest, access: M05AddGrant) async throws
}

/// Host binds Reader to one previously authorized local file ID and version.
/// It must recheck identity on each read, including the EOF probe. Errors do not
/// permit deletion or blind retry. This module never accepts a local filesystem path.
public actor M05AddOnlyService {
    public typealias Reader = @Sendable (_ offset: Int64, _ limit: Int) async throws -> Data
    public enum State: String, Codable, Sendable { case uploading, interrupted, committing, verified, conflict }
    private typealias Issue = M05AddIssue
    private let backend: any M05AddOnlyBackend
    private let journal: URL
    private let maxBytes: Int64
    private let chunk = 512 * 1024
    private var busy = false
    private struct Record: Codable {
        let schema: Int
        let requestID, sourceID: UUID
        let root: M05AddRoot
        let session, grant: UUID
        let targetDigest, sha256: Data
        let bytes: Int64
        var state: State
    }

    public init(backend: any M05AddOnlyBackend, journal: URL, maxBytes: Int64) throws {
        guard maxBytes > 0, maxBytes <= 1 << 40, journal.isFileURL, journal.path != "/",
              journal.resolvingSymlinksInPath().path == journal.standardizedFileURL.path else { throw Issue.unsafe }
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try journal.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else { throw Issue.unsafe }
        self.backend = backend; self.journal = journal; self.maxBytes = maxBytes
    }

    private func validatePath(_ path: [String]) throws {
        guard (1...32).contains(path.count), path.allSatisfy({ value in
            !value.isEmpty && value.utf8.count <= 255 && !value.hasPrefix(".") && !value.hasSuffix(".") &&
            value.trimmingCharacters(in: .whitespacesAndNewlines) == value &&
            value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)) == nil
        }) else { throw Issue.unsafe }
    }
    private func validate(_ request: M05AddRequest) throws {
        try validatePath(request.path)
        guard request.bytes > 0, request.bytes <= maxBytes, request.sha256.count == 32 else { throw Issue.limit }
    }
    private func check(_ grant: M05AddGrant) async throws {
        try Task.checkCancellation(); try grant.check()
        try await backend.validate(grant)
        try Task.checkCancellation(); try grant.check()
    }
    private func lockWriter() throws -> Int32 {
        guard !busy else { throw Issue.unavailable }
        let fd = open(journal.appendingPathComponent("writer.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Issue.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd); throw Issue.unavailable
        }
        busy = true; return fd
    }
    private func unlock(_ fd: Int32) { close(fd); busy = false }
    private func receipt(_ id: UUID) -> URL { journal.appendingPathComponent(id.uuidString + ".json") }
    private func mark(_ record: Record, initial: Bool = false) throws {
        let file = receipt(record.requestID)
        do {
            let bytes = try JSONEncoder().encode(record)
            if initial { try bytes.write(to: file, options: .withoutOverwriting) }
            else { try bytes.write(to: file, options: .atomic) }
        } catch CocoaError.fileWriteFileExists { throw Issue.duplicate }
        catch { throw Issue.unavailable }
    }
    private func target(_ request: M05AddRequest) throws -> Data {
        Data(SHA256.hash(data: try JSONEncoder().encode(request.path)))
    }
    private func stream(_ request: M05AddRequest, grant: M05AddGrant, local: Reader? = nil, final: Bool = false) async throws {
        var offset: Int64 = 0, digest = SHA256()
        while true {
            try await check(grant)
            let limit = offset == request.bytes ? 1 : Int(min(Int64(chunk), request.bytes - offset))
            let data: Data
            if let local { data = try await local(offset, limit) }
            else { data = try await backend.read(request, final: final, offset: offset, limit: limit, access: grant) }
            try await check(grant)
            guard data.count <= limit else { throw Issue.verification }
            if data.isEmpty { break }
            guard offset < request.bytes else { throw Issue.verification }
            if local != nil { try await backend.append(data, offset: offset, request: request, access: grant) }
            digest.update(data: data); offset += Int64(data.count)
        }
        guard offset == request.bytes, Data(digest.finalize()) == request.sha256 else { throw Issue.verification }
    }

    public func mkdir(_ path: [String], grant: M05AddGrant) async throws {
        try validatePath(path)
        let fd = try lockWriter(); defer { unlock(fd) }
        try await check(grant)
        do { try await backend.createDirectory(path, access: grant); try await check(grant) }
        catch Issue.offline { throw Issue.uncertain }
    }

    public func upload(_ request: M05AddRequest, grant: M05AddGrant, read: @escaping Reader) async throws {
        try validate(request)
        let fd = try lockWriter(); defer { unlock(fd) }
        try await check(grant)
        var record = Record(schema: 1, requestID: request.id, sourceID: request.sourceID, root: grant.root,
                            session: grant.session, grant: grant.id, targetDigest: try target(request),
                            sha256: request.sha256, bytes: request.bytes, state: .uploading)
        try mark(record, initial: true)
        var owned = false
        do {
            try await backend.begin(request, access: grant); owned = true
            try await stream(request, grant: grant, local: read)
            try await stream(request, grant: grant)
            try await check(grant)
        } catch {
            if owned, (try? grant.check()) != nil { try? await backend.discardOwnedStage(request, access: grant) }
            record.state = (error as? Issue) == .conflict ? .conflict : .interrupted
            try mark(record); throw error
        }
        record.state = .committing; try mark(record)
        do {
            try await check(grant)
            do { try await backend.publishExclusive(request, access: grant) }
            catch Issue.conflict {
                record.state = .conflict; try mark(record)
                if (try? grant.check()) != nil { try? await backend.discardOwnedStage(request, access: grant) }
                throw Issue.conflict
            }
            try await stream(request, grant: grant, final: true)
            record.state = .verified; try mark(record)
        } catch {
            if record.state == .conflict, (error as? Issue) == .conflict { throw Issue.conflict }
            throw Issue.uncertain
        }
    }

    /// Explicitly supply the original plan and a fresh live grant after reconnect.
    /// This method never writes to the share, even for complete abandoned stages.
    public func reconcile(_ request: M05AddRequest, grant: M05AddGrant) async throws -> State {
        try validate(request)
        let fd = try lockWriter(); defer { unlock(fd) }
        try await check(grant)
        guard let data = try? Data(contentsOf: receipt(request.id)), data.count <= 4096,
              var record = try? JSONDecoder().decode(Record.self, from: data), record.schema == 1,
              record.requestID == request.id, record.sourceID == request.sourceID, record.root == grant.root,
              record.targetDigest == (try target(request)), record.sha256 == request.sha256, record.bytes == request.bytes else { throw Issue.stale }
        switch record.state {
        case .uploading, .interrupted: return .interrupted
        case .conflict: return .conflict
        case .committing, .verified:
            do { try await stream(request, grant: grant, final: true) } catch { throw Issue.uncertain }
            record.state = .verified; try mark(record); return .verified
        }
    }
}
