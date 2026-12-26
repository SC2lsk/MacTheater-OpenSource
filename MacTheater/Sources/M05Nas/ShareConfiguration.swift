// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import CoreKit
import Darwin
import Foundation

/// 非秘密配置。密码由服务进程按 secretRef 从本机保险库读取。
public struct M05ShareConfiguration: Codable, Sendable, Equatable {
    public let name: String
    public let host: String
    public let share: String
    public let user: String
    public let secretRef: String

    public init(name: String, host: String, share: String, user: String, secretRef: String) {
        self.name = name; self.host = host; self.share = share; self.user = user; self.secretRef = secretRef
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.host == rhs.host && lhs.secretRef == rhs.secretRef
            && lhs.share.utf8.elementsEqual(rhs.share.utf8) && lhs.user.utf8.elementsEqual(rhs.user.utf8)
    }

    init(body: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: String],
              Set(object.keys) == ["name", "host", "share", "user", "secretRef"],
              let name = object["name"], let host = object["host"], let share = object["share"],
              let user = object["user"], let secretRef = object["secretRef"] else { throw M05Failure.invalid }
        self.init(name: name, host: host, share: share, user: user, secretRef: secretRef)
        try validate()
    }

    func validate() throws {
        let parts = secretRef.split(separator: ".", omittingEmptySubsequences: false)
        guard Self.validName(name), Self.validHost(host), Self.validComponent(share),
              Self.validText(user), user.utf8.count <= 255,
              secretRef.utf8.count <= 255, parts.count >= 2, parts.first == "m05",
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(Self.identifier) }) else {
            throw M05Failure.invalid
        }
    }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64 && value.utf8.allSatisfy(identifier)
    }

    static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.count <= 255
            && !value.utf8.contains(where: { $0 == 0x2F || $0 == 0x5C }) && validText(value)
    }

    private static func validText(_ value: String) -> Bool {
        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func identifier(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    static func validHost(_ host: String) -> Bool {
        if host.hasPrefix("["), host.hasSuffix("]") {
            var address = in6_addr()
            return String(host.dropFirst().dropLast()).withCString { inet_pton(AF_INET6, $0, &address) == 1 }
                && !host.utf8.contains(0)
        }
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        let labels = (host.hasSuffix(".") ? host.dropLast() : host[...]).split(separator: ".", omittingEmptySubsequences: false)
        return !labels.isEmpty && labels.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                && $0.utf8.allSatisfy { identifier($0) && $0 != 95 }
        }
    }
}

enum M05Failure {
    static let invalid = MTError(code: .badRequest, message: "共享配置、路径或查询参数无效")
    static let unmounted = MTError(code: .nasNotMounted, message: "共享未挂载或挂载已变化，请重试")
    static let credentials = MTError(code: .nasCredentialInvalid, message: "本机凭据缺失或无效")
    static let missing = MTError(code: .notFound, message: "共享或文件不存在")
    static let conflict = MTError(code: .badRequest, message: "共享名称已被占用或正在变更")
    static let disabled = MTError(code: .badRequest, message: "T10 只提供 NAS 读路径，未启用写操作")
}

/// 持久化共享配置，绝不保存密码或将历史 mount_path 当作挂载所有权。
struct M05ShareStore {
    private let db: SQLiteStore

    init(url: URL) throws {
        db = try SQLiteStore(url: url)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS shares (
                name TEXT PRIMARY KEY, host TEXT NOT NULL, share TEXT NOT NULL, user TEXT NOT NULL,
                secret_ref TEXT NOT NULL, mount_path TEXT, enabled INTEGER NOT NULL DEFAULT 1,
                last_ok_at TEXT, capabilities TEXT
            )
            """)
    }

    func load() throws -> [String: M05ShareConfiguration] {
        var result: [String: M05ShareConfiguration] = [:]
        try db.query("SELECT name,host,share,user,secret_ref FROM shares WHERE enabled=1") { row in
            guard let name = row.text("name"), let host = row.text("host"), let share = row.text("share"),
                  let user = row.text("user"), let ref = row.text("secret_ref") else { throw M05Failure.invalid }
            let cfg = M05ShareConfiguration(name: name, host: host, share: share, user: user, secretRef: ref)
            try cfg.validate()
            result[name] = cfg
        }
        return result
    }

    func insert(_ cfg: M05ShareConfiguration) throws {
        try db.execute("INSERT INTO shares(name,host,share,user,secret_ref) VALUES (?,?,?,?,?)",
                       [.text(cfg.name), .text(cfg.host), .text(cfg.share), .text(cfg.user), .text(cfg.secretRef)])
    }

    func record(_ info: MTShareInfo) throws {
        guard info.connected else { return }
        let capabilities = String(decoding: try MTJSONCoding.encoder().encode(info.capabilities), as: UTF8.self)
        // Historical path is diagnostic only; lease resolution never reads it back.
        try db.execute("UPDATE shares SET capabilities=?, last_ok_at=?, mount_path=? WHERE name=?",
                       [.text(capabilities), .text(MTISO8601.string(from: Date())), .text(info.mountPath), .text(info.name)])
    }

    func delete(_ name: String) throws {
        try db.execute("DELETE FROM shares WHERE name=?", [.text(name)])
    }
}
