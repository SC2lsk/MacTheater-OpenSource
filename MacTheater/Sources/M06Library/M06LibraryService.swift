// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M06 · 文件: M06LibraryService.swift · 责任: 媒体身份、续播位置与目录偏好服务

import ContractKit
import CoreKit
import Foundation

/// M06 媒体库最小集服务：按 URI 取或建条目、读写续播位置、按目录保存音轨/字幕偏好。
///
/// 条目 ID 只在入库时分配，之后搬迁/改名/内容更新都不变；所有数据只写入本服务独占的本地 SQLite。
/// - Note: 不扫描目录、不列表、不刮削、不播放；HTTP 请求经本 actor 串行访问存储。
public actor M06LibraryService {
    private let store: M06LibraryStore
    private let content: M06ContentLocating
    private let sampler: M06FingerprintSampling
    private let events = M06EventHub()
    private var pending: [String: Task<MTMediaItem, any Error>] = [:]
    private var active = true

    /// 打开独占数据库并创建服务。
    ///
    /// - Parameters:
    ///   - database: 本模块独占的本地 SQLite 文件路径；网络卷或被占用时抛错。
    ///   - content: URI → 本机可读文件的只读定位器（正式装配经 M05，测试用替身）。
    ///   - sampler: 头尾 16 KB 指纹采样器，默认读真实文件。
    /// - Throws: 数据库打开/迁移失败时透传 `MTError`。
    /// - Note: 线程安全由 actor 与 CoreKit.SQLiteStore 共同保证。
    public init(database: URL, content: M06ContentLocating,
                sampler: M06FingerprintSampling = M06FileSampler()) throws {
        store = try M06LibraryStore(url: database)
        self.content = content
        self.sampler = sampler
    }

    /// 在宿主 HTTPServer 注册 M06 路由。
    ///
    /// - Parameter server: 宿主已创建、尚未 start 的服务端。
    /// - Returns: 无
    /// - Throws: 无
    /// - Note: 不覆盖宿主的 `/v1/health` 与 SSE 提供方；重复注册由宿主报错。
    public nonisolated func registerRoutes(on server: HTTPServer) {
        server.route(.post, "/v1/items/resolve") { [self] request in
            await Self.respond {
                try Self.requireLocal(request, json: true)
                let body = try request.decode(M06ResolveRequest.self)
                return try await self.resolve(body)
            }
        }
        server.route(.get, "/v1/items/{id}") { [self] request in
            await Self.respond {
                try Self.requireLocal(request)
                return try await self.item(id: request.param("id") ?? "")
            }
        }
        server.route(.put, "/v1/items/{id}/position") { [self] request in
            do {
                try Self.requireLocal(request, json: true)
                let body = try request.decode(M06PositionRequest.self)
                try await self.writePosition(id: request.param("id") ?? "", body: body)
                return .empty()
            } catch {
                return Self.errorResponse(error)
            }
        }
        server.route(.get, "/v1/directories/preferences") { [self] request in
            await Self.respond {
                try Self.requireLocal(request)
                guard let directory = request.param("directory") else {
                    throw MTError(code: .badRequest, message: "缺少 directory 参数")
                }
                return try await self.readPreferences(directory: directory)
            }
        }
        server.route(.put, "/v1/directories/preferences") { [self] request in
            await Self.respond {
                try Self.requireLocal(request, json: true)
                let body = try request.decode(M06DirectoryPreferencesRequest.self)
                return try await self.writePreferences(body)
            }
        }
    }

    /// 订阅本模块事件（宿主 SSE 多路复用时调用）。
    ///
    /// - Parameter writer: 宿主的 SSE 写入器。
    /// - Returns: 无
    /// - Throws: 无
    /// - Note: 只发 `library.item`（新增/更新/stale）；连接层在 writer 内关闭。
    public nonisolated func subscribe(_ writer: SSEWriter) { events.add(writer) }

    /// 标记服务可用；宿主在开始接受请求前调用。
    ///
    /// - Returns: 无
    /// - Throws: 无
    /// - Note: 幂等；构造后默认即可用。
    public func start() async {
        active = true
        MTLog.info("library.service.started")
    }

    /// 幂等关闭事件与数据库；宿主退出路径必须等待本方法。
    ///
    /// - Returns: 无
    /// - Throws: 无（当前实现不抛错，签名保留给宿主序贯关闭）。
    /// - Note: 关闭后到达的请求返回 `MT-00-002`。
    public func shutdown() async throws {
        guard active else { return }
        active = false
        for (_, task) in pending { task.cancel() }
        pending.removeAll()
        events.close()
        store.close()
        MTLog.info("library.service.stopped")
    }

    /// 健康检查：确认本地库可读并报告条目数。
    ///
    /// - Returns: `library.database` 检查项；库不可读时 `ok=false`。
    /// - Throws: 无（错误转为检查结果）。
    /// - Note: 在请求处理路径外调用。
    public func healthCheck() async -> MTCheck {
        guard active else { return MTCheck(name: "library.database", ok: false, detail: "服务已停止") }
        do {
            let count = try store.count()
            return MTCheck(name: "library.database", ok: true, detail: "items=\(count)")
        } catch {
            return MTCheck(name: "library.database", ok: false)
        }
    }

    // MARK: - 身份与续播

    private func resolve(_ body: M06ResolveRequest) async throws -> MTMediaItem {
        guard active else { throw MTError(code: .dependencyUnavailable, message: "媒体库正在停止") }
        guard body.sizeBytes >= 0 else { throw MTError(code: .badRequest, message: "内容大小无效") }
        let resource = try M06Identity.resource(forItemURI: body.uri)
        let mtimeMs = try M06Identity.mtimeMilliseconds(body.mtime)
        let providedTitle = try M06Identity.requestedTitle(body.title)

        if let existing = try store.item(identityKey: resource.identityKey) {
            return try await reconcile(
                existing, resource: resource, providedTitle: providedTitle,
                sizeBytes: body.sizeBytes, mtimeMs: mtimeMs)
        }
        if let running = pending[resource.identityKey] { return try await running.value }
        let task = Task<MTMediaItem, any Error> {
            try await self.create(
                resource: resource, providedTitle: providedTitle,
                sizeBytes: body.sizeBytes, mtimeMs: mtimeMs)
        }
        pending[resource.identityKey] = task
        defer { pending[resource.identityKey] = nil }
        return try await task.value
    }

    private func create(
        resource: M06Resource, providedTitle: String?, sizeBytes: Int64, mtimeMs: Int64
    ) async throws -> MTMediaItem {
        let sample = try await sampleFingerprint(for: resource)
        let now = Date()
        let item = M06StoredItem(
            id: M06Identity.newItemID(),
            identityKey: resource.identityKey,
            uri: resource.uri,
            title: providedTitle ?? M06Identity.fallbackTitle(for: resource),
            kind: .other,
            provider: resource.provider,
            durationMs: 0,
            sizeBytes: sizeBytes,
            positionMs: 0,
            lastPlayedAt: nil,
            addedAt: now,
            fingerprintSize: sample.size,
            headSha256: sample.headSha256,
            tailSha256: sample.tailSha256,
            observedSize: sizeBytes,
            observedMTimeMs: mtimeMs,
            stale: false,
            staleReason: nil,
            updatedAt: now)
        do {
            try store.insert(item)
        } catch {
            // 唯一键竞争或重复入库：绝不产生第二个 ID，回读已存在条目。
            if let existing = try? store.item(identityKey: resource.identityKey) { return existing.mediaItem() }
            throw error
        }
        publish(item.id, state: "created", reason: nil)
        MTLog.info("library.item.created", [
            "itemId": item.id, "provider": item.provider.rawValue,
            "sizeBytes": String(item.sizeBytes),
            "headBytes": String(sample.headBytesRead), "tailBytes": String(sample.tailBytesRead),
        ])
        return item.mediaItem()
    }

    private func reconcile(
        _ existing: M06StoredItem, resource: M06Resource, providedTitle: String?,
        sizeBytes: Int64, mtimeMs: Int64
    ) async throws -> MTMediaItem {
        // ① 内容观测未变：零内容读取，直接返回；标题变化单独更新。
        if existing.observedSize == sizeBytes && existing.observedMTimeMs == mtimeMs {
            guard let providedTitle, providedTitle != existing.title else { return existing.mediaItem() }
            var updated = existing
            updated.title = providedTitle
            updated.updatedAt = Date()
            try store.replace(updated)
            publish(updated.id, state: "updated", reason: "title-changed")
            return updated.mediaItem()
        }
        // ② 只有 mtime 变化：保留旧条目，标 stale，不做内容读取（任务卡要求）。
        if existing.observedSize == sizeBytes {
            try store.markStale(
                id: existing.id, reason: "mtime-changed", observedMTimeMs: mtimeMs, updatedAt: Date())
            var updated = existing
            updated.observedMTimeMs = mtimeMs
            updated.stale = true
            updated.staleReason = "mtime-changed"
            publish(updated.id, state: "stale", reason: "mtime-changed")
            MTLog.warn("library.item.stale", ["itemId": existing.id, "reason": "mtime-changed"])
            return updated.mediaItem()
        }
        // ③ 大小变化：重新采样更新指纹；失败时保留旧条目并标 stale，绝不删除。
        // 采样是挂起操作：期间可能有独立的续播写入，刷新只允许写观测/指纹列，不得整行覆盖位置。
        do {
            let sample = try await sampleFingerprint(for: resource)
            let now = Date()
            try store.refreshObservation(
                id: existing.id, fingerprintSize: sample.size,
                headSha256: sample.headSha256, tailSha256: sample.tailSha256,
                sizeBytes: sizeBytes, observedSize: sizeBytes, observedMTimeMs: mtimeMs,
                stale: false, staleReason: nil, updatedAt: now)
            if let providedTitle, providedTitle != existing.title {
                try store.setTitle(id: existing.id, title: providedTitle, updatedAt: now)
            }
            publish(existing.id, state: "updated", reason: "content-changed")
            MTLog.info("library.item.updated", ["itemId": existing.id, "reason": "content-changed"])
            // 响应取刷新后的真实行，包含采样期间可能发生的续播写入。
            guard let refreshed = try store.item(id: existing.id) else { return existing.mediaItem() }
            return refreshed.mediaItem()
        } catch {
            try store.markStale(
                id: existing.id, reason: "content-unreadable", observedMTimeMs: mtimeMs, updatedAt: Date())
            var updated = existing
            updated.observedMTimeMs = mtimeMs
            updated.stale = true
            updated.staleReason = "content-unreadable"
            publish(updated.id, state: "stale", reason: "content-unreadable")
            MTLog.warn("library.item.stale", ["itemId": existing.id, "reason": "content-unreadable"])
            return updated.mediaItem()
        }
    }

    private func sampleFingerprint(for resource: M06Resource) async throws -> M06Sample {
        do {
            return try await content.sample(uri: resource.uri, provider: resource.provider, using: sampler)
        } catch let error as MTError {
            throw error
        } catch {
            throw MTError(code: .fingerprintUnrecognized, message: "无法读取媒体内容指纹")
        }
    }

    private func item(id: String) throws -> MTMediaItem {
        guard let item = try store.item(id: id) else {
            throw MTError(code: .itemMissing, message: "条目不存在")
        }
        return item.mediaItem()
    }

    private func writePosition(id: String, body: M06PositionRequest) async throws {
        guard active else { throw MTError(code: .dependencyUnavailable, message: "媒体库正在停止") }
        guard let existing = try store.item(id: id) else {
            throw MTError(code: .itemMissing, message: "条目不存在")
        }
        guard (0...M06Limits.maxTimeMs).contains(body.positionMs) else {
            throw MTError(code: .badRequest, message: "续播位置超出范围")
        }
        var duration = existing.durationMs
        if let reported = body.durationMs {
            guard (0...M06Limits.maxTimeMs).contains(reported) else {
                throw MTError(code: .badRequest, message: "播放时长超出范围")
            }
            if reported > 0 { duration = reported }
        }
        let now = Date()
        let stored = Self.finished(positionMs: body.positionMs, durationMs: duration) ? 0 : body.positionMs
        try store.setPosition(
            id: id, positionMs: stored, durationMs: duration, lastPlayedAt: now, updatedAt: now)
        MTLog.info("library.position.saved", [
            "itemId": id, "positionMs": String(stored), "durationMs": String(duration),
        ])
    }

    /// 98% 及以上视为看完；时刻 0 复用「未看」语义（FR-PLAY-06）。
    private static func finished(positionMs: Int64, durationMs: Int64) -> Bool {
        guard durationMs > 0 else { return false }
        return positionMs * 100 >= durationMs * 98
    }

    // MARK: - 目录偏好

    private func readPreferences(directory: String) throws -> M06DirectoryPreferences {
        let resource = try M06Identity.resource(forDirectoryURI: directory)
        if let stored = try store.preferences(directoryKey: resource.directoryKey) {
            return stored.response()
        }
        return M06DirectoryPreferences(
            directory: resource.uri, audioLang: nil, audioIndex: nil,
            subtitleLang: nil, subtitleIndex: nil, subtitleEnabled: nil, updatedAt: nil)
    }

    private func writePreferences(_ body: M06DirectoryPreferencesRequest) throws -> M06DirectoryPreferences {
        guard active else { throw MTError(code: .dependencyUnavailable, message: "媒体库正在停止") }
        let resource = try M06Identity.resource(forDirectoryURI: body.directory)
        let stored = M06StoredPreferences(
            directoryKey: resource.directoryKey,
            directory: resource.uri,
            audioLang: try Self.language(body.audioLang, name: "音轨语言"),
            audioIndex: try Self.trackIndex(body.audioIndex, name: "音轨序号"),
            subtitleLang: try Self.language(body.subtitleLang, name: "字幕语言"),
            subtitleIndex: try Self.trackIndex(body.subtitleIndex, name: "字幕序号"),
            subtitleEnabled: body.subtitleEnabled,
            updatedAt: Date())
        try store.upsertPreferences(stored)
        MTLog.info("library.preferences.saved", ["audioIndex": String(stored.audioIndex ?? -1)])
        return stored.response()
    }

    private static func language(_ raw: String?, name: String) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.utf8.count <= M06Limits.maxLanguageBytes else {
            throw MTError(code: .badRequest, message: "\(name)过长")
        }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw MTError(code: .badRequest, message: "\(name)含非法字符")
        }
        return trimmed
    }

    private static func trackIndex(_ raw: Int?, name: String) throws -> Int? {
        guard let raw else { return nil }
        guard (0...M06Limits.maxTrackIndex).contains(raw) else {
            throw MTError(code: .badRequest, message: "\(name)超出范围")
        }
        return raw
    }

    // MARK: - 事件与响应

    private func publish(_ itemID: String, state: String, reason: String?) {
        var payload: [String: MTJSON] = ["itemId": .string(itemID), "state": .string(state)]
        if let reason { payload["reason"] = .string(reason) }
        events.publish(MTEvent(topic: MTEventTopic.libraryItem, payload: .object(payload)))
    }

    /// Loopback is not an origin boundary (e.g. DNS rebinding and browser forms).
    private static func requireLocal(_ request: HTTPRequest, json: Bool = false) throws {
        let host = request.headers["host"] ?? ""
        let suffix = host.hasPrefix("127.0.0.1:") ? String(host.dropFirst("127.0.0.1:".count)) : ""
        guard host == "127.0.0.1" || (!suffix.isEmpty && suffix.utf8.allSatisfy { (48...57).contains($0) }
                                     && (UInt16(suffix) ?? 0) != 0) else {
            throw MTError(code: .badRequest, message: "仅接受本机回环请求")
        }
        if let origin = request.headers["origin"], origin != "http://" + host {
            throw MTError(code: .badRequest, message: "拒绝跨站请求")
        }
        if json {
            let mediaType = request.headers["content-type"]?.split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard mediaType == "application/json" else {
                throw MTError(code: .badRequest, message: "请求正文必须为 JSON")
            }
        }
    }

    private static func respond<T: Codable & Sendable>(_ operation: () async throws -> T) async -> HTTPResponse {
        do { return .json(try await operation()) }
        catch { return errorResponse(error) }
    }

    private static func errorResponse(_ error: any Error) -> HTTPResponse {
        guard let error = error as? MTError, let code = error.knownCode else {
            if error is CancellationError {
                return .json(MTError(code: .timeout, message: "请求已取消"), status: 408)
            }
            return .json(MTError(code: .internalError, message: "媒体库操作失败"), status: 500)
        }
        let status: Int = switch code {
        case .itemMissing, .notFound: 404
        case .fingerprintUnrecognized: 409
        case .dependencyUnavailable, .nasNotMounted: 503
        case .badRequest: 400
        case .timeout: 408
        case .rateLimited: 429
        default: 500
        }
        return .json(
            MTError(code: code, message: status == 500 ? "媒体库操作失败" : error.message),
            status: status)
    }
}

/// 本模块 SSE 多播：弱引用写入器、关闭后不再接受、单个连接最多一帧在途由连接层保证。
private final class M06EventHub: @unchecked Sendable {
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
            writers.append(WeakWriter(writer))
            return true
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
