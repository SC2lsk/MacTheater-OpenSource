// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: SnapshotStore.swift · 责任: 快照落盘 / 权限 / index.sqlite / 谱系查询

import ContractKit
import CoreKit
import CryptoKit
import Darwin
import Foundation
import SQLite3

/// 状态引擎的目录布局。所有目录在首次使用时以 0700 创建。
public struct MTStatePaths: Sendable, Equatable {
    /// 状态根目录，默认 `~/Library/Application Support/MacTheater/state`。
    public let root: URL

    /// 使用指定根目录，或环境变量 `MT_STATE_DIR`，或默认用户目录。
    public init(root: URL? = nil) {
        if let root {
            self.root = root
        } else if let path = ProcessInfo.processInfo.environment["MT_STATE_DIR"], path.hasPrefix("/") {
            self.root = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            self.root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/MacTheater/state", isDirectory: true)
        }
    }

    /// 快照目录。
    public var snapshots: URL { root.appendingPathComponent("snapshots", isDirectory: true) }
    /// 基线目录。
    public var baselineDirectory: URL { root.appendingPathComponent("baseline", isDirectory: true) }
    /// S0 文件。
    public var baselineFile: URL { baselineDirectory.appendingPathComponent("S0.json") }
    /// S0 文件级完整性记录（文件字节的 sha256）。
    public var baselineDigestFile: URL { baselineDirectory.appendingPathComponent("S0.json.sha256") }
    /// SQLite 索引。
    public var indexFile: URL { root.appendingPathComponent("index.sqlite") }
    /// 写锁文件。
    public var lockFile: URL { root.appendingPathComponent(".state.lock") }

    /// 创建并收紧目录权限。
    ///
    /// - Throws: 文件系统错误。
    /// - Note: 幂等；已存在目录也会被重置为 0700。
    public func prepare() throws {
        let manager = FileManager.default
        for directory in [root, snapshots, baselineDirectory] {
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }

    /// 生成快照文件名：`<seq>-<stage>-<ulid>.json`。
    public func snapshotFile(seq: Int, stage: String, id: String) -> URL {
        let safeStage = MTStatePaths.sanitizeStage(stage)
        let name = String(format: "%05d", seq) + "-" + safeStage + "-" + id + ".json"
        return snapshots.appendingPathComponent(name)
    }

    /// 把 stage 转成安全文件名片段；只保留字母数字与 `._-`。
    public static func sanitizeStage(_ stage: String) -> String {
        var out = ""
        for character in stage {
            if character.isLetter || character.isNumber || character == "." || character == "-"
                || character == "_" {
                out.append(character)
            } else {
                out.append("-")
            }
        }
        if out.isEmpty { out = "snapshot" }
        if out.count > 48 { out = String(out.prefix(48)) }
        return out
    }
}

/// 索引中的一行；不进入快照 digest。
public struct MTSnapshotIndexEntry: Codable, Sendable, Equatable {
    public let seq: Int
    public let id: String
    public let stage: String
    public let parent: String?
    public let digest: String
    public let createdAt: Date
    public let hostFingerprint: String
    public let note: String?
    public let path: String
    public let bytes: Int

    public init(
        seq: Int, id: String, stage: String, parent: String?, digest: String, createdAt: Date,
        hostFingerprint: String, note: String?, path: String, bytes: Int
    ) {
        self.seq = seq
        self.id = id
        self.stage = stage
        self.parent = parent
        self.digest = digest
        self.createdAt = createdAt
        self.hostFingerprint = hostFingerprint
        self.note = note
        self.path = path
        self.bytes = bytes
    }
}

/// `index.sqlite` 的薄封装。只由 M14 进程打开。
public final class SnapshotIndex: @unchecked Sendable {
    private var database: OpaquePointer?
    private let lock = NSLock()

    /// 打开或创建索引，并设置 WAL / busy_timeout。
    ///
    /// - Parameter url: 库文件路径；必须是本地卷。
    /// - Throws: `MT-14-008`：索引无法打开或迁移。
    public init(url: URL) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开 index.sqlite"
            if let handle { sqlite3_close(handle) }
            throw MTError(code: "MT-14-008", message: "快照索引不可用", retryable: false, detail: message)
        }
        database = handle
        sqlite3_busy_timeout(handle, 5_000)
        do {
            try execute("PRAGMA journal_mode=WAL;")
            try execute("PRAGMA synchronous=NORMAL;")
            try execute(
                """
                CREATE TABLE IF NOT EXISTS snapshots (
                    seq INTEGER PRIMARY KEY,
                    id TEXT NOT NULL UNIQUE,
                    stage TEXT NOT NULL,
                    parent TEXT,
                    digest TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    host_fp TEXT NOT NULL,
                    note TEXT,
                    path TEXT NOT NULL,
                    bytes INTEGER NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_snapshots_stage ON snapshots(stage, seq DESC);
                """)
        } catch {
            sqlite3_close(handle)
            database = nil
            throw error
        }
    }

    deinit { close() }

    /// 关闭数据库；幂等。
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let database {
            sqlite3_close(database)
            self.database = nil
        }
    }

    /// 下一个序号。
    public func nextSeq() throws -> Int {
        let statement = try prepare("SELECT COALESCE(MAX(seq), 0) + 1 FROM snapshots;")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw lastError("读取快照序号失败") }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// 插入或替换一行。
    public func insert(_ entry: MTSnapshotIndexEntry) throws {
        let sql =
            """
            INSERT OR REPLACE INTO snapshots
                (seq, id, stage, parent, digest, created_at, host_fp, note, path, bytes)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(entry.seq))
        bind(entry.id, to: statement, at: 2)
        bind(entry.stage, to: statement, at: 3)
        if let parent = entry.parent { bind(parent, to: statement, at: 4) } else { sqlite3_bind_null(statement, 4) }
        bind(entry.digest, to: statement, at: 5)
        bind(MTISO8601.string(from: entry.createdAt), to: statement, at: 6)
        bind(entry.hostFingerprint, to: statement, at: 7)
        if let note = entry.note { bind(note, to: statement, at: 8) } else { sqlite3_bind_null(statement, 8) }
        bind(entry.path, to: statement, at: 9)
        sqlite3_bind_int64(statement, 10, Int64(entry.bytes))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError("写入快照索引失败") }
    }

    /// 按序号倒序列出。
    public func all(limit: Int = 100) throws -> [MTSnapshotIndexEntry] {
        let statement = try prepare(
            """
            SELECT seq, id, stage, parent, digest, created_at, host_fp, note, path, bytes
            FROM snapshots ORDER BY seq DESC LIMIT ?;
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(max(1, limit)))
        var rows: [MTSnapshotIndexEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let row = decodeRow(statement) { rows.append(row) }
        }
        return rows
    }

    /// 删除某个 stage 的索引行；重拍 S0 时使用。
    public func deleteStage(_ stage: String) throws {
        let statement = try prepare("DELETE FROM snapshots WHERE stage = ?;")
        defer { sqlite3_finalize(statement) }
        bind(stage, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw lastError("删除 stage 索引失败") }
    }

    /// 按 id 查找。
    public func entry(id: String) throws -> MTSnapshotIndexEntry? {
        let statement = try prepare(
            """
            SELECT seq, id, stage, parent, digest, created_at, host_fp, note, path, bytes
            FROM snapshots WHERE id = ? LIMIT 1;
            """)
        defer { sqlite3_finalize(statement) }
        bind(id, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return decodeRow(statement)
    }

    /// 按 stage 查找最新一份。
    public func latest(stage: String) throws -> MTSnapshotIndexEntry? {
        let statement = try prepare(
            """
            SELECT seq, id, stage, parent, digest, created_at, host_fp, note, path, bytes
            FROM snapshots WHERE stage = ? ORDER BY seq DESC LIMIT 1;
            """)
        defer { sqlite3_finalize(statement) }
        bind(stage, to: statement, at: 1)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return decodeRow(statement)
    }

    /// 行数；用于判断是否需要从磁盘重建索引。
    public func count() throws -> Int {
        let statement = try prepare("SELECT COUNT(*) FROM snapshots;")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw lastError("读取索引行数失败") }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func decodeRow(_ statement: OpaquePointer) -> MTSnapshotIndexEntry? {
        guard let id = text(statement, 1), let stage = text(statement, 2), let digest = text(statement, 4),
            let created = text(statement, 5), let host = text(statement, 6), let path = text(statement, 8)
        else { return nil }
        guard let date = MTISO8601.date(from: created) else { return nil }
        return MTSnapshotIndexEntry(
            seq: Int(sqlite3_column_int64(statement, 0)),
            id: id,
            stage: stage,
            parent: text(statement, 3),
            digest: digest,
            createdAt: date,
            hostFingerprint: host,
            note: text(statement, 7),
            path: path,
            bytes: Int(sqlite3_column_int64(statement, 9)))
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private func bind(_ value: String, to statement: OpaquePointer, at index: Int32) {
        _ = value.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
    }

    private func execute(_ sql: String) throws {
        guard let database else {
            throw MTError(code: "MT-14-008", message: "快照索引已关闭", retryable: false)
        }
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let detail = errorMessage.map { String(cString: $0) } ?? "未知 SQLite 错误"
            sqlite3_free(errorMessage)
            throw MTError(code: "MT-14-008", message: "初始化快照索引失败", retryable: false, detail: detail)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        lock.lock()
        defer { lock.unlock() }
        guard let database else {
            throw MTError(code: "MT-14-008", message: "快照索引已关闭", retryable: false)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw lastError("准备 SQL 失败")
        }
        return statement
    }

    private func lastError(_ message: String) -> MTError {
        let detail = database.map { String(cString: sqlite3_errmsg($0)) } ?? "索引未打开"
        return MTError(code: "MT-14-008", message: message, retryable: false, detail: detail)
    }
}

/// 快照仓库：写盘、权限、索引、谱系查询。
public final class SnapshotStore: @unchecked Sendable {
    /// 目录布局。
    public let paths: MTStatePaths
    private let index: SnapshotIndex
    private let manager = FileManager.default

    /// 打开仓库并确保目录、索引存在；索引为空但磁盘有快照时自动重建。
    ///
    /// - Throws: `MT-14-008`：目录或索引不可用。
    public init(paths: MTStatePaths = MTStatePaths()) throws {
        self.paths = paths
        do {
            try paths.prepare()
        } catch {
            throw MTError(
                code: "MT-14-008", message: "状态目录不可写", retryable: false,
                detail: String(describing: error))
        }
        index = try SnapshotIndex(url: paths.indexFile)
        try rebuildIndexIfNeeded()
    }

    /// 关闭索引。
    public func close() { index.close() }

    /// 下一个快照序号。
    public func nextSeq() throws -> Int { try index.nextSeq() }

    /// 写入一份快照。
    ///
    /// 调用方必须先设置 `seq` 与 `id`。文件写后为 0444；目录为 0700。
    ///
    /// - Parameter snapshot: 已封装的快照（`digest` 必须已计算）。
    /// - Returns: 文件 URL。
    /// - Throws: `MT-14-008`：文件已存在、超过 512KB 或 I/O 失败。
    public func save(_ snapshot: MTStateSnapshot) throws -> URL {
        try withLock {
            guard snapshot.seq > 0, !snapshot.id.isEmpty else {
                throw MTError(code: "MT-14-008", message: "快照缺少 seq 或 id", retryable: false)
            }
            var finalized = snapshot
            finalized.fileDigest = try finalized.computedFileDigest()
            let data = try Self.encode(finalized)
            guard data.count <= 512 * 1024 else {
                throw MTError(
                    code: "MT-14-008", message: "快照超过 512KB，疑似塞入大对象", retryable: false,
                    detail: "bytes=\(data.count)")
            }
            let file = paths.snapshotFile(seq: snapshot.seq, stage: snapshot.stage, id: snapshot.id)
            guard !manager.fileExists(atPath: file.path) else {
                throw MTError(
                    code: "MT-14-008", message: "快照文件已存在", retryable: false,
                    detail: snapshot.id)
            }
            try data.write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
            let entry = MTSnapshotIndexEntry(
                seq: snapshot.seq, id: snapshot.id, stage: snapshot.stage, parent: snapshot.parent,
                digest: snapshot.digest, createdAt: snapshot.createdAt,
                hostFingerprint: snapshot.host.serialHash, note: snapshot.note,
                path: file.path, bytes: data.count)
            try index.insert(entry)
            return file
        }
    }

    /// 写入 S0 基线文件（0444）与完整性记录，并登记索引。
    ///
    /// - Throws: `MT-14-002`：S0 已存在（文件或索引）时拒绝替换；`MT-14-008`：存储不可用。
    /// - Note: 已存在的 S0 不允许原地覆盖；丢失基线时只能从已核验副本恢复。
    public func saveBaseline(_ snapshot: MTStateSnapshot) throws -> URL {
        try withLock {
            guard !baselineExists else {
                throw MTError(
                    code: "MT-14-002", message: "S0 已存在，拒绝替换", retryable: false,
                    detail: paths.baselineFile.path)
            }
            guard try index.latest(stage: "S0") == nil else {
                throw MTError(
                    code: "MT-14-002", message: "已有 S0 索引记录但文件缺失，拒绝重建",
                    retryable: false, detail: "请从已核验副本恢复")
            }
            var finalized = snapshot
            finalized.fileDigest = try finalized.computedFileDigest()
            let data = try Self.encode(finalized)
            guard data.count <= 512 * 1024 else {
                throw MTError(code: "MT-14-008", message: "S0 超过 512KB", retryable: false)
            }
            try data.write(to: paths.baselineFile, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o444], ofItemAtPath: paths.baselineFile.path)
            try writeBaselineSidecar(data)
            let entry = MTSnapshotIndexEntry(
                seq: snapshot.seq, id: snapshot.id, stage: snapshot.stage, parent: nil,
                digest: snapshot.digest, createdAt: snapshot.createdAt,
                hostFingerprint: snapshot.host.serialHash, note: snapshot.note,
                path: paths.baselineFile.path, bytes: data.count)
            try index.insert(entry)
            return paths.baselineFile
        }
    }

    /// 读取 S0，并校验语义 digest、文件级完整性记录与文件字节。
    ///
    /// - Throws: `MT-14-002`：S0 缺失、损坏或字节与记录不一致；`MT-14-008`：无法读写完整性记录。
    /// - Note: 旧版本 S0 没有完整性记录时，首次读取会在语义校验通过后补写 `S0.json.sha256`。
    public func loadBaseline() throws -> MTStateSnapshot {
        guard manager.fileExists(atPath: paths.baselineFile.path) else {
            throw MTError(
                code: "MT-14-002", message: "S0 基线不存在，拒绝执行", retryable: false,
                detail: paths.baselineFile.path)
        }
        let data: Data
        let snapshot: MTStateSnapshot
        do {
            data = try Data(contentsOf: paths.baselineFile)
            snapshot = try Self.decode(data)
            try snapshot.verify()
        } catch let error as MTError {
            if error.code == "MT-14-002" { throw error }
            throw MTError(
                code: "MT-14-002", message: "S0 基线损坏，拒绝使用", retryable: false,
                detail: error.message)
        } catch {
            throw MTError(
                code: "MT-14-002", message: "S0 基线无法解析，拒绝使用", retryable: false,
                detail: String(describing: error))
        }
        try verifyBaselineSidecar(data)
        return snapshot
    }

    private func verifyBaselineSidecar(_ data: Data) throws {
        let sidecar = paths.baselineDigestFile
        guard manager.fileExists(atPath: sidecar.path) else {
            throw MTError(
                code: "MT-14-002", message: "S0 缺少完整性记录，请先运行 baseline seal",
                retryable: false, detail: "S0.json.sha256")
        }
        guard let text = try? String(contentsOf: sidecar, encoding: .utf8) else {
            throw MTError(
                code: "MT-14-008", message: "S0 完整性记录不可读", retryable: false,
                detail: "S0.json.sha256")
        }
        let expected = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard expected == fileSHA256(data) else {
            throw MTError(
                code: "MT-14-002", message: "S0 文件字节与完整性记录不一致",
                retryable: false, detail: "expected=\(expected) actual=\(fileSHA256(data))")
        }
    }

    /// 为旧版 S0 建立文件级完整性记录；已有记录时只校验、不覆盖。
    ///
    /// - Returns: 完整性记录文件 URL。
    /// - Throws: `MT-14-002`：S0 缺失/损坏或已有记录不一致；`MT-14-008`：无法写入。
    public func sealBaselineSidecar() throws -> URL {
        try withLock {
            guard baselineExists else {
                throw MTError(
                    code: "MT-14-002", message: "S0 基线不存在，无法建立完整性记录",
                    retryable: false, detail: paths.baselineFile.path)
            }
            let data = try Data(contentsOf: paths.baselineFile)
            let snapshot = try Self.decode(data)
            try snapshot.verify()
            if manager.fileExists(atPath: paths.baselineDigestFile.path) {
                try verifyBaselineSidecar(data)
                return paths.baselineDigestFile
            }
            do {
                try writeBaselineSidecar(data)
            } catch {
                throw MTError(
                    code: "MT-14-008", message: "无法写入 S0 完整性记录", retryable: false,
                    detail: String(describing: error))
            }
            MTLog.warn("state.baseline.sealed", ["record": "S0.json.sha256"])
            return paths.baselineDigestFile
        }
    }

    private func writeBaselineSidecar(_ data: Data) throws {
        let text = fileSHA256(data) + "\n"
        try Data(text.utf8).write(to: paths.baselineDigestFile, options: .atomic)
        try manager.setAttributes(
            [.posixPermissions: 0o444], ofItemAtPath: paths.baselineDigestFile.path)
    }

    private func fileSHA256(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return "sha256:" + hash.map { String(format: "%02x", $0) }.joined()
    }

    /// 判断 S0 是否存在。
    public var baselineExists: Bool { manager.fileExists(atPath: paths.baselineFile.path) }

    /// 列出快照（倒序）。
    public func list(limit: Int = 100) throws -> [MTSnapshotIndexEntry] {
        try index.all(limit: limit)
    }

    /// 按 id 精确加载并校验。
    ///
    /// - Parameter id: 完整快照 id；不接受前缀/子串。
    /// - Returns: 解码且 `snapshot.id == id` 的快照。
    /// - Throws: `MT-14-002`：不存在、文件损坏、索引 id 与文件 id 不一致。
    /// - Note: 索引精确查询失败后可按文件名回退，但回退也必须校验解码后的真实 id。
    public func load(id: String) throws -> MTStateSnapshot {
        guard !id.isEmpty else {
            throw MTError(code: "MT-14-002", message: "快照 id 为空", retryable: false)
        }
        if let entry = try index.entry(id: id) {
            let snapshot = try loadFile(entry.path)
            guard snapshot.id == id else {
                throw MTError(
                    code: "MT-14-002", message: "索引 id 与快照文件 id 不一致",
                    retryable: false, detail: "index=\(id) file=\(snapshot.id)")
            }
            return snapshot
        }
        // 索引损坏或手工拷入时，按文件名回退查找；只接受真实 id 完全相等的文件。
        let names = (try? manager.contentsOfDirectory(atPath: paths.snapshots.path)) ?? []
        for name in names where name.contains(id) && name.hasSuffix(".json") {
            let path = paths.snapshots.appendingPathComponent(name).path
            guard let snapshot = try? loadFile(path) else { continue }
            if snapshot.id == id { return snapshot }
        }
        throw MTError(code: "MT-14-002", message: "快照不存在", retryable: false, detail: id)
    }

    /// 按 stage 加载最新一份。
    public func load(stage: String) throws -> MTStateSnapshot {
        guard let entry = try index.latest(stage: stage) else {
            throw MTError(code: "MT-14-002", message: "该 stage 没有快照", retryable: false, detail: stage)
        }
        return try loadFile(entry.path)
    }

    /// 最新一份快照。
    public func loadLatest() throws -> MTStateSnapshot {
        guard let entry = try index.all(limit: 1).first else {
            throw MTError(code: "MT-14-002", message: "还没有任何快照", retryable: false)
        }
        return try loadFile(entry.path)
    }

    /// 查找某个 id 是否存在。
    public func contains(id: String) throws -> Bool {
        try index.entry(id: id) != nil
    }

    private func loadFile(_ path: String) throws -> MTStateSnapshot {
        guard manager.fileExists(atPath: path) else {
            throw MTError(code: "MT-14-002", message: "快照文件缺失", retryable: false, detail: path)
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let snapshot = try Self.decode(data)
            try snapshot.verify()
            return snapshot
        } catch let error as MTError {
            throw MTError(
                code: "MT-14-002", message: "快照损坏", retryable: false, detail: error.message)
        } catch {
            throw MTError(
                code: "MT-14-002", message: "快照无法解析", retryable: false, detail: String(describing: error))
        }
    }

    private func rebuildIndexIfNeeded() throws {
        let existing = try index.count()
        guard existing == 0 else { return }
        var rebuilt = 0
        let names = (try? manager.contentsOfDirectory(atPath: paths.snapshots.path)) ?? []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = paths.snapshots.appendingPathComponent(name)
            guard let snapshot = try? loadSnapshotForRebuild(url) else { continue }
            let entry = MTSnapshotIndexEntry(
                seq: snapshot.seq, id: snapshot.id, stage: snapshot.stage, parent: snapshot.parent,
                digest: snapshot.digest, createdAt: snapshot.createdAt,
                hostFingerprint: snapshot.host.serialHash, note: snapshot.note,
                path: url.path, bytes: (try? Data(contentsOf: url).count) ?? 0)
            try index.insert(entry)
            rebuilt += 1
        }
        if manager.fileExists(atPath: paths.baselineFile.path),
            let snapshot = try? loadSnapshotForRebuild(paths.baselineFile)
        {
            let entry = MTSnapshotIndexEntry(
                seq: snapshot.seq, id: snapshot.id, stage: snapshot.stage, parent: nil,
                digest: snapshot.digest, createdAt: snapshot.createdAt,
                hostFingerprint: snapshot.host.serialHash, note: snapshot.note,
                path: paths.baselineFile.path, bytes: (try? Data(contentsOf: paths.baselineFile).count) ?? 0)
            try index.insert(entry)
            rebuilt += 1
        }
        if rebuilt > 0 {
            MTLog.warn("state.index.rebuilt", ["count": String(rebuilt)])
        }
    }

    private func loadSnapshotForRebuild(_ url: URL) throws -> MTStateSnapshot {
        let data = try Data(contentsOf: url)
        let snapshot = try Self.decode(data)
        try snapshot.verify()
        return snapshot
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let descriptor = open(paths.lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw MTError(code: "MT-14-008", message: "无法锁定状态目录", retryable: false)
        }
        defer { Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            if errno != EINTR {
                throw MTError(code: "MT-14-008", message: "快照写锁失败", retryable: false)
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// 编码快照；字段排序、日期 ISO-8601、不转义斜杠。
    public static func encode(_ snapshot: MTStateSnapshot) throws -> Data {
        let encoder = MTJSONCoding.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(snapshot)
    }

    /// 解码快照；未知字段被忽略。
    public static func decode(_ data: Data) throws -> MTStateSnapshot {
        try MTJSONCoding.decoder().decode(MTStateSnapshot.self, from: data)
    }
}
