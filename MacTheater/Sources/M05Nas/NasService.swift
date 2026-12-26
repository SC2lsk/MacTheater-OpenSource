// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ContractKit
import CoreKit
import Foundation
import Network

/// 用户为目录选择的授权范围。`readWrite` 目前只写入授权记录：
/// 挂载仍为 MNT_RDONLY，写入路由继续拒绝，直到上传链路单独实现并验收。
public enum M05GrantMode: String, Sendable {
    case readOnly, readWrite
}

/// M05 服务装配。宿主负责回环监听、在退户/退出时等待 shutdown，及绑定本机保险库模块为 M05。
public actor NasService {
    private let mounts: MountManager
    private let browser = M05Browser()
    private let throughput: M05ThroughputProbe
    private let store: M05ShareStore?
    private let events = M05EventHub()
    private var shares: [String: M05ShareConfiguration]
    private var deleting = Set<String>()
    private var active = true
    private var monitor: NWPathMonitor?
    private var timer: Task<Void, Never>?
    private var eventPump: Task<Void, Never>?
    private var workspaceToken: NSObjectProtocol?

    public init(mounts: MountManager, database: URL) throws {
        try self.init(mounts: mounts, database: database, throughput: M05ThroughputProbe())
    }

    init(mounts: MountManager, database: URL, throughput: M05ThroughputProbe) throws {
        let store = try M05ShareStore(url: database)
        self.mounts = mounts; self.store = store; self.shares = try store.load()
        self.throughput = throughput
    }

    // Pipe session: no persisted mount profiles; only the owning UI may change its shares.
    init(uiMounts: MountManager) {
        mounts = uiMounts; store = nil; shares = [:]; throughput = M05ThroughputProbe()
        grantStore = M05GrantStore(directory: MTConfigPath.fileURL.deletingLastPathComponent())
    }

    func publishAuthenticated(_ cfg: M05ShareConfiguration) async throws {
        guard active, store == nil, shares.isEmpty, (await mounts.info(cfg)).connected, active else { throw M05Failure.conflict }
        shares[cfg.name] = cfg
        await restorePersistedGrants(cfg)
    }

    // Live grants are rebound to the current mount generation. The path/mode list is
    // persisted so switching shares or restarting the app does not drop earlier grants.
    private struct Grant: Sendable {
        let id: UUID, generation: UUID, parts: [Data], inode: ino_t, mode: M05GrantMode
        var names: [String] { parts.map { String(decoding:$0, as:UTF8.self) } }
    }
    private var grants = [Grant]()
    private var grantStore: M05GrantStore?
    private static let denied = MTError(code:.nasReadOnly, message:"目录尚未获得只读授权，或授权已撤销")

    /// Records the user's requested scope for a directory. `readWrite` is an authorization
    /// marker only: the SMB mount stays `MNT_RDONLY` and every write route is still rejected
    /// until an upload path is implemented and separately tested.
    func authorization(_ op: String, cfg: M05ShareConfiguration, components: [String]?, mode: M05GrantMode = .readOnly) async throws -> [[String]] {
        guard active, store == nil, shares[cfg.name] == cfg else {throw Self.denied}
        if op == "revoke" {
            guard let components, components.count<=128, components.allSatisfy(M05PathResolver.validComponent) else {throw M05Failure.invalid}
            let parts=components.map { Data($0.utf8) }
            // A user can always revoke while the share is offline; no I/O and no reauthentication.
            let removed=grants.filter{$0.parts==parts}; grants.removeAll{$0.parts==parts}; clearReadCaches()
            persistLiveGrants(cfg)
            if let last=removed.last {
                events.publish(MTEvent(topic:MTEventTopic.nasMount,payload:.object(["name":.string(cfg.name),"state":.string("disconnected"),"connected":.bool(false),"generation":.string(last.generation.uuidString)])))
            }
            return grants.map(\.names)
        }
        let lease = try await mounts.lease(cfg.name)
        guard shares[cfg.name] == cfg else { throw Self.denied }
        if grants.isEmpty || grants.contains(where: { $0.generation != lease.generation }) {
            await restorePersistedGrants(cfg)
        }
        if op == "grants" { guard components == nil else {throw M05Failure.invalid} }
        else {
            guard let components, components.count <= 128, components.allSatisfy(M05PathResolver.validComponent) else {throw M05Failure.invalid}
            let parts = components.map { Data($0.utf8) }
            if op == "grant" {
                let current = grants.map { M05GrantStore.Row(parts: $0.names, mode: $0.mode.rawValue) }
                let next = M05GrantStore.applying(parts: components, mode: mode, to: current)
                if next != current {
                    guard next.count <= 64 else { throw Self.denied }
                    if next.contains(where: { $0.parts == components }) && !current.contains(where: { $0.parts == components }) {
                        let inode = try await M05GrantDirectory.inode(lease,names:components)
                        guard await mounts.isCurrent(lease, for:cfg.name), shares[cfg.name] == cfg else {throw M05Failure.unmounted}
                        grants.removeAll { candidate in
                            let names = candidate.names
                            return names.starts(with: components) && names != components
                        }
                        grants.append(.init(id:UUID(), generation:lease.generation, parts:parts, inode:inode, mode:mode))
                    } else {
                        grants = grants.compactMap { grant in
                            guard let row = next.first(where: { $0.parts == grant.names }) else { return nil }
                            return .init(id: grant.id, generation: grant.generation, parts: grant.parts, inode: grant.inode,
                                         mode: M05GrantMode(rawValue: row.mode) ?? grant.mode)
                        }
                    }
                    persistLiveGrants(cfg)
                }
            } else {throw M05Failure.invalid}
        }
        return grants.map(\.names)
    }

    /// Modes aligned with the last `authorization` reply order, for display only.
    func grantModes() -> [String] { grants.map(\.mode.rawValue) }

    private static func directoryInode(_ lease: M05MountLease, _ names: [String]) async throws -> ino_t {
        try await M05ReaderIO.run(.metadata) { token in
            try M05PathResolver.withDirectory(lease, names, token) { try M05PathResolver.descriptorInfo($0.fd).st_ino }
        }
    }

    func withdrawUISource(_ name: String) {
        guard store == nil else { return }
        if let cfg = shares[name], !grants.isEmpty { persistLiveGrants(cfg) }
        grants.removeAll(); shares[name] = nil; clearReadCaches()
    }

    func clearPersistedGrants(host: String, user: String) {
        grantStore?.clear(host: host, user: user)
        grants.removeAll()
    }

    private func persistLiveGrants(_ cfg: M05ShareConfiguration) {
        grantStore?.save(host: cfg.host, user: cfg.user, share: cfg.share,
                         rows: grants.map { .init(parts: $0.names, mode: $0.mode.rawValue) })
    }

    private func restorePersistedGrants(_ cfg: M05ShareConfiguration) async {
        grants.removeAll()
        guard let grantStore else { return }
        let saved = grantStore.load(host: cfg.host, user: cfg.user, share: cfg.share)
        guard !saved.isEmpty, let lease = try? await mounts.lease(cfg.name), shares[cfg.name] == cfg else { return }
        var restored: [Grant] = []
        for row in saved {
            guard row.parts.count <= 128, row.parts.allSatisfy(M05PathResolver.validComponent),
                  let mode = M05GrantMode(rawValue: row.mode) else { continue }
            guard let inode = try? await M05GrantDirectory.inode(lease, names: row.parts) else { continue }
            restored.append(.init(id: UUID(), generation: lease.generation,
                                  parts: row.parts.map { Data($0.utf8) }, inode: inode, mode: mode))
        }
        grants = restored
    }

    /// 在可信本机宿主中注册；业务请求只接受 IPv4 回环 Host，不开放跨站访问。
    /// 不覆盖宿主的健康检查或事件流。
    public nonisolated func registerRoutes(on server: HTTPServer) {
        registerRoutes { method, path, _, handler in server.route(method, path, handler) }
    }

    /// Keep the route list in one place; an M00 host may opt into bounded business timeouts.
    nonisolated func registerRoutes(
        _ route: (_ method: HTTPMethod, _ path: String, _ handlerTimeout: Duration?, _ handler: @escaping HTTPHandler) -> Void
    ) {
        route(.get, "/v1/shares", nil) { [self] req in
            await Self.response { try Self.requireLocal(req); return try await self.list() }
        }
        route(.post, "/v1/shares", M05ServiceTimeout.mount) { [self] req in
            await Self.response {
                try Self.requireLocal(req, json: true)
                return try await self.configure(M05ShareConfiguration(body: req.body))
            }
        }
        route(.delete, "/v1/shares/{name}", M05ServiceTimeout.unmount) { [self] req in
            do {
                try Self.requireLocal(req)
                try await remove(req.param("name") ?? "")
                return .empty()
            } catch { return Self.errorResponse(error) }
        }
        route(.get, "/v1/browse", nil) { [self] req in await Self.response { try await self.browse(req) } }
        route(.get, "/v1/stat", nil) { [self] req in await Self.response { try await self.stat(req) } }
        route(.get, "/v1/throughput", M05ServiceTimeout.throughput) { [self] req in await Self.response { try await self.sample(req) } }
        for path in ["upload", "move", "mkdir", "rename", "delete"] {
            route(.post, "/v1/\(path)", nil) { [self] req in
                do {
                    try Self.requireLocal(req, json: true)
                    try await rejectWrite(req, operation: path)
                    return .empty()
                }
                catch { return Self.errorResponse(error) }
            }
        }
    }

    /// 仅当宿主不提供自己的 SSE 多路复用时使用；否则让宿主在自己的回调调用 subscribe。
    public nonisolated func registerEvents(on server: HTTPServer) {
        server.stream { [self] writer in subscribe(writer) }
    }

    public nonisolated func subscribe(_ writer: SSEWriter) { events.add(writer) }

    /// 启动巡检、监听网络变化及系统卸载通知。在开始处理 HTTP 前调用一次。
    public func start() async {
        guard active, timer == nil else { return }
        let eventStream = await mounts.events()
        guard active, timer == nil else { return }
        eventPump = Task { [weak self] in
            for await event in eventStream { await self?.receive(event) }
        }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { await self?.inspect(retryImmediately: reachable) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "m05.network"))
        monitor = pathMonitor
        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: nil
        ) { [weak self] _ in Task { await self?.inspect() } }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
                await self?.inspect()
            }
        }
        for cfg in Array(shares.values) where active && shares[cfg.name] == cfg && !deleting.contains(cfg.name) {
            await mounts.prime(cfg)
        }
        if active { await inspect() }
    }

    /// 只卸载本实例拥有的挂载。失败向宿主报告；可再次调用重试。
    public func shutdown() async throws {
        active = false
        timer?.cancel(); timer = nil
        monitor?.cancel(); monitor = nil
        if let workspaceToken {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceToken)
            self.workspaceToken = nil
        }
        // Release cached descriptors first: a private mount unmounts cleanly only when
        // this process no longer holds cached read state on it.
        clearReadCaches()
        try await mounts.unmountAll()
        eventPump?.cancel(); eventPump = nil
        events.close()
    }

    /// 供 M14/宿主读取 D 类足迹；不包括系统或其他应用的 SMB 挂载。
    public func ownedMountPaths() async -> [String] { await mounts.ownedMountPaths() }

    public func healthCheck() async -> MTCheck {
        let configurations = Array(shares.values)
        for cfg in configurations where !(await mounts.info(cfg)).connected {
            return MTCheck(name: "nas.mounts", ok: false)
        }
        return MTCheck(name: "nas.mounts", ok: active)
    }

    /// 手动刷新能力；仅接受已配置、已连接的共享名称。
    public func refreshCapabilities(for name: String) async throws -> MTShareInfo {
        guard active, let cfg = shares[name], !deleting.contains(name) else { throw M05Failure.missing }
        let info = try await mounts.refreshCapabilities(for: name)
        guard active, shares[name] == cfg, !deleting.contains(name) else { throw M05Failure.unmounted }
        record(info)
        return info
    }

    private func inspect(retryImmediately: Bool = false) async {
        guard active else { return }
        await mounts.inspect(retryImmediately: retryImmediately)
    }

    public nonisolated func clearReadCaches() {
        browser.purge()
        throughput.purge()
    }

    private func receive(_ event: MTEvent) async {
        if event.topic == MTEventTopic.nasMount,
           case let .object(payload) = event.payload {
            if case .string("disconnected")? = payload["state"] {
                if case let .string(raw)? = payload["generation"], let generation = UUID(uuidString: raw) {
                    browser.purge(generation: generation)
                    throughput.purge(generation: generation)
                } else { clearReadCaches() }
            }
            if case .string("capabilitiesUpdated")? = payload["state"],
               case let .string(name)? = payload["name"], let cfg = shares[name] {
                let info = await mounts.info(cfg)
                if active, shares[name] == cfg, !deleting.contains(name) { record(info) }
                // Internal persistence notification. Don't compete with connection-state frames for the SSE slot.
                return
            }
        }
        events.publish(event)
    }

    private func record(_ info: MTShareInfo) {
        do { try store?.record(info) }
        catch { MTLog.error("nas.capabilities.persist.failed") }
    }

    private func list() async throws -> [MTShareInfo] {
        guard active else { throw M05Failure.unmounted }
        var result = [MTShareInfo]()
        for cfg in shares.values.sorted(by: { $0.name < $1.name }) {
            let info = await mounts.info(cfg)
            if shares[cfg.name] == cfg, !deleting.contains(cfg.name) {
                // A public status endpoint must not disclose a reusable mount-root path.
                result.append(store == nil ? MTShareInfo(name:info.name,host:info.host,share:info.share,mountPath:"",connected:info.connected,capabilities:info.capabilities) : info)
            }
        }
        return result
    }

    private func configure(_ cfg: M05ShareConfiguration) async throws -> MTShareInfo {
        guard let store else { throw M05Failure.disabled }
        guard active else { throw M05Failure.unmounted }
        guard !deleting.contains(cfg.name) else { throw M05Failure.conflict }
        if let previous = shares[cfg.name] {
            guard previous == cfg else { throw M05Failure.conflict }
        } else {
            guard !shares.keys.contains(where: { $0.caseInsensitiveCompare(cfg.name) == .orderedSame }) else {
                throw M05Failure.conflict
            }
            guard shares.count < 32 else { throw MTError(code: .rateLimited, message: "已达到共享数量上限") }
            try store.insert(cfg)
            shares[cfg.name] = cfg
        }
        let info = try await mounts.connect(cfg)
        guard active, shares[cfg.name] == cfg, !deleting.contains(cfg.name) else { throw M05Failure.unmounted }
        return info
    }

    private func remove(_ name: String) async throws {
        guard let store else { throw M05Failure.disabled }
        guard active else { throw M05Failure.unmounted }
        guard M05ShareConfiguration.validName(name) else { throw M05Failure.invalid }
        guard shares[name] != nil else { return }
        guard deleting.insert(name).inserted else { throw M05Failure.conflict }
        defer { deleting.remove(name) }
        try await mounts.disconnect(name)
        try store.delete(name)
        shares.removeValue(forKey: name)
    }

    private struct Target {
        let cfg: M05ShareConfiguration
        let components: [String]
    }

    private func target(path: String, named: String?) throws -> Target {
        guard active else { throw M05Failure.unmounted }
        guard path.utf8.count <= 4096 else { throw M05Failure.invalid }
        let candidates = shares.values.filter { !deleting.contains($0.name) }
        let eligible: [M05ShareConfiguration]
        if let named {
            guard M05ShareConfiguration.validName(named) else { throw M05Failure.invalid }
            guard let cfg = candidates.first(where: { $0.name == named }) else { throw M05Failure.missing }
            eligible = [cfg]
        } else { eligible = candidates }
        let components: [String]
        let matched: [M05ShareConfiguration]
        if path.lowercased().hasPrefix("smb://") {
            guard let uri = URLComponents(string: path), let host = uri.host, !host.isEmpty,
                  uri.user == nil, uri.password == nil, uri.port == nil, uri.fragment == nil, uri.query == nil else {
                throw M05Failure.invalid
            }
            let encoded = try Self.split(uri.percentEncodedPath)
            let parts = try encoded.map { segment -> String in
                guard let value = segment.removingPercentEncoding, M05ShareConfiguration.validComponent(value) else {
                    throw M05Failure.invalid
                }
                return value
            }
            guard let remoteShare = parts.first else { throw M05Failure.invalid }
            matched = eligible.filter { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.share.utf8.elementsEqual(remoteShare.utf8) }
            components = Array(parts.dropFirst())
        } else {
            components = try Self.split(path)
            matched = eligible
        }
        guard !matched.isEmpty else { throw M05Failure.missing }
        guard matched.count == 1, let cfg = matched.first else {
            throw MTError(code: .badRequest, message: "有多个匹配共享，请指定 share 参数")
        }
        return Target(cfg: cfg, components: components)
    }

    private static func split(_ absolute: String) throws -> [String] {
        let bytes = absolute.utf8
        guard bytes.first == 0x2F else { throw M05Failure.invalid }
        if absolute == "/" { return [] }
        guard bytes.count > 1, bytes.dropFirst().first != 0x2F else { throw M05Failure.invalid }
        let body = bytes.last == 0x2F ? bytes.dropFirst().dropLast() : bytes.dropFirst()
        let parts = body.split(separator: 0x2F, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        // URI 形式的组件还没有 percent-decode；后续会在解码后检查一次。
        guard !parts.isEmpty, parts.count <= 128, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw M05Failure.invalid
        }
        return parts
    }

    private func readTarget(_ req: HTTPRequest) async throws -> (Target, M05MountLease) {
        try Self.requireLocal(req)
        let target = try target(path: req.param("path") ?? "/", named: req.param("share"))
        guard target.components.allSatisfy(M05ShareConfiguration.validComponent) else { throw M05Failure.invalid }
        return (target, try await mounts.lease(target.cfg.name))
    }

    private func read<T: Sendable>(
        _ req: HTTPRequest, _ operation: (Target, M05MountLease) async throws -> T
    ) async throws -> T {
        let (target, initialLease) = try await readTarget(req)
        var lease = initialLease
        var admitted: UUID?
        if store == nil {
            let parts = target.components.map { Data($0.utf8) }
            guard let grant = grants.first(where:{ $0.generation == lease.generation && parts.starts(with:$0.parts) }),
                  try await Self.directoryInode(lease,grant.names) == grant.inode,
                  grants.contains(where:{ $0.id == grant.id }) else { throw Self.denied }
            lease.directoryGuard = (grant.parts.count,grant.inode); lease.authorizationGeneration = grant.id; admitted = grant.id
        }
        let result: T
        do { result = try await operation(target, lease) }
        catch {
            if (error as? MTError)?.knownCode == .nasNotMounted {
                Task { [weak self] in await self?.inspect() }
            }
            throw error
        }
        try Task.checkCancellation()
        guard await mounts.isCurrent(lease, for: target.cfg.name), active,
              shares[target.cfg.name] == target.cfg, !deleting.contains(target.cfg.name) else { throw M05Failure.unmounted }
        if let admitted, !grants.contains(where:{ $0.id == admitted }) {throw Self.denied}
        return result
    }

    private func browse(_ req: HTTPRequest) async throws -> [MTBrowseEntry] {
        guard let sort = M05BrowseSort(rawValue: req.param("sort") ?? "name"),
              let page = Int(req.param("page") ?? "1"), page > 0 else { throw M05Failure.invalid }
        return try await read(req) { t, lease in
            try await browser.browse(share: t.cfg, lease: lease, components: t.components, sort: sort, page: page)
        }
    }

    private func stat(_ req: HTTPRequest) async throws -> MTBrowseEntry {
        try await read(req) { t, lease in
            try await M05PathResolver.stat(share: t.cfg, lease: lease, components: t.components)
        }
    }

    private func sample(_ req: HTTPRequest) async throws -> M05ThroughputResult {
        guard let count = Int(req.param("sampleBytes") ?? String(M05ThroughputProbe.maximumSampleBytes)),
              (1...M05ThroughputProbe.maximumSampleBytes).contains(count) else {
            throw M05Failure.invalid
        }
        return try await read(req) { t, lease in
            if let g=lease.directoryGuard, t.components.count <= g.depth {throw Self.denied}
            return try await throughput.probe(share: t.cfg, lease: lease, components: t.components, sampleBytes: count)
        }
    }

    private func rejectWrite(_ req: HTTPRequest, operation: String) async throws {
        if store == nil { throw MTError(code:.nasReadOnly,message:"V1.0 的 NAS 全面只读，禁止写入") }
        guard let body = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] else { throw M05Failure.invalid }
        let keys: [String] = switch operation {
        case "upload": ["remotePath"]
        case "move", "rename": ["from", "to"]
        default: ["path"]
        }
        for key in keys {
            guard let path = body[key] as? String else { throw M05Failure.invalid }
            let t = try target(path: path, named: req.param("share"))
            guard t.components.allSatisfy(M05ShareConfiguration.validComponent) else { throw M05Failure.invalid }
            let info = await mounts.info(t.cfg)
            guard info.connected else { throw M05Failure.unmounted }
            if !info.capabilities.writableRoot {
                throw MTError(code: .nasReadOnly, message: "共享根为只读或未确认可写，禁止写入")
            }
        }
        throw M05Failure.disabled
    }

    /// Loopback is not an origin boundary (e.g. DNS rebinding and browser forms).
    private static func requireLocal(_ req: HTTPRequest, json: Bool = false) throws {
        let host = req.headers["host"] ?? ""
        let suffix = host.hasPrefix("127.0.0.1:") ? String(host.dropFirst("127.0.0.1:".count)) : ""
        guard host == "127.0.0.1" || (!suffix.isEmpty && suffix.utf8.allSatisfy { (48...57).contains($0) }
                                     && (UInt16(suffix) ?? 0) != 0) else { throw M05Failure.invalid }
        if let origin = req.headers["origin"], origin != "http://" + host { throw M05Failure.invalid }
        if json {
            let mediaType = req.headers["content-type"]?.split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard mediaType == "application/json" else { throw M05Failure.invalid }
        }
    }

    private static func response<T: Codable & Sendable>(_ operation: () async throws -> T) async -> HTTPResponse {
        do { return .json(try await operation()) }
        catch { return errorResponse(error) }
    }

    private static func errorResponse(_ error: any Error) -> HTTPResponse {
        guard let error = error as? MTError, let code = error.knownCode else {
            if error is CancellationError { return .json(MTError(code: .timeout, message: "请求已取消"), status: 408) }
            return .json(MTError(code: .internalError, message: "NAS 服务操作失败"), status: 500)
        }
        let status: Int = switch code {
        case .nasNotMounted, .dependencyUnavailable: 503
        case .nasCredentialInvalid, .nasReadOnly: 403
        case .notFound: 404
        case .badRequest: error.message == M05Failure.conflict.message ? 409 : 400
        case .timeout: 408
        case .rateLimited: 429
        case .internalError: 500
        default: 400
        }
        return .json(MTError(code: code, message: status == 500 ? "NAS 服务操作失败" : error.message), status: status)
    }
}

private final class M05EventHub: @unchecked Sendable {
    private final class WeakWriter {
        weak var value: AnyObject?
        init(_ value: SSEWriter) { self.value = value as AnyObject }
    }
    private let lock = NSLock()
    private var writers: [WeakWriter] = []
    private var closed = false

    func add(_ writer: SSEWriter) {
        let accepted = lock.withLock {
            guard !closed else { return false }
            writers.removeAll { $0.value == nil }
            guard writers.count < 120 else { return false }
            writers.append(WeakWriter(writer)); return true
        }
        if !accepted { writer.close() }
    }

    func publish(_ event: MTEvent) {
        let active = lock.withLock {
            writers.removeAll { $0.value == nil }
            return writers.compactMap { $0.value as? SSEWriter }
        }
        for writer in active { writer.send(event) }
    }

    func close() {
        let active = lock.withLock {
            closed = true
            let snapshot = writers.compactMap { $0.value as? SSEWriter }
            writers.removeAll()
            return snapshot
        }
        for writer in active { writer.close() }
    }
}
