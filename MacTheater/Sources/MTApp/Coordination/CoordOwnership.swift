// SPDX-License-Identifier: GPL-3.0-or-later
//
// RFC 0004 §2: single-writer ownership and migration over a fixed private
// directory lock file. Uses a real Darwin `flock` on a never-unlinked inode;
// the injected directory keeps tests off the user's real data root.
//
// The state machine is deliberately explicit so an interrupted migration can
// be tested step by step:
//
//   acquire (lock + ownerEpoch + 1) -> reconcile (format check, pending list)
//   -> publishReady -> writer
//   -> beginMigration (frozen) -> markPendingForVerification -> flush -> release
//   -> next holder acquire -> reconcile -> publishReady
//
// A second writer that cannot take the lock only reads the published snapshot.
// If a new holder fails its health check, it must stop and release the lock
// before the old holder may re-acquire; re-acquire still has to pass the
// format compatibility check or it stays stopped.
import Foundation
import Darwin

struct OwnershipConfiguration: Equatable, Sendable {
    /// Format stamped into every snapshot this writer persists.
    var writeFormatVersion: Int = 1
    /// Formats this writer can prove compatible before it may write again.
    var readableFormatVersions: ClosedRange<Int> = 1...1

    static let standard = OwnershipConfiguration()
}

struct OwnershipPendingAction: Codable, Equatable, Sendable {
    let id: UUID
    let summary: String
    var needsVerification: Bool
}

/// Published state that any reader may inspect. `pending` entries are actions
/// that were not confirmed before a migration; the next writer records them as
/// `needsVerification` and must not replay them.
struct OwnershipSnapshot: Codable, Equatable, Sendable {
    var formatVersion: Int = 1
    var stateVersion: UInt64 = 0
    var lastOwnerEpoch: UInt64 = 0
    var payload: [String: String] = [:]
    var pending: [OwnershipPendingAction] = []
}

/// Written under the lock after `ownerEpoch` is incremented and `ready` flips
/// to true only after reconcile + health checks.
struct OwnershipRecord: Codable, Equatable, Sendable {
    var ownerEpoch: UInt64
    var ownerID: UUID
    var ready: Bool
    var formatVersion: Int
    var updatedAtMilliseconds: Int64
}

enum OwnershipIssue: Error, Equatable {
    case directoryUnsafe
    case lockFileUnsafe
    case ioFailure
    case ownerRecordCorrupt
    case snapshotCorrupt
    case incompatibleFormat(found: Int, readable: ClosedRange<Int>)
    case invalidState(String)
}

enum OwnershipState: Equatable {
    case closed
    case readOnly(CoordReason)
    case acquiring
    case writer
    case frozen
    case flushed
    /// The host confirmed listeners/engines accepted by this writer are
    /// stopped; only now may the lock be released for a handoff.
    case servicesStopped
    case released
    case stopped(CoordReason)
}

enum OwnershipAcquireResult: Equatable {
    case acquired(epoch: UInt64)
    /// Another writer holds the lock. Only the published snapshot is readable.
    case denied(CoordReason, published: OwnershipSnapshot?)
    case failed(OwnershipIssue)
}

enum OwnershipReconcileResult: Equatable {
    /// Reconciled; call `publishReady()` before any write.
    case ready(needsVerification: [OwnershipPendingAction], snapshot: OwnershipSnapshot)
    /// Cannot prove format compatibility: lock was released and writes stopped.
    case incompatible(found: Int, readable: ClosedRange<Int>)
    case failed(OwnershipIssue)
}

enum OwnershipWriteResult: Equatable {
    case written(stateVersion: UInt64)
    case rejected(CoordReason)
}

/// One writer candidate. Constructing it touches nothing; `acquire()` does.
final class SingleWriter {
    let directory: URL
    let configuration: OwnershipConfiguration
    let ownerID: UUID
    let clock: any CoordinationClock

    private(set) var state: OwnershipState = .closed
    private(set) var epoch: UInt64 = 0
    private(set) var snapshot: OwnershipSnapshot?
    private var fd: Int32 = -1

    private var lockURL: URL { directory.appendingPathComponent("owner.lock", isDirectory: false) }
    private var recordURL: URL { directory.appendingPathComponent("owner.json", isDirectory: false) }
    private var snapshotURL: URL { directory.appendingPathComponent("snapshot.json", isDirectory: false) }

    init(
        directory: URL,
        configuration: OwnershipConfiguration = .standard,
        ownerID: UUID = UUID(),
        clock: any CoordinationClock
    ) {
        self.directory = directory
        self.configuration = configuration
        self.ownerID = ownerID
        self.clock = clock
    }

    deinit {
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
    }

    // MARK: Published read-only views

    /// Read the last published snapshot without taking the lock. This is the
    /// only thing a denied second writer may do.
    static func readPublishedSnapshot(in directory: URL) -> OwnershipSnapshot? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("snapshot.json")) else { return nil }
        return try? JSONDecoder().decode(OwnershipSnapshot.self, from: data)
    }

    static func readOwnerRecord(in directory: URL) -> OwnershipRecord? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("owner.json")) else { return nil }
        return try? JSONDecoder().decode(OwnershipRecord.self, from: data)
    }

    func readPublishedSnapshot() -> OwnershipSnapshot? {
        Self.readPublishedSnapshot(in: directory)
    }

    // MARK: Acquire / reconcile / ready

    /// Open the fixed private lock file and take an exclusive `flock`.
    /// On success increments the persisted ownerEpoch and leaves the writer
    /// in `.acquiring`; it is not allowed to write until `reconcile()` and
    /// `publishReady()` succeed.
    @discardableResult
    func acquire() -> OwnershipAcquireResult {
        if fd >= 0 {
            return .acquired(epoch: epoch)
        }
        do {
            try ensurePrivateDirectory()
        } catch let issue as OwnershipIssue {
            state = .stopped(.journalUnavailable)
            return .failed(issue)
        } catch {
            state = .stopped(.journalUnavailable)
            return .failed(.directoryUnsafe)
        }

        let handle = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard handle >= 0 else {
            state = .stopped(.journalUnavailable)
            return .failed(.lockFileUnsafe)
        }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_uid == geteuid(),
              (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              (info.st_mode & 0o077) == 0 else {
            close(handle)
            state = .stopped(.journalUnavailable)
            return .failed(.lockFileUnsafe)
        }
        if flock(handle, LOCK_EX | LOCK_NB) != 0 {
            let busy = errno == EWOULDBLOCK || errno == EAGAIN
            close(handle)
            let reason: CoordReason = busy ? .ownerBusy : .journalUnavailable
            state = .readOnly(reason)
            return .denied(reason, published: Self.readPublishedSnapshot(in: directory))
        }

        let oldRecord: OwnershipRecord?
        do {
            oldRecord = try loadOwnerRecord()
        } catch {
            _ = flock(handle, LOCK_UN)
            close(handle)
            state = .stopped(.journalUnavailable)
            return .failed(.ownerRecordCorrupt)
        }
        let nextEpoch = (oldRecord?.ownerEpoch ?? 0) + 1
        let record = OwnershipRecord(
            ownerEpoch: nextEpoch, ownerID: ownerID, ready: false,
            formatVersion: configuration.writeFormatVersion,
            updatedAtMilliseconds: clock.nowMilliseconds())
        do {
            try persistOwnerRecord(record)
        } catch {
            _ = flock(handle, LOCK_UN)
            close(handle)
            state = .stopped(.journalUnavailable)
            return .failed(.ioFailure)
        }
        fd = handle
        epoch = nextEpoch
        snapshot = nil
        state = .acquiring
        return .acquired(epoch: nextEpoch)
    }

    /// Load the published snapshot under the fresh lock and check that its
    /// format is one this writer can prove compatible. A failure closes the
    /// lock: the old holder may not resume on an unverified format.
    @discardableResult
    func reconcile() -> OwnershipReconcileResult {
        guard fd >= 0, state == .acquiring else {
            return .failed(.invalidState("reconcile requires the lock after acquire"))
        }
        let loaded: OwnershipSnapshot
        if let data = try? Data(contentsOf: snapshotURL) {
            guard let decoded = try? JSONDecoder().decode(OwnershipSnapshot.self, from: data) else {
                stopLocked(.journalUnavailable)
                return .failed(.snapshotCorrupt)
            }
            loaded = decoded
        } else {
            loaded = OwnershipSnapshot(
                formatVersion: configuration.writeFormatVersion,
                stateVersion: 0, lastOwnerEpoch: 0, payload: [:], pending: [])
        }
        guard configuration.readableFormatVersions.contains(loaded.formatVersion) else {
            let found = loaded.formatVersion
            let readable = configuration.readableFormatVersions
            stopLocked(.journalUnavailable)
            return .incompatible(found: found, readable: readable)
        }
        snapshot = loaded
        let needsVerification = loaded.pending.filter(\.needsVerification)
        return .ready(needsVerification: needsVerification, snapshot: loaded)
    }

    /// Publish readiness under the same lock. Only now are new writes allowed.
    @discardableResult
    func publishReady() -> Bool {
        guard fd >= 0, state == .acquiring else { return false }
        let record = OwnershipRecord(
            ownerEpoch: epoch, ownerID: ownerID, ready: true,
            formatVersion: configuration.writeFormatVersion,
            updatedAtMilliseconds: clock.nowMilliseconds())
        do {
            try persistOwnerRecord(record)
        } catch {
            return false
        }
        state = .writer
        return true
    }

    // MARK: Writes

    /// Mutate the published snapshot. Requires the exclusive lock and the
    /// `.writer` state; an optional expectedEpoch catches queued commands that
    /// were authorised under a previous owner generation.
    @discardableResult
    func mutate(expectedEpoch: UInt64? = nil, _ body: (inout OwnershipSnapshot) -> Void) -> OwnershipWriteResult {
        guard state == .writer, fd >= 0 else {
            switch state {
            case .frozen, .flushed, .readOnly: return .rejected(.ownerBusy)
            default: return .rejected(.staleEpoch)
            }
        }
        if let expectedEpoch, expectedEpoch != epoch { return .rejected(.staleEpoch) }
        var next = snapshot ?? OwnershipSnapshot(formatVersion: configuration.writeFormatVersion)
        body(&next)
        next.formatVersion = configuration.writeFormatVersion
        next.stateVersion += 1
        next.lastOwnerEpoch = epoch
        do {
            try persistSnapshot(next)
        } catch {
            return .rejected(.journalUnavailable)
        }
        snapshot = next
        return .written(stateVersion: next.stateVersion)
    }

    // MARK: Migration

    /// Freeze: reject all new actions while the old holder drains.
    @discardableResult
    func beginMigration() -> Bool {
        guard state == .writer, fd >= 0 else { return false }
        state = .frozen
        return true
    }

    /// Mark every pending action as needing verification. The next holder must
    /// not replay them; it gets the same list from `reconcile()`.
    @discardableResult
    func markPendingForVerification() -> Int {
        guard state == .frozen, var next = snapshot else { return 0 }
        var count = 0
        for index in next.pending.indices where !next.pending[index].needsVerification {
            next.pending[index].needsVerification = true
            count += 1
        }
        next.stateVersion += 1
        do {
            try persistSnapshot(next)
        } catch {
            return 0
        }
        snapshot = next
        return count
    }

    /// Flush the frozen snapshot while still holding the lock. The caller
    /// stops services before `release()`.
    @discardableResult
    func flush() -> Bool {
        guard state == .frozen, let snapshot else { return false }
        do {
            try persistSnapshot(snapshot)
        } catch {
            return false
        }
        state = .flushed
        return true
    }

    /// Host hook after `flush()`: confirm that all listeners, engines and other
    /// services owned by this writer are stopped. A released lock must never
    /// leave a service of the old holder running.
    @discardableResult
    func stopServices() -> Bool {
        guard state == .flushed, fd >= 0 else { return false }
        state = .servicesStopped
        return true
    }

    /// Release the lock without deleting the lock file inode. Keeps the last
    /// epoch so stale commands from this instance stay distinguishable.
    /// After a migration started, the caller must flush and then stop
    /// services first; a crash exits through the OS dropping the flock.
    @discardableResult
    func release() -> Bool {
        guard fd >= 0 else { return false }
        guard state == .writer || state == .acquiring || state == .servicesStopped else { return false }
        let record = OwnershipRecord(
            ownerEpoch: epoch, ownerID: ownerID, ready: false,
            formatVersion: configuration.writeFormatVersion,
            updatedAtMilliseconds: clock.nowMilliseconds())
        try? persistOwnerRecord(record)
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
        state = .released
        return true
    }

    /// New holder health check failed: stop new side first, then release the
    /// lock. Only after this returns can the old holder try to re-acquire.
    @discardableResult
    func failHealthCheck(reason: CoordReason = .journalUnavailable) -> Bool {
        guard fd >= 0 else { return false }
        let record = OwnershipRecord(
            ownerEpoch: epoch, ownerID: ownerID, ready: false,
            formatVersion: configuration.writeFormatVersion,
            updatedAtMilliseconds: clock.nowMilliseconds())
        try? persistOwnerRecord(record)
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
        state = .stopped(reason)
        return true
    }

    /// Test-only crash simulation: close the descriptor (so the kernel drops
    /// the flock) without publishing a release record. A real crash looks the
    /// same to other writers.
    func simulateProcessCrash() {
        guard fd >= 0 else { return }
        close(fd)
        fd = -1
        state = .stopped(.journalUnavailable)
    }

    // MARK: Private file helpers

    private func ensurePrivateDirectory() throws {
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            _ = chmod(directory.path, 0o700)
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), (info.st_mode & 0o077) == 0 else {
            throw OwnershipIssue.directoryUnsafe
        }
    }

    private func loadOwnerRecord() throws -> OwnershipRecord? {
        guard FileManager.default.fileExists(atPath: recordURL.path) else { return nil }
        guard let data = try? Data(contentsOf: recordURL),
              let record = try? JSONDecoder().decode(OwnershipRecord.self, from: data) else {
            throw OwnershipIssue.ownerRecordCorrupt
        }
        return record
    }

    private func persistOwnerRecord(_ record: OwnershipRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try atomicWrite(try encoder.encode(record), to: recordURL)
    }

    private func persistSnapshot(_ snapshot: OwnershipSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try atomicWrite(try encoder.encode(snapshot), to: snapshotURL)
    }

    /// Same-directory temp file, 0600, rename over the published name, then
    /// fsync the directory. The lock file itself is never renamed or removed.
    private func atomicWrite(_ data: Data, to url: URL) throws {
        let temporary = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(ownerID.uuidString).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: [.atomic])
            _ = chmod(temporary.path, 0o600)
            if rename(temporary.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: temporary)
                throw OwnershipIssue.ioFailure
            }
            let dirFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if dirFD >= 0 {
                _ = fsync(dirFD)
                close(dirFD)
            }
        } catch let issue as OwnershipIssue {
            throw issue
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw OwnershipIssue.ioFailure
        }
    }

    private func stopLocked(_ reason: CoordReason) {
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
        state = .stopped(reason)
    }
}
