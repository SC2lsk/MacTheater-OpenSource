// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Durable NAS directory grants for one host/account. Paths only; never passwords.
struct M05GrantStore: Sendable {
    struct Row: Codable, Equatable, Sendable {
        var parts: [String]
        var mode: String
    }

    private struct Account: Codable, Equatable {
        var host: String
        var user: String
        var shares: [String: [Row]]
    }

    private struct FileBody: Codable, Equatable {
        var schema: Int
        var accounts: [Account]
    }

    let fileURL: URL

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("nas-grants.json")
    }

    func load(host: String, user: String, share: String) -> [Row] {
        accounts()[key(host, user)]?.shares[share] ?? []
    }

    func save(host: String, user: String, share: String, rows: [Row]) {
        var all = accounts()
        var account = all[key(host, user)] ?? Account(host: host, user: user, shares: [:])
        if rows.isEmpty { account.shares[share] = nil }
        else { account.shares[share] = rows }
        if account.shares.isEmpty { all[key(host, user)] = nil }
        else { all[key(host, user)] = account }
        write(all)
    }

    func clear(host: String, user: String) {
        var all = accounts()
        all[key(host, user)] = nil
        write(all)
    }

    /// Adding a grant keeps unrelated previous grants. A wider path replaces the
    /// narrower paths it covers. An already-covered path stays, and an exact
    /// re-grant can upgrade read-only to read-write.
    static func applying(parts: [String], mode: M05GrantMode, to rows: [Row]) -> [Row] {
        if let index = rows.firstIndex(where: { parts.starts(with: $0.parts) }) {
            var next = rows
            if parts == rows[index].parts, mode == .readWrite {
                next[index].mode = M05GrantMode.readWrite.rawValue
            }
            return next
        }
        var next = rows.filter { !$0.parts.starts(with: parts) }
        next.append(Row(parts: parts, mode: mode.rawValue))
        return next
    }

    private func key(_ host: String, _ user: String) -> String { host + "\0" + user }

    private func accounts() -> [String: Account] {
        guard let data = try? Data(contentsOf: fileURL),
              let body = try? JSONDecoder().decode(FileBody.self, from: data),
              body.schema == 1 else { return [:] }
        var result: [String: Account] = [:]
        for account in body.accounts {
            result[key(account.host, account.user)] = account
        }
        return result
    }

    private func write(_ accounts: [String: Account]) {
        let body = FileBody(schema: 1, accounts: accounts.values.sorted { $0.host == $1.host ? $0.user < $1.user : $0.host < $1.host })
        if body.accounts.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(body) else { return }
        try? data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
