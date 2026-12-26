// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ContractKit
import CoreKit
import M14Ops
import M13Shell

extension CinemaModuleManagement {
    private nonisolated static func nasRoute(_ action: String, share: String, uri: String, page: Int? = nil) throws -> String {
        var route = URLComponents(); route.path = "/" + action
        route.queryItems = [URLQueryItem(name: "share", value: share), URLQueryItem(name: "path", value: uri)]
        if let page { route.queryItems?.append(URLQueryItem(name: "page", value: String(page))) }
        // RFC 3986 permits '+' in query values; the transport can interpret it as a space.
        guard let encoded = route.string else { throw MTError(code: .badRequest, message: "NAS 查询路径无效") }
        return encoded.replacingOccurrences(of: "+", with: "%2B")
    }
    private static func checkLive(home: CinemaNASHome, root: (uri: String, share: String, endpoint: MTServiceEndpoint)) async throws {
        guard let live = try? await home.moduleRoots(), live.contains(where: {
            $0.endpoint == root.endpoint && $0.uri.utf8.elementsEqual(root.uri.utf8) && $0.share.utf8.elementsEqual(root.share.utf8)
        }) else { throw MTError(code: .nasNotMounted, message: "NAS 离线或目录授权已改变，请重新扫描") }
        try Task.checkCancellation()
    }
    func scanNASModules(home: CinemaNASHome) async throws -> [MTManagementRow] {
        let roots: [(uri: String, share: String, endpoint: MTServiceEndpoint)]
        do { roots = try await home.moduleRoots() }
        catch { throw MTError(code: .nasNotMounted, message: "NAS 离线或授权已失效，未扫描；请检查连接后刷新") }
        guard !roots.isEmpty else { return [] }
        let records = try await library.list()
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        var rows = [MTManagementRow]()
        for root in roots {
            let client = MTServiceClient(endpoint: root.endpoint, timeout: 3, maxRetries: 0)
            let source = MTNASModuleSource(root: root.uri, stat: { uri in
                try await client.get(Self.nasRoute("stat", share: root.share, uri: uri), as: MTBrowseEntry.self)
            }, browse: { uri, page in
                try await client.get(Self.nasRoute("browse", share: root.share, uri: uri, page: page), as: [MTBrowseEntry].self)
            })
            do {
                let left = ContinuousClock.now.duration(to: deadline).components
                let seconds = Double(left.seconds) + Double(left.attoseconds) / 1e18
                let candidates = try await withTimeout(seconds) { try await source.scan() }
                let pending = candidates.filter { item in !records.contains(where: { $0.sha256 == item.sha256 }) }
                rows.append(.init("nas-root:" + root.uri, "NAS 已授权目录 · 待预览 \(pending.count)", detail: root.uri) { [weak self] in try await self?.refresh() })
                for item in pending where query.isEmpty || item.name.localizedCaseInsensitiveContains(query) {
                    let update = records.contains { $0.source == "NAS · " + item.name }
                    rows.append(.init("nas-pkg:" + item.uri, (update ? "NAS 可能更新：" : "NAS 待导入：") + item.name,
                                      detail: item.uri) { [weak self] in
                        guard let self else { return }
                        try await Self.checkLive(home: home, root: root)
                        let snapshot = try await withTimeout(20) { try await source.snapshot(item) }
                        let manifest = try await library.inspect(snapshot)
                        try await preview(manifestPreview: manifest, source: item.uri, sha256: item.sha256) { [library] approval, updating in
                            try await Self.checkLive(home: home, root: root)
                            let current = try await withTimeout(20) { try await source.snapshot(item) }
                            try await Self.checkLive(home: home, root: root)
                            try await source.validate(item)
                            if updating { _ = try await library.update(current, approval: approval) }
                            else { _ = try await library.install(current, approval: approval) }
                        }
                    })
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                let reason = (error as? MTError)?.message ?? error.localizedDescription
                rows.append(.init("nas-root:" + root.uri, "NAS 扫描未完成（离线、超时或来源不可用）",
                                  detail: root.uri + "\n" + reason) { [weak self] in try await self?.refresh() })
            }
        }
        return rows
    }
}
