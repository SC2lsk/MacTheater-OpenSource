// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 文件: DirectNasSourceResolver.swift · 责任: 隔离 M05 回环与单次只读来源
import ContractKit
import CoreKit
import Foundation

struct NasMediaURI: Sendable, Equatable {
    let host: String
    let path: [[UInt8]]

    init?(_ raw: String) {
        guard raw.utf8.count <= 4096, let uri = URLComponents(string: raw),
              uri.scheme?.lowercased() == "smb", let host = uri.host, !host.isEmpty,
              uri.user == nil, uri.password == nil, uri.port == nil,
              uri.query == nil, uri.fragment == nil, uri.percentEncodedPath.first == "/" else { return nil }
        let segments = uri.percentEncodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard (2...128).contains(segments.count) else { return nil }
        var bytes: [[UInt8]] = []
        for segment in segments {
            guard let value = segment.removingPercentEncoding, !value.isEmpty, value != ".", value != "..",
                  !value.utf8.contains(where: { $0 < 32 || $0 == 127 || $0 == 47 || $0 == 92 }) else { return nil }
            bytes.append(Array(value.utf8))
        }
        self.host = host.lowercased()
        self.path = bytes
    }
}

struct DirectNasSourceResolver: Sendable {
    let client: MTServiceClient

    // URI 包含远端共享名，SSE 使用本地配置名；两者不可互换。
    func mountName(for uri: NasMediaURI) async throws -> String {
        let shares = try await client.get("/shares", as: [MTShareInfo].self)
        let matches = shares.filter { $0.host.lowercased() == uri.host && Array($0.share.utf8) == uri.path.first }
        guard matches.count == 1, let share = matches.first, !share.name.isEmpty else {
            throw MTError(code: matches.isEmpty ? .notFound : .badRequest, message: Strings.nasShareUnavailable)
        }
        return share.name
    }

    func file(for uri: String, identity: NasMediaURI, mountName: String) async throws -> ReadOnlyMediaFile {
        var query = URLComponents()
        query.path = "/stat"
        query.percentEncodedQuery = "path=\(Self.escape(uri))&share=\(Self.escape(mountName))"
        guard let target = query.string else { throw Self.invalidSource }
        return try await ReadOnlyMediaFile.open {
            let entry = try await client.get(target, as: MTBrowseEntry.self)
            guard NasMediaURI(entry.path) == identity else { throw Self.invalidSource }
            return entry
        }
    }

    static var invalidSource: MTError { MTError(code: .badRequest, message: Strings.nasInvalidSource) }

    private static func escape(_ raw: String) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        return raw.utf8.map { byte in
            unreserved.contains(byte) ? String(UnicodeScalar(byte)) : String(format: "%%%02X", Int(byte))
        }.joined()
    }
}
