// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Journal.swift · 责任: 独立 journal.sqlite 事务日志 / pending 续做

import ContractKit
import Darwin
import Foundation
import SQLite3

/// journal 状态。
public enum MTStateJournalState: String, Codable, Sendable, Equatable {
    case pending
    case done
    case failed
    case conflict
}

/// 一条写入事务。
public struct MTStateJournalEntry: Codable, Sendable, Equatable {
    public let id: UUID
    public let change: MTStatePlannedChange
    public var state: MTStateJournalState
    public let createdAt: Date
    public var updatedAt: Date
    public var error: String?

    public init(
        id: UUID, change: MTStatePlannedChange, state: MTStateJournalState,
        createdAt: Date, updatedAt: Date, error: String?
    ) {
        self.id = id
        self.change = change
        self.state = state
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.error = error
    }
}

extension MTStatePaths {
    /// 独立事务日志；M14 独占。
    public var journalFile: URL { root.appendingPathComponent("journal.sqlite") }
    /// 跨进程写锁。
    public var journalLockFile: URL { root.appendingPathComponent(".journal.lock") }
    /// 整次 apply/resume 的跨进程执行锁。
    public var executionLockFile: URL { root.appendingPathComponent(".execution.lock") }
    /// 首切片临时 JSON 日志；检测到即拒绝，避免静默丢弃未完成事务。
    public var legacyJournalFile: URL { root.appendingPathComponent("journal.json") }
}

/// 独立 `journal.sqlite`。pending 在调用后端之前落盘；写后读回再标 done。
///
/// - Note: 不把缺失/损坏的库当空库；发现旧 `journal.json` 直接拒绝。
public final class MTStateJournal: @unchecked Sendable {
    public let fileURL: URL
    private let lockFile: URL
    private let executionLockFile: URL
    private var database: OpaquePointer?
    private static let staleInterval: TimeInterval = 24 * 60 * 60

    /// 打开或创建 journal。
    ///
    /// - Throws: `MT-14-008`：库损坏、旧 JSON 日志存在、schema 不兼容或不可写。
    public init(paths: MTStatePaths) throws {
        fileURL = paths.journalFile
        lockFile = paths.journalLockFile
        executionLockFile = paths.executionLockFile
        try paths.prepare()
        if FileManager.default.fileExists(atPath: paths.legacyJournalFile.path) {
            throw MTError(
                code: "MT-14-008", message: "发现未迁移的 journal.json，拒绝当作空库",
                retryable: false, detail: "请人工迁移或清除后再试")
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(fileURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开 journal"
            if let handle { sqlite3_close(handle) }
            throw MTError(
                code: "MT-14-008", message: "journal 不可用", retryable: false, detail: message)
        }
        database = handle
        sqlite3_busy_timeout(handle, 5_000)
        securePermissions()
        do {
            try withFileLock {
                guard sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK,
                      sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil) == SQLITE_OK else {
                    throw error("初始化 journal 失败")
                }
                try validateOrCreateSchema()
                try expireStaleLocked()
                securePermissions()
            }
        } catch {
            sqlite3_close(handle)
            database = nil
            throw error
        }
    }

    deinit { close() }

    /// 关闭数据库；幂等。
    public func close() {
        if let database {
            sqlite3_close(database)
            self.database = nil
        }
    }

    /// 获取整次执行锁（非阻塞）。后到进程立即得到明确冲突，不排队、不调长租约。
    ///
    /// - Throws: `MT-14-008`：另一个进程正在执行 apply/resume，或锁不可用。
    public func acquireExecutionLock() throws -> MTStateExecutionLock {
        let descriptor = open(executionLockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw error("无法打开执行锁") }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            Darwin.close(descriptor)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw MTError(
                    code: "MT-14-008", message: "状态写入已被其他进程占用", retryable: true,
                    detail: "contended")
            }
            throw error("执行锁失败")
        }
        return MTStateExecutionLock(descriptor: descriptor)
    }

    /// 持有整段执行锁后清除所有行级 claim：死进程的旧 claim 立即失效，无需等租约。
    public func clearClaims() throws {
        try withFileLock {
            let statement = try prepare("DELETE FROM claims;")
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw error("清理 claim 失败") }
            securePermissions()
        }
    }

    /// 写前登记 pending，返回事务 id。
    public func begin(_ change: MTStatePlannedChange, at date: Date = Date()) throws -> UUID {
        try withFileLock {
            let id = UUID()
            let statement = try prepare(
                "INSERT INTO journal (id, change, state, created_at, updated_at, error) VALUES (?, ?, ?, ?, ?, NULL);")
            defer { sqlite3_finalize(statement) }
            bind(id.uuidString, statement, 1)
            bind(try encode(change), statement, 2)
            bind(MTStateJournalState.pending.rawValue, statement, 3)
            bind(MTISO8601.string(from: date), statement, 4)
            bind(MTISO8601.string(from: date), statement, 5)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw error("写入 journal pending 失败") }
            securePermissions()
            return id
        }
    }

    /// 完成后标记 done/failed/conflict。
    public func finish(_ id: UUID, state: MTStateJournalState, error message: String?) throws {
        try withFileLock {
            let statement = try prepare(
                "UPDATE journal SET state = ?, updated_at = ?, error = ? WHERE id = ?;")
            defer { sqlite3_finalize(statement) }
            bind(state.rawValue, statement, 1)
            bind(MTISO8601.string(from: Date()), statement, 2)
            if let message { bind(message, statement, 3) } else { sqlite3_bind_null(statement, 3) }
            bind(id.uuidString, statement, 4)
            guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(database) > 0 else {
                throw error("journal 事务不存在或更新失败")
            }
            try releaseLocked(id)
            securePermissions()
        }
    }

    private func releaseLocked(_ id: UUID) throws {
        let statement = try prepare("DELETE FROM claims WHERE id = ?;")
        defer { sqlite3_finalize(statement) }
        bind(id.uuidString, statement, 1)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error("release 失败") }
    }

    /// 原子认领一条 pending；竞争失败返回 false。租约 30s，崩溃后可被接管。
    public func claim(_ id: UUID, owner: String, at date: Date = Date()) throws -> Bool {
        try withFileLock {
            let cutoff = date.addingTimeInterval(-30)
            do {
                let delete = try prepare("DELETE FROM claims WHERE claimed_at < ?;")
                defer { sqlite3_finalize(delete) }
                sqlite3_bind_double(delete, 1, cutoff.timeIntervalSince1970)
                guard sqlite3_step(delete) == SQLITE_DONE else { throw error("清理过期 claim 失败") }
            }
            let statement = try prepare("INSERT OR IGNORE INTO claims (id, owner, claimed_at) VALUES (?, ?, ?);")
            defer { sqlite3_finalize(statement) }
            bind(id.uuidString, statement, 1)
            bind(owner, statement, 2)
            sqlite3_bind_double(statement, 3, date.timeIntervalSince1970)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw error("claim 写入失败") }
            return sqlite3_changes(database) == 1
        }
    }

    /// 释放 claim；done/failed/conflict 后调用。
    public func release(_ id: UUID) throws {
        try withFileLock {
            let statement = try prepare("DELETE FROM claims WHERE id = ?;")
            defer { sqlite3_finalize(statement) }
            bind(id.uuidString, statement, 1)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw error("release 失败") }
        }
    }

    /// 所有 pending 项；超过 24 小时的先转 failed。
    ///
    /// - Throws: `MT-14-008`：库不可读、行损坏或 step 未以 SQLITE_DONE 结束。
    public func pending() throws -> [MTStateJournalEntry] {
        try withFileLock {
            try expireStaleLocked()
            return try query("SELECT id, change, state, created_at, updated_at, error FROM journal WHERE state = 'pending' ORDER BY created_at, id;")
        }
    }

    /// 全部记录，供审计。
    public func all() throws -> [MTStateJournalEntry] {
        try query("SELECT id, change, state, created_at, updated_at, error FROM journal ORDER BY created_at, id;")
    }

    private func validateOrCreateSchema() throws {
        guard sqlite3_exec(
            database,
            """
            CREATE TABLE IF NOT EXISTS journal (
                id TEXT PRIMARY KEY,
                change TEXT NOT NULL,
                state TEXT NOT NULL,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                error TEXT
            );
            CREATE TABLE IF NOT EXISTS claims (
                id TEXT PRIMARY KEY,
                owner TEXT NOT NULL,
                claimed_at REAL NOT NULL
            );
            """, nil, nil, nil) == SQLITE_OK
        else { throw error("创建 journal schema 失败") }
        // 旧库若缺列，SELECT 会失败；绝不 DROP 重建。
        _ = try query("SELECT id, change, state, created_at, updated_at, error FROM journal LIMIT 0;")
        _ = try query("SELECT id, owner, claimed_at FROM claims LIMIT 0;")
    }

    private func expireStaleLocked() throws {
        let cutoff = Date().addingTimeInterval(-Self.staleInterval)
        let statement = try prepare(
            "UPDATE journal SET state = 'failed', updated_at = ?, error = ? WHERE state = 'pending' AND created_at < ?;")
        defer { sqlite3_finalize(statement) }
        bind(MTISO8601.string(from: Date()), statement, 1)
        bind("pending 超过 24 小时，转人工处理", statement, 2)
        bind(MTISO8601.string(from: cutoff), statement, 3)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error("journal 过期处理失败") }
    }

    private func query(_ sql: String) throws -> [MTStateJournalEntry] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        var rows: [MTStateJournalEntry] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw error("journal 查询未正常结束") }
            guard let idText = text(statement, 0), let id = UUID(uuidString: idText),
                  let changeText = text(statement, 1), let stateText = text(statement, 2),
                  let state = MTStateJournalState(rawValue: stateText),
                  let createdText = text(statement, 3), let created = MTISO8601.date(from: createdText),
                  let updatedText = text(statement, 4), let updated = MTISO8601.date(from: updatedText)
            else { throw error("journal 行损坏") }
            let change: MTStatePlannedChange
            do {
                change = try MTJSONCoding.decoder().decode(
                    MTStatePlannedChange.self, from: Data(changeText.utf8))
            } catch {
                throw self.error("journal 行损坏")
            }
            rows.append(
                MTStateJournalEntry(
                    id: id, change: change, state: state, createdAt: created, updatedAt: updated,
                    error: text(statement, 5)))
        }
        return rows
    }

    private func encode(_ change: MTStatePlannedChange) throws -> String {
        let encoder = MTJSONCoding.encoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(change), as: UTF8.self)
    }

    /// 显式 0600：SQLite 默认按 umask 创建 0644；数据库/WAL/SHM 都收紧。
    private func securePermissions() {
        let paths = [fileURL.path, fileURL.path + "-wal", fileURL.path + "-shm"]
        for path in paths where FileManager.default.fileExists(atPath: path) {
            _ = chmod(path, 0o600)
        }
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw error("无法打开 journal 锁") }
        defer { Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR { throw error("journal 跨进程锁失败") }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else { throw error("journal 已关闭") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw error("journal SQL 准备失败")
        }
        return statement
    }

    private func bind(_ value: String, _ statement: OpaquePointer, _ index: Int32) {
        _ = value.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private func error(_ message: String) -> MTError {
        let detail = database.map { String(cString: sqlite3_errmsg($0)) } ?? "journal 未打开"
        return MTError(code: "MT-14-008", message: message, retryable: false, detail: detail)
    }
}

/// 整次 apply/resume 的跨进程执行锁；deinit 释放。
public final class MTStateExecutionLock: @unchecked Sendable {
    private var descriptor: Int32?

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit { release() }

    public func release() {
        guard let descriptor else { return }
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        self.descriptor = nil
    }
}
