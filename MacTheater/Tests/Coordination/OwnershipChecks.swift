// SPDX-License-Identifier: GPL-3.0-or-later
//
// B: RFC 0004 §2 single-writer ownership, fixed lock file, ownerEpoch
// increments, migration freeze/drain/flush/release and failed-new-holder
// rollback. Uses real flock on scratch directories under `.build/` and real
// subprocess contention (T133).
import Foundation
import Darwin

@main struct OwnershipChecks {
    static func main() throws {
        let args = CommandLine.arguments
        if args.count >= 2, args[1] == "--child" {
            childMode(Array(args.dropFirst(2)))
            return
        }
        guard args.count >= 2 else {
            print("usage: OwnershipChecks <scratch-directory>")
            exit(64)
        }
        let scratch = URL(fileURLWithPath: args[1], isDirectory: true)
        var c = CheckRunner("ownership")
        try exclusiveAndReadOnly(&c, scratch: scratch)
        try migrationHappyPath(&c, scratch: scratch)
        try migrationCrashInterruption(&c, scratch: scratch)
        try healthCheckFailureRollback(&c, scratch: scratch)
        try incompatibleFormatStopsWrites(&c, scratch: scratch)
        try corruptRecordFailsClosed(&c, scratch: scratch)
        try lockFileSafety(&c, scratch: scratch)
        try multiProcessContention(&c, scratch: scratch)
        try ownershipCoordinatorHandoff(&c, scratch: scratch)
        c.finish()
    }

    // MARK: Subprocess modes

    /// Child modes:
    ///   --child <dir> contend <barrier-dir> <tag>
    ///   --child <dir> crash
    private static func childMode(_ args: [String]) {
        guard args.count >= 2 else { exit(64) }
        let directory = URL(fileURLWithPath: args[0], isDirectory: true)
        let writer = SingleWriter(directory: directory, clock: ManualCoordinationClock())
        switch args[1] {
        case "contend":
            guard args.count >= 4 else { exit(64) }
            let barrier = URL(fileURLWithPath: args[2], isDirectory: true)
            let tag = args[3]
            let ready = barrier.appendingPathComponent("ready-\(tag)")
            try? Data("ready".utf8).write(to: ready)
            let go = barrier.appendingPathComponent("go")
            let waitUntil = Date().addingTimeInterval(30)
            while !FileManager.default.fileExists(atPath: go.path), Date() < waitUntil {
                usleep(5_000)
            }
            guard case .acquired(let epoch) = writer.acquire() else {
                exit(42)
            }
            try? Data("\(epoch) \(getpid())".utf8).write(
                to: barrier.appendingPathComponent("winner-\(tag)"))
            // Hold long enough that every other contender must observe the lock.
            usleep(1_500_000)
            _ = writer.release()
            exit(0)
        case "crash":
            guard case .acquired = writer.acquire() else { exit(42) }
            // Immediate process death: the kernel drops flock; no release record.
            _exit(7)
        default:
            exit(64)
        }
    }

    private static func makePrivateDirectory(_ url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        _ = chmod(url.path, 0o700)
    }

    private static func waitForFiles(_ urls: [URL], timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            if urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { return true }
            usleep(10_000)
        }
        return urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) })
    }

    // MARK: 1. Exclusive writer + read-only second writer

    private static func exclusiveAndReadOnly(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("exclusive", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(1_000)
        let ownerA = UUID()
        let a = SingleWriter(directory: dir, ownerID: ownerA, clock: clock)
        guard case .acquired(let epoch1) = a.acquire() else {
            c.check(false, "first acquire succeeds")
            return
        }
        c.equal(epoch1, 1, "first acquire increments ownerEpoch to 1")
        c.equal(a.state, .acquiring, "acquire leaves writer in acquiring before reconcile")
        c.equal(a.mutate { $0.payload["tooEarly"] = "1" }, .rejected(.staleEpoch), "acquiring writer cannot write before reconcile")
        let lockAttributes = try FileManager.default.attributesOfItem(
            atPath: dir.appendingPathComponent("owner.lock").path)
        let lockPermissions = (lockAttributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
        c.equal(lockPermissions, 0o600, "lock file is created 0600")
        guard case .ready(let needs, let initial) = a.reconcile() else {
            c.check(false, "reconcile succeeds")
            return
        }
        c.check(needs.isEmpty, "fresh directory reconcile has no pending actions")
        c.equal(initial.stateVersion, 0, "fresh snapshot stateVersion is 0")
        c.check(a.publishReady(), "publishReady succeeds")
        c.equal(a.state, .writer, "writer is exclusive after publishReady")
        let pending = OwnershipPendingAction(id: UUID(), summary: "write-1", needsVerification: false)
        guard case .written(let version1) = a.mutate({
            $0.payload["route"] = "7"
            $0.pending = [pending]
        }) else {
            c.check(false, "first write succeeds")
            return
        }
        c.equal(version1, 1, "write bumps stateVersion")
        c.equal(SingleWriter.readOwnerRecord(in: dir)?.ownerEpoch, 1, "owner record epoch 1")
        c.equal(SingleWriter.readOwnerRecord(in: dir)?.ready, true, "owner record ready after publishReady")

        let b = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .denied(let reason, let published) = b.acquire() else {
            c.check(false, "second writer denied")
            return
        }
        c.equal(reason, .ownerBusy, "second writer is denied OWNER_BUSY")
        c.equal(b.state, .readOnly(.ownerBusy), "second writer stays read-only")
        c.equal(published?.payload["route"], "7", "denied writer reads the published snapshot")
        c.equal(SingleWriter.readOwnerRecord(in: dir)?.ownerEpoch, 1, "denied writer never increments ownerEpoch")
        c.equal(b.mutate { $0.payload["route"] = "99" }, .rejected(.ownerBusy), "read-only writer cannot mutate")
        c.equal(b.readPublishedSnapshot()?.payload["route"], "7", "read-only snapshot still original")
        c.equal(a.readPublishedSnapshot()?.payload["route"], "7", "writer snapshot still original")
        c.check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("owner.lock").path), "lock file inode is retained")

        c.check(a.release(), "writer releases lock")
        c.equal(a.mutate { $0.payload["route"] = "100" }, .rejected(.staleEpoch), "released writer cannot mutate")
        // After release the held descriptor is closed; the same candidate may re-acquire.
        guard case .acquired(let epoch2) = a.acquire() else {
            c.check(false, "re-acquire after release")
            return
        }
        c.equal(epoch2, 2, "re-acquire increments ownerEpoch again")
        c.equal(a.mutate { $0.payload["stillAcquiring"] = "1" }, .rejected(.staleEpoch), "re-acquired writer must reconcile first")
        _ = a.reconcile()
        c.check(a.publishReady(), "re-acquired writer publishes ready")
        c.check(a.mutate { $0.payload["route"] = "8" } == .written(stateVersion: 2), "re-acquired writer can write")
        _ = a.release()
    }

    // MARK: 2. Migration happy path

    private static func migrationHappyPath(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("migration", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(2_000)
        let a = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch1) = a.acquire() else {
            c.check(false, "migration old holder acquires")
            return
        }
        c.equal(epoch1, 1, "migration starts at epoch 1")
        guard case .ready = a.reconcile() else {
            c.check(false, "migration old reconcile")
            return
        }
        c.check(a.publishReady(), "migration old publishes ready")
        let pendingID = UUID(), otherID = UUID()
        guard case .written = a.mutate({
            $0.payload["route"] = "7"
            $0.payload["playback"] = "movie-42"
            $0.pending = [
                OwnershipPendingAction(id: pendingID, summary: "write-1", needsVerification: false),
                OwnershipPendingAction(id: otherID, summary: "cleanup-1", needsVerification: true),
            ]
        }) else {
            c.check(false, "migration pre-write succeeds")
            return
        }
        c.check(a.beginMigration(), "beginMigration freezes writer")
        c.equal(a.state, .frozen, "writer state is frozen")
        c.equal(a.mutate { $0.payload["newAction"] = "1" }, .rejected(.ownerBusy), "frozen writer refuses new actions")
        c.equal(a.markPendingForVerification(), 1, "only unverified pending action marked")
        c.equal(a.snapshot?.pending.first(where: { $0.id == pendingID })?.needsVerification, true, "pending action marked needsVerification")
        c.check(a.flush(), "flush under lock")
        c.equal(a.state, .flushed, "writer state is flushed")
        c.equal(a.mutate { $0.payload["afterFlush"] = "1" }, .rejected(.ownerBusy), "flushed writer still refuses new actions")

        let b = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .denied(let busyReason, let readOnlySnapshot) = b.acquire() else {
            c.check(false, "new holder denied while old still holds lock")
            return
        }
        c.equal(busyReason, .ownerBusy, "new holder denied OWNER_BUSY before release")
        c.equal(readOnlySnapshot?.payload["route"], "7", "denied new holder may read the published snapshot while old still holds the lock")
        c.equal(a.release(), false, "release refused before host reports services stopped")
        c.check(a.stopServices(), "host reports services stopped after flush")
        c.equal(a.state, .servicesStopped, "writer state servicesStopped")
        c.equal(a.mutate { $0.payload["duringStop"] = "1" }, .rejected(.staleEpoch), "writer cannot write after services stop")
        c.check(a.release(), "old holder releases after flush and service stop")
        c.equal(a.state, .released, "old holder state released")

        guard case .acquired(let epoch2) = b.acquire() else {
            c.check(false, "new holder acquires after release")
            return
        }
        c.equal(epoch2, 2, "new holder increments ownerEpoch to 2")
        c.equal(SingleWriter.readOwnerRecord(in: dir)?.ready, false, "new holder is not published ready yet")
        c.equal(b.mutate { $0.payload["tooEarly"] = "1" }, .rejected(.staleEpoch), "new holder cannot write before reconcile")
        guard case .ready(let needs, let loaded) = b.reconcile() else {
            c.check(false, "new holder reconciles")
            return
        }
        c.equal(needs.map(\.id), [pendingID, otherID], "reconcile returns every pending action marked for verification")
        c.equal(loaded.payload["route"], "7", "reconcile loaded the flushed snapshot")
        c.equal(loaded.payload["playback"], "movie-42", "reconcile loaded all flushed keys")
        c.equal(b.mutate { $0.payload["beforeReady"] = "1" }, .rejected(.staleEpoch), "reconciled writer still refuses writes before publishReady")
        c.equal(b.publishReady(), true, "new holder publishes ready")
        guard case .written(let v2) = b.mutate({ $0.payload["route"] = "8" }) else {
            c.check(false, "new holder writes after ready")
            return
        }
        c.equal(v2, 3, "migration writes continue stateVersion")
        c.equal(a.mutate { $0.payload["oldWriter"] = "1" }, .rejected(.staleEpoch), "old released writer cannot write")
        c.equal(b.mutate(expectedEpoch: 1) { $0.payload["staleQueued"] = "1" }, .rejected(.staleEpoch), "queued command bound to old ownerEpoch rejected")
        c.check(b.mutate(expectedEpoch: 2) { $0.payload["queuedOk"] = "1" } == .written(stateVersion: 4), "queued command bound to current epoch accepted")
        c.equal(b.readPublishedSnapshot()?.payload["oldWriter"], nil, "rejected stale write did not leak into snapshot")
        c.equal(b.readPublishedSnapshot()?.payload["staleQueued"], nil, "rejected stale queued command did not leak")
        c.check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("owner.lock").path), "lock file still the same inode after migration")
        _ = b.release()
    }

    // MARK: 3. Crash mid-migration

    private static func migrationCrashInterruption(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("crash-migration", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(3_000)
        let a = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired = a.acquire(), case .ready = a.reconcile(), a.publishReady() else {
            c.check(false, "crash-migration old holder ready")
            return
        }
        let pendingID = UUID()
        guard case .written = a.mutate({
            $0.payload["route"] = "7"
            $0.pending = [OwnershipPendingAction(id: pendingID, summary: "write-1", needsVerification: false)]
        }) else {
            c.check(false, "crash-migration pre-write")
            return
        }
        c.check(a.beginMigration(), "crash-migration froze old holder")
        c.equal(a.markPendingForVerification(), 1, "crash-migration marked pending")
        c.check(a.flush(), "crash-migration flushed")
        // Process dies between flush and release: OS drops flock, no release record.
        a.simulateProcessCrash()
        c.equal(a.state, .stopped(.journalUnavailable), "simulated crash is not a clean release")

        let b = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch2) = b.acquire() else {
            c.check(false, "new holder acquires after old crash releases flock")
            return
        }
        c.equal(epoch2, 2, "crash release still advances ownerEpoch")
        guard case .ready(let needs, let loaded) = b.reconcile() else {
            c.check(false, "new holder reconciles after crash")
            return
        }
        c.equal(needs.map(\.id), [pendingID], "crash-interrupted pending is marked for verification, not replayed")
        c.equal(loaded.payload["route"], "7", "flushed snapshot survived crash")
        c.check(b.publishReady(), "new holder publishes ready after crash")
        c.check(b.mutate { $0.payload["route"] = "8" } == .written(stateVersion: 3), "new holder writes after crash recovery")
        c.equal(a.mutate { $0.payload["ghost"] = "1" }, .rejected(.staleEpoch), "crashed old holder object cannot write")
        _ = b.release()
    }

    // MARK: 4. New-holder health check failure -> stop new, release, old re-acquires

    private static func healthCheckFailureRollback(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("health-failure", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(4_000)
        let a = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired = a.acquire(), case .ready = a.reconcile(), a.publishReady() else {
            c.check(false, "health-failure old holder ready")
            return
        }
        guard case .written = a.mutate({ $0.payload["route"] = "7" }) else {
            c.check(false, "health-failure pre-write")
            return
        }
        c.check(a.beginMigration(), "health-failure old freezes")
        _ = a.markPendingForVerification()
        c.check(a.flush(), "health-failure old flushes")
        c.check(a.stopServices(), "health-failure old stops services")
        c.check(a.release(), "health-failure old releases after stop")

        let b = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch2) = b.acquire(), case .ready = b.reconcile() else {
            c.check(false, "health-failure new holder acquires and reconciles")
            return
        }
        c.equal(epoch2, 2, "health-failure new holder got epoch 2")
        // While the new holder still holds the lock the old holder must be denied.
        guard case .denied(let busy, _) = a.acquire() else {
            c.check(false, "old holder denied while failed-new still holds lock")
            return
        }
        c.equal(busy, .ownerBusy, "old holder sees OWNER_BUSY until the new holder really stops")
        // New holder fails its health check: stop first, then release; never publish ready.
        c.equal(b.failHealthCheck(), true, "new holder fails health check and stops")
        c.equal(b.state, .stopped(.journalUnavailable), "failed new holder is stopped")
        c.equal(b.mutate { $0.payload["sickWrite"] = "1" }, .rejected(.staleEpoch), "failed new holder cannot write")
        c.equal(SingleWriter.readOwnerRecord(in: dir)?.ready, false, "failed new holder never published ready")

        guard case .acquired(let epoch3) = a.acquire() else {
            c.check(false, "old holder re-acquires only after new lock release")
            return
        }
        c.equal(epoch3, 3, "old holder re-acquire increments ownerEpoch to 3")
        guard case .ready(let needs, let loaded) = a.reconcile() else {
            c.check(false, "old holder re-reconciles compatible format")
            return
        }
        c.check(needs.isEmpty, "no pending actions were lost")
        c.equal(loaded.payload["route"], "7", "old holder sees the compatible snapshot")
        c.check(a.publishReady(), "old holder publishes ready again")
        c.check(a.mutate { $0.payload["route"] = "8" } == .written(stateVersion: 3), "old holder writes after rollback")
        c.equal(b.mutate { $0.payload["sickAfterRollback"] = "1" }, .rejected(.staleEpoch), "stopped new holder cannot write after rollback")
        _ = a.release()
    }

    // MARK: 5. Incompatible format stops writing

    private static func incompatibleFormatStopsWrites(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("incompatible", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(5_000)
        let oldConfig = OwnershipConfiguration(writeFormatVersion: 1, readableFormatVersions: 1...1)
        let a = SingleWriter(directory: dir, configuration: oldConfig, ownerID: UUID(), clock: clock)
        guard case .acquired = a.acquire(), case .ready = a.reconcile(), a.publishReady() else {
            c.check(false, "incompatible old holder ready")
            return
        }
        c.check(a.mutate { $0.payload["route"] = "7" } == .written(stateVersion: 1), "incompatible old writer wrote v1")
        _ = a.release()

        let newConfig = OwnershipConfiguration(writeFormatVersion: 2, readableFormatVersions: 1...2)
        let b = SingleWriter(directory: dir, configuration: newConfig, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch2) = b.acquire(), case .ready = b.reconcile() else {
            c.check(false, "new-format holder acquires and reconciles v1")
            return
        }
        c.equal(epoch2, 2, "new-format holder epoch 2")
        c.check(b.publishReady(), "new-format holder publishes ready")
        c.check(b.mutate { $0.payload["route"] = "8"; $0.payload["upgraded"] = "yes" } == .written(stateVersion: 2), "new-format holder writes formatVersion 2")
        c.equal(b.readPublishedSnapshot()?.formatVersion, 2, "snapshot stamped formatVersion 2")
        _ = b.release()

        guard case .acquired(let epoch3) = a.acquire() else {
            c.check(false, "old-format holder acquires lock for reconcile")
            return
        }
        c.equal(epoch3, 3, "old-format re-acquire still bumps epoch (then stops)")
        guard case .incompatible(let found, let readable) = a.reconcile() else {
            c.check(false, "old-format holder detects incompatible snapshot")
            return
        }
        c.equal(found, 2, "incompatibility reports the found format")
        c.equal(readable, 1...1, "incompatibility reports the readable range")
        c.equal(a.state, .stopped(.journalUnavailable), "incompatible old holder stops writing")
        c.equal(a.mutate { $0.payload["unsafe"] = "1" }, .rejected(.staleEpoch), "incompatible holder cannot write after stopping")
        c.equal(a.publishReady(), false, "incompatible holder cannot publish ready")
        c.equal(a.readPublishedSnapshot()?.payload["upgraded"], "yes", "snapshot before failed reconcile retained")
        // The incompatible holder released the lock when it stopped: a fresh
        // compatible reader/writer can acquire, proving no lock was left held.
        let fresh = SingleWriter(directory: dir, configuration: newConfig, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch4) = fresh.acquire() else {
            c.check(false, "fresh compatible writer acquires after stopped incompatible holder")
            return
        }
        c.equal(epoch4, 4, "stopped incompatible holder left the lock free")
        guard case .ready = fresh.reconcile() else {
            c.check(false, "fresh compatible writer reconciles")
            return
        }
        c.check(fresh.publishReady(), "fresh compatible writer publishes ready")
        _ = fresh.release()
    }

    // MARK: 6. Corrupt owner record fails closed; lock safety

    private static func corruptRecordFailsClosed(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("corrupt-record", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(6_000)
        let recordURL = dir.appendingPathComponent("owner.json")
        try Data("{not json".utf8).write(to: recordURL)
        let writer = SingleWriter(directory: dir, clock: clock)
        guard case .failed(let issue) = writer.acquire() else {
            c.check(false, "corrupt owner record fails closed")
            return
        }
        c.equal(issue, .ownerRecordCorrupt, "corrupt owner record reported")
        c.equal(writer.state, .stopped(.journalUnavailable), "corrupt record leaves writer stopped")
        let stillCorrupt = try Data(contentsOf: recordURL)
        c.equal(stillCorrupt, Data("{not json".utf8), "corrupt owner record is not overwritten")
        // Lock must have been released on failure: another candidate can try.
        let second = SingleWriter(directory: dir, clock: clock)
        guard case .failed(let secondIssue) = second.acquire() else {
            c.check(false, "second writer also fails on corrupt record")
            return
        }
        c.equal(secondIssue, .ownerRecordCorrupt, "second writer also fails closed, not denies as busy")
    }

    private static func lockFileSafety(_ c: inout CheckRunner, scratch: URL) throws {
        let clock = ManualCoordinationClock(7_000)

        let symlinkDir = scratch.appendingPathComponent("lock-symlink", isDirectory: true)
        try makePrivateDirectory(symlinkDir)
        let target = scratch.appendingPathComponent("symlink-target.txt")
        try Data("untouched".utf8).write(to: target)
        let lock = symlinkDir.appendingPathComponent("owner.lock")
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        let symlinkWriter = SingleWriter(directory: symlinkDir, clock: clock)
        guard case .failed(let issue) = symlinkWriter.acquire() else {
            c.check(false, "symlink lock file rejected")
            return
        }
        c.equal(issue, .lockFileUnsafe, "symlink at lock path rejected")
        let targetContents = try Data(contentsOf: target)
        c.equal(targetContents, Data("untouched".utf8), "symlink target untouched")
        c.equal(symlinkWriter.mutate { $0.payload["x"] = "1" }, .rejected(.staleEpoch), "symlink lock writer cannot write")

        let looseDir = scratch.appendingPathComponent("loose-dir", isDirectory: true)
        try makePrivateDirectory(looseDir)
        _ = chmod(looseDir.path, 0o755)
        let looseWriter = SingleWriter(directory: looseDir, clock: clock)
        guard case .failed(let looseIssue) = looseWriter.acquire() else {
            c.check(false, "non-private directory rejected")
            return
        }
        c.equal(looseIssue, .directoryUnsafe, "directory with group/other permissions rejected")
        c.equal(looseWriter.state, .stopped(.journalUnavailable), "unsafe directory leaves writer stopped")

        let okDir = scratch.appendingPathComponent("clean-lock", isDirectory: true)
        try makePrivateDirectory(okDir)
        let probe = SingleWriter(directory: okDir, clock: clock)
        guard case .acquired = probe.acquire() else {
            c.check(false, "clean lock directory acquires")
            return
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: okDir.appendingPathComponent("owner.lock").path)
        c.equal((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600, "lock file permission is 0600")
        c.check(FileManager.default.fileExists(atPath: okDir.appendingPathComponent("owner.lock").path), "lock file exists after acquire")
        _ = probe.release()
        c.check(FileManager.default.fileExists(atPath: okDir.appendingPathComponent("owner.lock").path), "release keeps the lock inode")
    }

    // MARK: 6b. Ownership handoff -> coordinator ownerEpoch -> clients re-handshake

    private static func ownershipCoordinatorHandoff(_ c: inout CheckRunner, scratch: URL) throws {
        let dir = scratch.appendingPathComponent("handoff", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(9_000)
        let old = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch1) = old.acquire(), case .ready = old.reconcile(), old.publishReady() else {
            c.check(false, "handoff old writer ready")
            return
        }
        c.equal(epoch1, 1, "handoff old writer epoch 1")
        _ = old.mutate { $0.payload["route"] = "7" }

        // A coordinator at the old ownerEpoch has a connected/ready UI and one
        // queued ReturnHome bound to that epoch and session.
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration, ownerEpoch: epoch1)
        let ui = UIHandshakeState(buildID: "handoff-ui", routeEpoch: 1)
        guard let welcome1 = connectReadyUI(core, ui)?.welcome else {
            c.check(false, "handoff UI connects at old epoch")
            return
        }
        let oldRequestID = UUID()
        let oldDraft = CoordReturnDraft(
            requestID: oldRequestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: welcome1.sessionID, ownerEpoch: epoch1, expectedRouteEpoch: 2,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let oldRequest) = core.dispatchReturnHome(oldDraft) else {
            c.check(false, "handoff old-epoch request issued")
            return
        }
        guard case .accepted(let oldAccepted) = ui.receiveReturnHome(oldRequest, now: clock.nowMilliseconds()) else {
            c.check(false, "handoff old request accepted")
            return
        }

        // Migrate: freeze -> pending -> flush -> stop services -> release; new holder epoch 2.
        c.check(old.beginMigration(), "handoff old freezes")
        c.equal(old.markPendingForVerification(), 0, "handoff no pending actions")
        c.check(old.flush() && old.stopServices() && old.release(), "handoff old flushes, stops and releases")
        let newWriter = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired(let epoch2) = newWriter.acquire(), case .ready = newWriter.reconcile(), newWriter.publishReady() else {
            c.check(false, "handoff new writer acquires epoch 2")
            return
        }
        c.equal(epoch2, 2, "handoff new writer epoch 2")
        c.equal(core.adoptOwnerEpoch(epoch2), true, "coordinator adopts the new writer's ownerEpoch")
        c.equal(core.ownerEpoch, 2, "coordinator is at ownerEpoch 2")
        c.equal(core.returnProgress(oldRequestID)?.status, .superseded(.staleEpoch), "old-epoch request superseded by handoff")
        c.check(core.allConnectionViews().isEmpty, "old UI sessions invalidated by handoff")
        c.equal(core.receiveAccepted(oldAccepted, connectionID: welcome1.connectionID), .dropped(.staleEpoch), "old-session receipt dropped after handoff")

        // Clients re-handshake: same instance ID, new session and ownerEpoch.
        ui.prepareReconnect()
        guard case .welcome(let welcome2) = core.connect(ui.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "handoff UI re-handshakes")
            return
        }
        c.equal(welcome2.ownerEpoch, 2, "re-handshake sees the new ownerEpoch")
        c.check(welcome2.sessionID != welcome1.sessionID, "re-handshake gets a new session")
        c.check(ui.receiveWelcome(welcome2), "UI accepts handoff Welcome")
        guard let ready2 = ui.markReady(window: .front, interactive: true) else {
            c.check(false, "handoff UI Ready")
            return
        }
        c.equal(core.receiveReady(ready2, connectionID: welcome2.connectionID), .applied, "handoff Ready applied")
        let newRequestID = UUID()
        let newDraft = CoordReturnDraft(
            requestID: newRequestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: welcome2.sessionID, ownerEpoch: 2, expectedRouteEpoch: 2,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let newRequest) = core.dispatchReturnHome(newDraft) else {
            c.check(false, "post-handoff request issued")
            return
        }
        guard case .accepted(let newAccepted) = ui.receiveReturnHome(newRequest, now: clock.nowMilliseconds()),
              core.receiveAccepted(newAccepted, connectionID: welcome2.connectionID) == .applied,
              let visible = ui.publishHome(requestID: newRequestID, readback: .verified, now: clock.nowMilliseconds()),
              core.receiveHomeVisible(visible, connectionID: welcome2.connectionID) == .applied else {
            c.check(false, "post-handoff home verified")
            return
        }
        c.equal(core.returnProgress(newRequestID)?.status, .returned, "post-handoff ReturnHome succeeds")
        c.equal(old.mutate { $0.payload["afterHandoff"] = "1" }, .rejected(.staleEpoch), "old writer cannot write after handoff")
        c.check(newWriter.mutate { $0.payload["route"] = "8" } == .written(stateVersion: 3), "new writer writes after handoff")
        c.equal(newWriter.readPublishedSnapshot()?.payload["afterHandoff"], nil, "old write did not reach the snapshot")
        _ = newWriter.release()
    }

    // MARK: 7. Real multi-process lock contention (T133)

    private static func multiProcessContention(_ c: inout CheckRunner, scratch: URL) throws {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        let dir = scratch.appendingPathComponent("race", isDirectory: true)
        try makePrivateDirectory(dir)
        let clock = ManualCoordinationClock(8_000)

        func spawnContender(barrier: URL, tag: String) throws -> Process {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--child", dir.path, "contend", barrier.path, tag]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }

        // Phase 1: parent holds the lock; every child must be denied.
        let parent = SingleWriter(directory: dir, ownerID: UUID(), clock: clock)
        guard case .acquired(let parentEpoch) = parent.acquire(), case .ready = parent.reconcile(), parent.publishReady() else {
            c.check(false, "race parent acquires")
            return
        }
        c.equal(parentEpoch, 1, "race parent epoch 1")
        let barrier1 = scratch.appendingPathComponent("barrier-1", isDirectory: true)
        try makePrivateDirectory(barrier1)
        let tags1 = (0..<6).map { "a\($0)" }
        var processes1: [Process] = []
        for tag in tags1 { processes1.append(try spawnContender(barrier: barrier1, tag: tag)) }
        let ready1 = tags1.map { barrier1.appendingPathComponent("ready-\($0)") }
        c.check(waitForFiles(ready1, timeout: 30), "all six held-lock contenders reached the barrier")
        try Data("go".utf8).write(to: barrier1.appendingPathComponent("go"))
        for process in processes1 { process.waitUntilExit() }
        let statuses1 = processes1.map(\.terminationStatus)
        c.equal(statuses1.filter { $0 == 42 }.count, 6, "all six children denied while parent holds lock")
        c.equal(statuses1.filter { $0 == 0 }.count, 0, "no child acquired while parent holds lock")
        c.check(!FileManager.default.fileExists(atPath: barrier1.appendingPathComponent("winner-a0").path), "no winner file while parent holds lock")

        c.check(parent.release(), "race parent releases")

        // Phase 2: one free lock, eight simultaneous contenders: exactly one wins.
        let barrier2 = scratch.appendingPathComponent("barrier-2", isDirectory: true)
        try makePrivateDirectory(barrier2)
        let tags2 = (0..<8).map { "b\($0)" }
        var processes2: [Process] = []
        for tag in tags2 { processes2.append(try spawnContender(barrier: barrier2, tag: tag)) }
        let ready2 = tags2.map { barrier2.appendingPathComponent("ready-\($0)") }
        c.check(waitForFiles(ready2, timeout: 30), "all eight free-lock contenders reached the barrier")
        try Data("go".utf8).write(to: barrier2.appendingPathComponent("go"))
        for process in processes2 { process.waitUntilExit() }
        let statuses2 = processes2.map(\.terminationStatus)
        c.equal(statuses2.filter { $0 == 0 }.count, 1, "exactly one of eight simultaneous contenders acquired the lock")
        c.equal(statuses2.filter { $0 == 42 }.count, 7, "seven simultaneous contenders were denied")
        let winnerFiles = (try? FileManager.default.contentsOfDirectory(atPath: barrier2.path))?
            .filter { $0.hasPrefix("winner-") } ?? []
        c.equal(winnerFiles.count, 1, "exactly one winner file recorded")
        let ownerAfterRace = SingleWriter.readOwnerRecord(in: dir)
        c.equal(ownerAfterRace?.ownerEpoch, 2, "single winner incremented ownerEpoch from 1 to 2")
        c.equal(ownerAfterRace?.ready, false, "winner released without publishing ready")
        c.equal(parent.mutate { $0.payload["parentAfterRace"] = "1" }, .rejected(.staleEpoch), "parent writer cannot write after losing ownership")

        // Phase 3: a process that dies while holding the lock releases it.
        let crashDir = scratch.appendingPathComponent("crash-lock", isDirectory: true)
        try makePrivateDirectory(crashDir)
        let crash = Process()
        crash.executableURL = executable
        crash.arguments = ["--child", crashDir.path, "crash"]
        crash.standardOutput = FileHandle.nullDevice
        crash.standardError = FileHandle.nullDevice
        try crash.run()
        crash.waitUntilExit()
        c.equal(crash.terminationStatus, 7, "crash child died while holding the lock")
        c.equal(SingleWriter.readOwnerRecord(in: crashDir)?.ownerEpoch, 1, "crash child had incremented ownerEpoch")
        let survivor = SingleWriter(directory: crashDir, clock: clock)
        guard case .acquired(let survivorEpoch) = survivor.acquire() else {
            c.check(false, "survivor acquires after lock holder process death")
            return
        }
        c.equal(survivorEpoch, 2, "survivor increments ownerEpoch after crash release")
        guard case .ready = survivor.reconcile() else {
            c.check(false, "survivor reconciles after crash")
            return
        }
        c.check(survivor.publishReady(), "survivor publishes ready")
        c.check(survivor.mutate { $0.payload["afterCrash"] = "1" } == .written(stateVersion: 1), "survivor writes after crash release")
        _ = survivor.release()
    }
}
