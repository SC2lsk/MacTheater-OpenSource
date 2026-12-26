// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: Store.swift · 责任: 本地 SQLite 连接、迁移及备份
import ContractKit
import Darwin
import Foundation
import SQLite3

/// 绑定参数或行内值。文本及二进制可包含零字节，NULL 不等于空串。
public enum SQLValue: Sendable, Equatable {
    case null
    case int(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

/// 单库单所有者；锁覆盖整个事务，行回调可在同一线程重入。
public final class SQLiteStore: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    private var owner: Int32 = -1
    private var operations = 0
    private var closing = false
    private var transactionDepth = 0
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// 打开本地文件并取得同路径进程所有权；目录缺失时创建，网络卷或占用抛错。
    public init(url: URL) throws {
        guard !Self.isNetworkVolume(url) else { throw Self.failure("拒绝非本地数据库路径", .badRequest) }
        let requested = url.standardizedFileURL.resolvingSymlinksInPath()
        do {
            try FileManager.default.createDirectory(
                at: requested.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch { throw Self.failure("无法创建数据库目录") }
        // 目标尚不存在时 Foundation 可能不解析 /var 或 /tmp；先规范化已存在的父目录。
        let file = requested.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(requested.lastPathComponent)
        // 不删除锁文件，否则等待者可能持有旧 inode，而新打开者锁住另一个 inode。
        owner = Darwin.open(file.path + ".owner", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard owner >= 0 else { throw Self.failure("无法打开数据库占用锁") }
        do {
            guard flock(owner, LOCK_EX | LOCK_NB) == 0 else { throw Self.failure("数据库已被占用", .dependencyUnavailable) }
            var st = stat()
            if lstat(file.path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
                    throw Self.failure("数据库不是独立普通文件", .badRequest)
                }
            } else if errno != ENOENT {
                throw Self.failure("无法验证数据库文件")
            }
            // 拒绝符号链接作为库文件；通过已规范化的父目录打开，避免系统 /var 别名干扰 SQLite。
            guard
                sqlite3_open_v2(
                    file.path, &db,
                    SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
                    == SQLITE_OK,
                let db
            else { throw Self.failure("无法打开数据库（\(sqlite3_extended_errcode(db))）") }
            guard sqlite3_busy_timeout(db, 5000) == SQLITE_OK else { throw Self.failure("无法设置繁忙等待时间") }
            var mode: String?
            try query("PRAGMA journal_mode=WAL") { mode = $0.text("journal_mode") }
            guard mode?.lowercased() == "wal" else { throw Self.failure("无法启用 WAL") }
            try execute("PRAGMA synchronous=NORMAL")
        } catch {
            release()
            throw error
        }
    }

    deinit { release() }

    private static func failure(_ message: String, _ code: MTErrorCode = .internalError) -> MTError {
        MTError(code: code, message: message)
    }

    private func access<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !closing, let db else { throw Self.failure("数据库已关闭") }
        operations += 1
        defer {
            operations -= 1
            if operations == 0 && closing { release() }
        }
        return try body(db)
    }

    private func prepared<T>(
        _ db: OpaquePointer, _ sql: String, _ params: [SQLValue],
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        guard !sql.utf8.contains(0) else { throw Self.failure("SQL 包含无效字符", .badRequest) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let valid = sql.withCString { start in
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v2(db, start, -1, &stmt, &tail)
            return rc == SQLITE_OK
                && tail.map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } == true
        }
        guard valid, let stmt, Int(sqlite3_bind_parameter_count(stmt)) == params.count else {
            throw Self.failure("无效的单条 SQL 或参数数量不匹配", .badRequest)
        }
        for (i, param) in params.enumerated() {
            let n = Int32(i + 1)
            let rc: Int32
            switch param {
            case .null: rc = sqlite3_bind_null(stmt, n)
            case .int(let v): rc = sqlite3_bind_int64(stmt, n, v)
            case .real(let v): rc = sqlite3_bind_double(stmt, n, v)
            case .text(let v):
                rc = v.withCString {
                    sqlite3_bind_text64(stmt, n, $0, UInt64(v.utf8.count), Self.transient, UInt8(SQLITE_UTF8))
                }
            case .blob(let v):
                rc =
                    v.isEmpty
                    ? sqlite3_bind_zeroblob(stmt, n, 0)
                    : v.withUnsafeBytes {
                        sqlite3_bind_blob64(stmt, n, $0.baseAddress, UInt64($0.count), Self.transient)
                    }
            }
            guard rc == SQLITE_OK else { throw Self.failure("SQL 参数绑定失败") }
        }
        return try body(stmt)
    }

    /// 绑定参数执行一条语句，线程安全；返回连接的 lastInsertRowID。失败抛 MTError。
    @discardableResult
    public func execute(_ sql: String, _ params: [SQLValue] = []) throws -> Int64 {
        try access { db in
            try prepared(db, sql, params) { stmt in
                var rc = sqlite3_step(stmt)
                while rc == SQLITE_ROW { rc = sqlite3_step(stmt) }
                guard rc == SQLITE_DONE else { throw Self.failure("数据库写入失败（\(rc)）") }
                return sqlite3_last_insert_rowid(db)
            }
        }
    }

    /// 逐行调用 row，最多复制当前行。回调抛错即停止；保留的 SQLRow 不持有连接或语句。
    public func query(_ sql: String, _ params: [SQLValue] = [], row: (inout SQLRow) throws -> Void) throws {
        try access { db in
            try prepared(db, sql, params) { stmt in
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { return }
                    guard rc == SQLITE_ROW else { throw Self.failure("数据库查询失败（\(rc)）") }
                    var result = SQLRow(statement: stmt)
                    try row(&result)
                }
            }
        }
    }

    private func run(_ db: OpaquePointer, _ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw Self.failure("数据库操作失败（\(rc)）") }
    }

    /// 串行执行事务，原样返回 body 的结果或错误；嵌套调用以保存点独立回滚。
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try access { db in
            let outer = transactionDepth == 0
            let save = "mt_store_\(transactionDepth)"
            try run(db, outer ? "BEGIN IMMEDIATE" : "SAVEPOINT \(save)")
            transactionDepth += 1
            defer { transactionDepth -= 1 }
            do {
                let result = try body()
                try run(db, outer ? "COMMIT" : "RELEASE \(save)")
                return result
            } catch {
                if outer { try run(db, "ROLLBACK") } else { try run(db, "ROLLBACK TO \(save); RELEASE \(save)") }
                throw error
            }
        }
    }

    /// 顺序执行尚未应用的迁移，每版脚本和 user_version 同事务；旧版本列表不会降级。
    public func migrate(_ migrations: [String]) throws {
        try access { db in
            var version: Int64 = 0
            try query("PRAGMA user_version") { version = $0.int("user_version") ?? 0 }
            guard version >= 0, migrations.count <= Int(Int32.max) else { throw Self.failure("数据库版本无效") }
            for (index, script) in migrations.enumerated() where Int64(index) >= version {
                try transaction {
                    guard !script.utf8.contains(0) else { throw Self.failure("迁移 SQL 无效", .badRequest) }
                    // 脚本只能更新当前库，不能绕过外层事务提前提交。
                    guard
                        sqlite3_set_authorizer(
                            db,
                            { _, op, _, _, _, _ in
                                switch op {
                                case SQLITE_TRANSACTION, SQLITE_SAVEPOINT, SQLITE_ATTACH, SQLITE_DETACH: SQLITE_DENY
                                default: SQLITE_OK
                                }
                            }, nil) == SQLITE_OK
                    else { throw Self.failure("无法保护迁移事务") }
                    defer { sqlite3_set_authorizer(db, nil, nil) }
                    try run(db, script)
                    try run(db, "PRAGMA user_version=\(index + 1)")
                }
            }
        }
    }

    /// 以 VACUUM INTO 生成一致的本地备份，目标必须尚不存在；失败不发布半成品。
    public func backup(to url: URL) throws {
        try access { _ in
            guard !Self.isNetworkVolume(url) else { throw Self.failure("备份必须位于本地卷", .badRequest) }
            let directory = url.deletingLastPathComponent()
            let temp = directory.appendingPathComponent(".mt-backup-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            try execute("VACUUM INTO ?", [.text(temp.path)])
            // 同目录原子发布，目标已存在时绝不覆盖，也没有双硬链接的可见时间窗。
            guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                throw Self.failure("无法发布备份或目标已存在")
            }
        }
    }

    /// 幂等关闭。先 checkpoint，再释放连接及进程所有权；回调内关闭延至当前操作退出。
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        closing = true
        if operations == 0 { release() }
    }

    private func release() {
        if let db {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close_v2(db)
            self.db = nil
        }
        if owner >= 0 {
            Darwin.close(owner)
            owner = -1
        }
    }

    /// 检查 URL、路径前缀和最近存在祖先的真实挂载信息；无法验证时按非本地处理。
    public static func isNetworkVolume(_ url: URL) -> Bool {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
            !url.path.utf8.contains(0), !url.path.hasPrefix("//")
        else { return true }
        var path = url.standardizedFileURL.resolvingSymlinksInPath()
        if path.pathComponents.starts(with: ["/", "Network"]) || path.pathComponents.starts(with: ["/", "net"]) {
            return true
        }
        var fs = statfs()
        while statfs(path.path, &fs) != 0 {
            guard errno == ENOENT, path.path != "/" else { return true }
            path = path.deletingLastPathComponent()
        }
        let type = withUnsafeBytes(of: &fs.f_fstypename) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return fs.f_flags & UInt32(MNT_LOCAL) == 0 || ["smbfs", "nfs", "webdav", "afpfs"].contains(type)
    }
}

/// 当前行按值快照；不存在、NULL 或非对应类型的列均返回 nil。
public struct SQLRow {
    private let values: [String: SQLValue]

    fileprivate init(statement: OpaquePointer) {
        var result = [String: SQLValue]()
        for i in 0..<sqlite3_column_count(statement) {
            guard let name = sqlite3_column_name(statement, i) else { continue }
            let key = String(cString: name)
            switch sqlite3_column_type(statement, i) {
            case SQLITE_INTEGER: result[key] = .int(sqlite3_column_int64(statement, i))
            case SQLITE_FLOAT: result[key] = .real(sqlite3_column_double(statement, i))
            case SQLITE_TEXT:
                let bytes = sqlite3_column_text(statement, i)
                result[key] = .text(
                    String(
                        decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, i))),
                        as: UTF8.self))
            case SQLITE_BLOB:
                let bytes = sqlite3_column_blob(statement, i)
                result[key] = .blob(
                    bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, i))) } ?? Data())
            default: result[key] = .null
            }
        }
        values = result
    }
    public func int(_ column: String) -> Int64? { if case .int(let x) = values[column] { x } else { nil } }
    public func text(_ column: String) -> String? { if case .text(let x) = values[column] { x } else { nil } }
    public func real(_ column: String) -> Double? { if case .real(let x) = values[column] { x } else { nil } }
    public func blob(_ column: String) -> Data? { if case .blob(let x) = values[column] { x } else { nil } }
}
