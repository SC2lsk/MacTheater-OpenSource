// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 文件: PlaybackLibraryClient.swift · 责任: M06 的媒体身份与位置读写
import ContractKit
import CoreKit
import Foundation

/// M06 回环客户端；不保存本机挂载路径，不在客户端执行 98% 规则。
public struct PlaybackLibraryClient: Sendable {
    private let http: MTServiceClient

    /// 创建播放所需的媒体库客户端；不发请求、不抛错。
    public init(http: MTServiceClient = .init(endpoint: .library)) { self.http = http }

    /// 用选片列表中的规范 URI 与元数据取得媒体条目（含稳定 ID 和续播位置）。
    /// - Throws: M06 或传输层错误。
    public func resolve(uri: String, sizeBytes: Int64, mtime: Date) async throws -> MTMediaItem {
        try await http.post("/items/resolve", Resolve(uri: uri, sizeBytes: sizeBytes, mtime: mtime),
                            as: MTMediaItem.self)
    }

    /// 按媒体 ID 读回媒体条目和保存位置；无本机路径缓存。
    /// - Throws: 媒体 ID 无效、M06 或传输层错误。
    public func item(id: String) async throws -> MTMediaItem {
        try await http.get(Self.path(for: id), as: MTMediaItem.self)
    }

    /// 写入不可变快照中的媒体 ID 与位置；成功才返回，不承诺客户端回读结果。
    /// - Throws: 媒体 ID 无效、M06 或传输层错误。
    public func save(_ snapshot: MTPlaybackSnapshot) async throws {
        let path = try Self.path(for: snapshot.itemId) + "/position"
        try await http.put(path, Position(positionMs: snapshot.positionMs,
                                          durationMs: snapshot.durationMs > 0 ? snapshot.durationMs : nil))
    }

    private static func path(for id: String) throws -> String {
        guard !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw MTError(code: .badRequest, message: Strings.invalidMediaID) }
        return "/items/\(id)"
    }

    private struct Resolve: Encodable, Sendable { let uri: String; let sizeBytes: Int64; let mtime: Date }
    private struct Position: Encodable, Sendable { let positionMs: Int64; let durationMs: Int64? }
}
