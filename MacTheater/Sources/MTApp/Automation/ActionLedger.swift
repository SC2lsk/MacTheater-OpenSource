// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import SQLite3

/// One writer per profile. SQLite FULL commits the intent before a caller may
/// dispatch a side effect. No command text, credentials or paths are persisted.
actor ActionLedger {
    enum Issue: Error { case busy, unavailable, denied, conflict }
    enum Effect: String, Codable, Sendable {
        case pause, resume, seek, downloadPause, downloadResume, launchGame, openURL, workspaceText, workspaceFolder
        case workspaceRecycle, workspaceRestore, workspaceCopy, workspaceRename
        var requiresApproval: Bool { self == .launchGame || self == .openURL || self == .workspaceRecycle }
        // A turn may pause/resume or seek at most one player action, but those two are separate
        // resources and must not share a primary key: `playback` stays with pause/resume.
        // Download pause/resume share their own `download` slot and never collide with playback.
        var slot: String {
            switch self {
            case .pause, .resume: "playback"
            case .downloadPause, .downloadResume: "download"
            default: rawValue
            }
        }
    }
    struct Binding: Codable, Equatable, Sendable {
        let device, session, request: UUID
        let effect: Effect
        var target, grant: UUID
        var parameterDigest: Data? = nil
        var version = 1
        var id: String { [device.uuidString, session.uuidString, request.uuidString, effect.slot].joined(separator: ":") }
    }
    struct Ticket: Equatable, Sendable { let id: String; let nonce: UUID }
    private struct Pending {
        let binding: Binding
        let ticket: Ticket
        let approver: UUID
        let expiry: ContinuousClock.Instant
        var allowed = false
    }
    private var pending: [String: Pending] = [:]
    private var store: Database?

    init(directory: URL) throws {
        let db = try Database(directory)
        try db.run("UPDATE actions SET state='unknown' WHERE state='intent'")
        try db.run("UPDATE actions SET state='expired' WHERE state IN ('pending','approved')")
        store = db
    }
    private func database() throws -> Database {
        guard let store else { throw Issue.unavailable }
        return store
    }
    func close() { pending.removeAll(); store = nil }

    func propose(_ binding: Binding, approver: UUID, now: ContinuousClock.Instant = .now) throws -> Ticket {
        guard binding.version == 1, binding.effect.requiresApproval else { throw Issue.denied }
        for row in Array(pending.values) where now >= row.expiry { try invalidate(row, state: "expired") }
        guard pending.count < 64 else { throw Issue.busy }
        let ticket = Ticket(id: binding.id, nonce: UUID())
        try database().insert(binding, state: "pending")
        pending[binding.id] = Pending(binding: binding, ticket: ticket, approver: approver, expiry: now + .seconds(60))
        return ticket
    }

    func decide(_ ticket: Ticket, by device: UUID, allow: Bool) throws {
        guard var row = pending[ticket.id], row.ticket == ticket, row.approver == device, !row.allowed else { throw Issue.denied }
        guard ContinuousClock.now < row.expiry else { try invalidate(row, state: "expired"); throw Issue.denied }
        guard allow else { try invalidate(row, state: "denied"); return }
        try database().change(row.binding, from: "pending", to: "approved")
        row.allowed = true; pending[ticket.id] = row
    }

    func cancel(_ ticket: Ticket) throws {
        guard let row = pending[ticket.id], row.ticket == ticket else { throw Issue.denied }
        try invalidate(row, state: "cancelled")
    }
    func revoke(_ device: UUID) throws {
        let affected = pending.values.filter { $0.binding.device == device || $0.approver == device }
        for row in affected { pending[row.ticket.id] = nil }
        for row in affected { try invalidate(row, state: "revoked") }
    }
    private func invalidate(_ row: Pending, state: String) throws {
        pending[row.ticket.id] = nil
        try database().change(row.binding, from: row.allowed ? "approved" : "pending", to: state)
    }

    /// Close a binding that is known to have produced no side effect yet. This covers both a
    /// still-pending/approved approval that is abandoned before `consume` and an `intent` whose
    /// caller rechecked the grant/target and cancelled before dispatching the effect.
    ///
    /// The result is the terminal state `cancelled`, not `unknown`: the user is not asked to
    /// reconcile a write that was proven not to start. A later `consume` is still refused (the
    /// approval row is gone and the intent row remains), and a restart keeps `cancelled` as-is
    /// because only `intent` is promoted to `unknown`.
    func abandon(_ binding: Binding) throws {
        if let row = pending[binding.id], row.binding == binding {
            try invalidate(row, state: "cancelled")
            return
        }
        try database().change(binding, from: "intent", to: "cancelled")
    }

    /// Caller rechecks current grants and target immediately before dispatch.
    func consume(_ binding: Binding) throws {
        // A cancelled caller must not leave an approved ticket live for a later consumer.
        if Task.isCancelled {
            try? abandon(binding)
            throw CancellationError()
        }
        guard binding.version == 1 else { throw Issue.denied }
        let db = try database()
        if !binding.effect.requiresApproval { try db.insert(binding, state: "intent"); return }
        guard let row = pending[binding.id], row.binding == binding, row.allowed else { throw Issue.denied }
        guard ContinuousClock.now < row.expiry else { try invalidate(row, state: "expired"); throw Issue.denied }
        try db.change(binding, from: "approved", to: "intent")
        pending[binding.id] = nil
    }
    func complete(_ binding: Binding, confirmed: Bool) throws {
        try database().change(binding, from: "intent", to: confirmed ? "verified" : "unknown")
    }
    func uncertain() throws -> [Binding] {
        try database().queryUnknown()
    }

    private final class Database {
        private let fd: Int32
        private let handle: OpaquePointer
        init(_ directory: URL) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let lock = open(directory.appendingPathComponent("writer.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard lock >= 0 else { throw Issue.unavailable }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lock); throw Issue.busy }
            var db: OpaquePointer?
            let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_FULLMUTEX
            guard sqlite3_open_v2(directory.appendingPathComponent("actions.sqlite").path, &db, flags, nil) == SQLITE_OK,
                  let db else { sqlite3_close(db); Darwin.close(lock); throw Issue.unavailable }
            fd = lock; handle = db
            try run("PRAGMA synchronous=FULL")
            try run("CREATE TABLE IF NOT EXISTS actions (id TEXT PRIMARY KEY, binding TEXT NOT NULL, state TEXT NOT NULL, created INTEGER NOT NULL DEFAULT (unixepoch()))")
        }
        deinit { sqlite3_close(handle); Darwin.close(fd) }
        private func encoded(_ binding: Binding) throws -> String {
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            return try encoder.encode(binding).base64EncodedString()
        }
        func insert(_ binding: Binding, state: String) throws {
            try run("INSERT INTO actions(id,binding,state) VALUES(?,?,?)", [binding.id, try encoded(binding), state])
        }
        func change(_ binding: Binding, from: String, to: String) throws {
            try run("UPDATE actions SET state=? WHERE id=? AND binding=? AND state=?", [to,binding.id,try encoded(binding),from])
            guard sqlite3_changes(handle) == 1 else { throw Issue.conflict }
        }
        func run(_ sql: String, _ values: [String] = []) throws {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw Issue.unavailable }
            defer { sqlite3_finalize(stmt) }
            for (index, value) in values.enumerated() {
                guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw Issue.unavailable }
            }
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return
            case SQLITE_CONSTRAINT: throw Issue.conflict
            default: throw Issue.unavailable
            }
        }
        func queryUnknown() throws -> [Binding] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT binding FROM actions WHERE state='unknown' ORDER BY rowid DESC LIMIT 100", -1, &stmt, nil) == SQLITE_OK else { throw Issue.unavailable }
            defer { sqlite3_finalize(stmt) }
            var output: [Binding] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { return output }
                guard code == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0), let data = Data(base64Encoded: String(cString: text)) else { throw Issue.unavailable }
                output.append(try JSONDecoder().decode(Binding.self, from: data))
            }
        }
    }
}
