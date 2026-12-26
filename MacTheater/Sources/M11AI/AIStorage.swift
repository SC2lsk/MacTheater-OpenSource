// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import SQLite3
import Darwin

protocol AISecrets: Sendable {
    func read(_ account: String) throws -> String
    func write(_ key: String?, account: String) throws
}

/// API keys live in one 0600 file under the app support directory. Reading them must not
/// call the keychain: a new ad-hoc signature would otherwise ask for a password the user
/// was never shown.
private final class FileSecrets: AISecrets, @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private static let fileName = "keys.json"
    private static let maxBytes = 256 * 1024

    init(directory: URL) { self.directory = directory.standardizedFileURL }

    func read(_ account: String) throws -> String {
        lock.lock(); defer { lock.unlock() }
        guard let value = try load()[account], !value.isEmpty else { throw AIError.configuration }
        return value
    }

    func write(_ key: String?, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        var map = try load()
        if let key { map[account] = key } else { map.removeValue(forKey: account) }
        try save(map)
    }

    private func load() throws -> [String: String] {
        var dirInfo = stat()
        if lstat(directory.path, &dirInfo) != 0 {
            if errno == ENOENT { return [:] }
            throw AIError.configuration
        }
        guard dirInfo.st_mode & S_IFMT == S_IFDIR, dirInfo.st_uid == getuid(),
              dirInfo.st_mode & 0o022 == 0 else { throw AIError.configuration }
        let file = directory.appendingPathComponent(Self.fileName)
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return [:] }
            throw AIError.configuration
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o077 == 0, info.st_size <= Self.maxBytes else { throw AIError.configuration }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AIError.configuration }
        defer { close(fd) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= Self.maxBytes {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0 { throw AIError.configuration }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= Self.maxBytes else { throw AIError.configuration }
        if data.isEmpty { return [:] }
        guard let blob = try? JSONDecoder().decode(Blob.self, from: data) else { throw AIError.configuration }
        return blob.keys
    }

    private func save(_ keys: [String: String]) throws {
        let file = try preparedFile(create: true)
        if keys.isEmpty {
            if unlink(file.path) != 0 && errno != ENOENT { throw AIError.configuration }
            return
        }
        let data = try JSONEncoder().encode(Blob(keys: keys))
        guard data.count <= Self.maxBytes else { throw AIError.configuration }
        let temporary = directory.appendingPathComponent(".keys-\(UUID().uuidString)")
        let fd = open(temporary.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600)
        guard fd >= 0 else { throw AIError.configuration }
        var committed = false
        var closed = false
        defer { if !committed { if !closed { close(fd) }; unlink(temporary.path) } }
        let written = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var sent = 0
            while sent < raw.count {
                let count = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if count <= 0 { return -1 }
                sent += count
            }
            return sent
        }
        guard written == data.count, fsync(fd) == 0, close(fd) == 0 else { throw AIError.configuration }
        closed = true
        if rename(temporary.path, file.path) != 0 { throw AIError.configuration }
        committed = true
    }

    private func preparedFile(create: Bool) throws -> URL {
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0 else { throw AIError.configuration }
        return directory.appendingPathComponent(Self.fileName)
    }

    private struct Blob: Codable { var keys: [String: String] }
}

public struct AIVault: Sendable {
    private let store: any AISecrets
    public init(directory: URL) { store = FileSecrets(directory: directory) }
    init(store: any AISecrets) { self.store = store }
    /// Keys are bound to the exact configured URL (`endpoint.url`), never to the
    /// protocol-resolved request URL (`endpoint.requestURL`). Resolution happens only when
    /// building the request, so keys saved for a shorthand API root keep working.
    private func account(_ endpoint: AIEndpoint) -> String {
        let prefix = endpoint.kind == .openAI ? "" : endpoint.kind.rawValue + ":"
        return Data(SHA256.hash(data: Data((prefix + endpoint.url.absoluteString).utf8))).base64EncodedString()
    }
    public func save(_ key: String, for endpoint: AIEndpoint) throws {
        guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIError.configuration }
        try store.write(key, account: account(endpoint))
    }
    public func key(for endpoint: AIEndpoint) throws -> String { try store.read(account(endpoint)) }
    public func remove(for endpoint: AIEndpoint) throws { try store.write(nil, account: account(endpoint)) }
}

/// No arbitrary strings at the write boundary. Each event is independently atomic;
/// this diagnostic history is not the authoritative remote execution journal.
public actor AIAudit {
    public enum Event: String, Codable, Sendable, CaseIterable { case requested, intent, verified, failed, cancelled, finished, denied }
    public struct Row: Codable, Sendable, Identifiable {
        public let id, device, session, request: UUID
        public let date: Date
        public let tool: String?
        public let event: Event
    }
    private let directory: URL
    private static let table = "CREATE TABLE mt_ai_audit_v1 (id TEXT PRIMARY KEY,device TEXT NOT NULL,session TEXT NOT NULL,request TEXT NOT NULL,stamp REAL NOT NULL,tool TEXT,event TEXT NOT NULL)"
    private static let retention: TimeInterval = 30 * 86400
    public init(directory: URL) {
        let path = directory.standardizedFileURL
        // macOS exposes its system temporary root via /var -> /private/var.
        self.directory = path.path.hasPrefix("/var/") ? URL(fileURLWithPath: "/private" + path.path, isDirectory: true) : path
    }

    /// Only files we create with O_EXCL are initialised. Existing DBs must carry
    /// both our application ID and exact schema. JSON files are never mutated.
    private func withStore<T>(create: Bool, _ body: (OpaquePointer) throws -> T) throws -> T? {
        let file = directory.appendingPathComponent("mt-ai-audit-v1.sqlite")
        var fresh = false
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard directory.isFileURL, let actual = realpath(directory.path, nil) else { throw AIError.unavailable }
        defer { free(actual) }
        guard String(cString: actual) == directory.path else { throw AIError.unavailable }
        var root = stat()
        guard lstat(directory.path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR, root.st_uid == getuid(), root.st_mode & 0o022 == 0 else { throw AIError.unavailable }
        if create {
            let fd = open(file.path, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
            if fd >= 0 { close(fd); fresh = true }
            else if errno != EEXIST { throw AIError.unavailable }
        }
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if !create && errno == ENOENT { return nil }
            throw AIError.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw AIError.unavailable }
        var handle: OpaquePointer?
        let flags = (create ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(file.path, &handle, flags, nil) == SQLITE_OK, let db = handle else { throw AIError.unavailable }
        sqlite3_busy_timeout(db, 500)
        try Self.exec(db, "PRAGMA trusted_schema=OFF")
        if create { try Self.exec(db, "BEGIN IMMEDIATE") }
        defer { if sqlite3_get_autocommit(db) == 0 { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        if fresh {
            try Self.exec(db, "PRAGMA application_id=1297367345; PRAGMA user_version=1; \(Self.table); CREATE INDEX mt_ai_time ON mt_ai_audit_v1(stamp)")
        }
        let check = try Self.prepare(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='mt_ai_audit_v1' AND NOT EXISTS(SELECT 1 FROM sqlite_master WHERE type='trigger') AND (SELECT application_id FROM pragma_application_id)=1297367345 AND (SELECT user_version FROM pragma_user_version)=1")
        defer { sqlite3_finalize(check) }
        guard sqlite3_step(check) == SQLITE_ROW, let schema = sqlite3_column_text(check, 0), String(cString: schema) == Self.table else { throw AIError.unavailable }
        sqlite3_reset(check)
        let result = try body(db)
        if create { try Self.exec(db, "COMMIT") }
        return result
    }
    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw AIError.unavailable }
    }
    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw AIError.unavailable }
        return stmt
    }
    private static func bind(_ stmt: OpaquePointer, _ values: [String?]) throws {
        for (i, value) in values.enumerated() {
            let index = Int32(i+1)
            let code = value.map { sqlite3_bind_text(stmt, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) } ?? sqlite3_bind_null(stmt, index)
            guard code == SQLITE_OK else { throw AIError.unavailable }
        }
    }
    public func record(_ key: TurnKey, tool: CinemaTool? = nil, event: Event) throws {
        try record(key, tool: tool, event: event, now: Date())
    }
    func record(_ key: TurnKey, tool: CinemaTool?, event: Event, now: Date) throws {
        _ = try withStore(create: true) { db in
            let insert = try Self.prepare(db, "INSERT INTO mt_ai_audit_v1 (id,device,session,request,tool,event,stamp) VALUES(?,?,?,?,?,?,?)")
            defer { sqlite3_finalize(insert) }
            try Self.bind(insert, [UUID().uuidString, key.device.uuidString, key.session.uuidString, key.request.uuidString, tool?.rawValue, event.rawValue])
            guard sqlite3_bind_double(insert, 7, now.timeIntervalSinceReferenceDate) == SQLITE_OK, sqlite3_step(insert) == SQLITE_DONE else { throw AIError.unavailable }
            let expire = try Self.prepare(db, "DELETE FROM mt_ai_audit_v1 WHERE stamp < ?")
            defer { sqlite3_finalize(expire) }
            guard sqlite3_bind_double(expire, 1, now.timeIntervalSinceReferenceDate - Self.retention) == SQLITE_OK, sqlite3_step(expire) == SQLITE_DONE else { throw AIError.unavailable }
        }
    }
    public func recent() throws -> [Row] {
        try query(session: nil, tool: nil, event: nil)
    }
    public func query(session: UUID?, tool: CinemaTool?, event: Event?) throws -> [Row] {
        try query(session: session, tool: tool, event: event, now: Date())
    }
    func query(session: UUID?, tool: CinemaTool?, event: Event?, now: Date) throws -> [Row] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let cutoff = now.addingTimeInterval(-Self.retention)
        var rows = try withStore(create: false) { db -> [Row] in
            let stmt = try Self.prepare(db, "SELECT id,device,session,request,stamp,tool,event FROM mt_ai_audit_v1 WHERE (?1 IS NULL OR session=?1) AND (?2 IS NULL OR tool=?2) AND (?3 IS NULL OR event=?3) AND stamp>=?4 ORDER BY stamp DESC,rowid DESC LIMIT 100")
            defer { sqlite3_finalize(stmt) }
            try Self.bind(stmt, [session?.uuidString, tool?.rawValue, event?.rawValue])
            guard sqlite3_bind_double(stmt, 4, cutoff.timeIntervalSinceReferenceDate) == SQLITE_OK else { throw AIError.unavailable }
            func field(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
            var result: [Row] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { return result }
                guard code == SQLITE_ROW, let id = UUID(uuidString: field(0) ?? ""), let device = UUID(uuidString: field(1) ?? ""),
                      let sessionID = UUID(uuidString: field(2) ?? ""), let request = UUID(uuidString: field(3) ?? ""),
                      let kind = Event(rawValue: field(6) ?? "") else { throw AIError.unavailable }
                let name = field(5).flatMap(CinemaTool.init(rawValue:))?.rawValue
                result.append(Row(id: id, device: device, session: sessionID, request: request,
                                  date: Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 4)), tool: name, event: kind))
            }
        } ?? []
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1, info.st_size <= 2048,
                  let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 2049), data.count <= 2048,
                  let row = try? JSONDecoder().decode(Row.self, from: data), row.id == id, row.date >= cutoff,
                  row.tool == nil || CinemaTool(rawValue: row.tool ?? "") != nil,
                  session == nil || row.session == session, tool == nil || row.tool == tool?.rawValue,
                  event == nil || row.event == event else { continue }
            rows.append(row)
        }
        return Array(rows.sorted { $0.date > $1.date }.prefix(100))
    }
}
