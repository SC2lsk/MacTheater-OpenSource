// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: FilePageFactory.swift · 责任: 显式文件页会话的视图、播放器及回环服务装配
import AppKit
import ContractKit
import CoreKit
import Darwin
import Foundation
import M06Library
import M07Player
import M13Shell

@MainActor enum FilePageFactory {
    /// 每次显式进入返回独立页面；构造时不建立订阅、不读取目录、不创建第二个窗口。
    static func make(rootURI: String, shareName: String, nas: MTServiceEndpoint = .nas,
                     library: MTServiceEndpoint = .library) throws -> MTFilePage {
        let http = MTServiceClient(endpoint: nas, maxRetries: 0)
        let source = FilePageNas(rootURI: rootURI, shareName: shareName, client: http)
        let store = PlaybackLibraryClient(http: MTServiceClient(endpoint: library))
        let cinema = try CinemaAppAudio.make(nasClient: http)
        let player = cinema.player
        return MTFilePage(rootURI: rootURI, shareName: shareName, videoView: cinema.surface, player: player,
                          browse: { try await source.entries(in: $0) },
                          resolve: { try await store.resolve(uri: $0, sizeBytes: $1, mtime: $2) },
                          save: { try await store.save($0) },
                          pauseAndCapture: { await player.pauseAndCapture() },
                          stopAndCapture: { await player.stopAndCapture() },
                          subscribe: { try await NasEventFeed.subscribe(port: nas.port) },
                          confirm: { try await source.connectedNames() },
                          forward: { await player.receiveNasEvent($0) },
                          loadImage: { path in try await Self.loadImageData(path: path, nas: nas) })
    }

    /// 图片字节读取：每次调用新建定位器（不缓存本机路径）；大小上限取模块公开常量。
    /// 只从已授权的描述符按上限分块读取，不跨撤销返回旧图像。
    private nonisolated static func loadImageData(path: String, nas: MTServiceEndpoint) async throws -> Data {
        let locator = M06DefaultContentLocator(client: MTServiceClient(endpoint: nas, maxRetries: 0))
        let file = try await locator.openNasFile(for: path)
        let limit = ImageReaderConfig.defaultMaxSourceBytes
        guard file.size <= limit else { throw ImageReaderError.tooLarge(bytes: Int(clamping: file.size)) }
        return try await file.data(limit: limit)
    }
}

/// 按挂载配置名限定查询，并核对远端共享身份。保留 M05 给出的 URI（不做文件系统路径拼接）。
struct FilePageNas: Sendable {
    let rootURI: String
    let shareName: String
    let client: MTServiceClient

    struct Address {
        let host: String
        // 保持远端文件名的 UTF-8 字节语义，包括规范等价但字节不同的名字。
        let parts: [Data]
        init?(_ uri: String) {
            guard uri.utf8.count <= 4096, let u = URLComponents(string: uri, encodingInvalidCharacters: false),
                  u.scheme?.lowercased() == "smb", let host = u.host, Self.validHost(host),
                  u.user == nil, u.password == nil, u.port == nil, u.query == nil, u.fragment == nil,
                  u.percentEncodedPath.hasPrefix("/") else { return nil }
            var path = u.percentEncodedPath.dropFirst()
            if path.last == "/" { path = path.dropLast() }
            let raw = path.split(separator: "/", omittingEmptySubsequences: false)
            guard (1...128).contains(raw.count) else { return nil }
            var parts = [Data]()
            for component in raw {
                guard let s = component.removingPercentEncoding, (1...255).contains(s.utf8.count),
                      s != ".", s != "..", s.rangeOfCharacter(from: .controlCharacters) == nil,
                      !s.utf8.contains(47), !s.utf8.contains(92) else { return nil }
                parts.append(Data(s.utf8))
            }
            self.host = host.lowercased(); self.parts = parts
        }
        // 同 M05 的 host 约束：DNS（可带尾点）或带方括号的 IPv6；不允许编码的分隔符混入。
        private static func validHost(_ host: String) -> Bool {
            if host.hasPrefix("["), host.hasSuffix("]") {
                var address = in6_addr()
                return !host.utf8.contains(0) && String(host.dropFirst().dropLast()).withCString {
                    inet_pton(AF_INET6, $0, &address) == 1
                }
            }
            let text = host.hasSuffix(".") ? host.dropLast() : host[...]
            let labels = text.split(separator: ".", omittingEmptySubsequences: false)
            return !labels.isEmpty && host.utf8.count <= 253 && labels.allSatisfy { label in
                (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                    label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }
        }
        func contains(_ child: Address) -> Bool { host == child.host && child.parts.starts(with: parts) }
    }

    private static var invalid: MTError { MTError(code: .badRequest, message: "文件页收到无效的来源或目录数据") }
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    func connectedNames() async throws -> Set<String> {
        guard !shareName.isEmpty, let root = Address(rootURI) else { throw Self.invalid }
        let shares = try await client.get("/shares", as: [MTShareInfo].self)
        // 不能把同名但改指向别处的配置、或同一远端共享的多个别名当作可信来源。
        let matches = shares.filter { $0.host.lowercased() == root.host && Data($0.share.utf8) == root.parts.first }
        guard matches.count == 1, let share = matches.first, share.connected,
              share.name == shareName, shares.filter({ $0.name == shareName }).count == 1 else { return [] }
        return [shareName]
    }

    func entries(in directory: String) async throws -> [MTBrowseEntry] {
        try await CinemaNotificationSuppression.withSystemPrompt {
            try await self.entriesWhilePromptVisible(in: directory)
        }
    }

    private func entriesWhilePromptVisible(in directory: String) async throws -> [MTBrowseEntry] {
        guard !shareName.isEmpty, let root = Address(rootURI), let dir = Address(directory), root.contains(dir),
              let uri = directory.addingPercentEncoding(withAllowedCharacters: Self.unreserved),
              let share = shareName.addingPercentEncoding(withAllowedCharacters: Self.unreserved) else { throw Self.invalid }
        // M05 固定每页 200 项；整页继续（包括精确整页后的空尾页）。
        let pageSize = 200
        var rows = [MTBrowseEntry](), seen = Set<Data>(), page = 1
        while true {
            try Task.checkCancellation()
            let batch = try await client.get("/browse?path=\(uri)&share=\(share)&sort=name&page=\(page)", as: [MTBrowseEntry].self)
            try Task.checkCancellation()
            // 超过 50,000 项直接返回失败，不展示不完整列表；至多再查一次空尾页。
            guard page <= 250 || batch.isEmpty else {
                throw MTError(code: .badRequest, message: "单个目录超过文件页的读取上限，请选择更小的目录")
            }
            guard batch.count <= pageSize else { throw Self.invalid }
            let previous = rows.count
            for row in batch {
                guard let child = Address(row.path), dir.contains(child), child.parts.count == dir.parts.count + 1,
                      child.parts.last == Data(row.name.utf8) else { throw Self.invalid }
                // 浏览结果的挂载路径随重连失效；不要把它跨页缓存或送给播放器。
                guard seen.insert(Data(row.path.utf8)).inserted else { continue }
                rows.append(.init(name: row.name, path: row.path, localPath: "", sizeBytes: row.sizeBytes,
                                  mtime: row.mtime, isDir: row.isDir, readable: row.readable, writable: row.writable))
            }
            if batch.count < pageSize { return rows }
            guard previous < rows.count else { throw Self.invalid } // 服务端若重复了同一整页，停止而不是无限轮询。
            page += 1
        }
    }
}
