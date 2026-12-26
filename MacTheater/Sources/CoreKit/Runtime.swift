// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: Runtime.swift · 责任: 生命周期、健康快照、心跳与内存预算
import Darwin
import Foundation
import ContractKit

public struct ServiceSpec: Sendable {
    public let module: String
    public let name: String
    public let port: UInt16
    public let rssBudgetBytes: Int64
    public let version: String

    public init(module: String, name: String, port: UInt16,
                rssBudgetBytes: Int64, version: String = "0.1.0") {
        self.module = module; self.name = name; self.port = port
        self.rssBudgetBytes = rssBudgetBytes; self.version = version
    }
}

/// 用单调时钟计算连续超额窗口，每次连续超额只告警一次，回落后允许再次触发。
struct RSSWindow {
    var since: TimeInterval?
    var degraded = false
    mutating func sample(bytes: Int64, budget: Int64, at now: TimeInterval) -> Bool {
        guard budget > 0, Double(bytes) * 100 > Double(budget) * 115 else { since = nil; degraded = false; return false }
        if since == nil { since = now }
        guard let since, now - since >= 60, !degraded else { return false }
        degraded = true; return true
    }
}

private final class WeakWriter { weak var value: AnyObject?; init(_ writer: SSEWriter) { value = writer as AnyObject } }

// A single monotonic deadline for the whole process, including startup failure and synchronous close/flush.
private final class StopBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var limit: ContinuousClock.Instant?
    private var pending = "startup/HTTP, business cleanup, database/log flush"
    private let fuse: DispatchSourceTimer
    init() {
        fuse = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "mt.runtime.stop.fuse", qos: .userInitiated))
        fuse.setEventHandler { [weak self] in
            let detail = self?.lock.withLock { self?.pending ?? "unknown" } ?? "unknown"
            FileHandle.standardError.write(Data("runtime.stop.timeout: unconfirmed=\(detail)\n".utf8))
            Darwin._exit(EX_TEMPFAIL)
        }
        fuse.resume()
    }
    func arm() -> ContinuousClock.Instant {
        lock.withLock {
            if let limit { return limit }
            let end = ContinuousClock.now.advanced(by: .seconds(5)); limit = end
            fuse.schedule(deadline: .now() + .seconds(5), leeway: .nanoseconds(0)); return end
        }
    }
    func report(_ value: String) { lock.withLock { pending = value } }
    func disarm() { fuse.cancel() }
}

private enum LifeEvent: Sendable { case configured(Result<Void, Error>), stop(ContinuousClock.Instant) }

/// Unlike a structured timeout race, this does not wait forever for an uncooperative child after expiry.
/// A timed-out child is requested to cancel; no successful shutdown is reported until the child has returned.
private func beforeDeadline<T: Sendable>(_ deadline: ContinuousClock.Instant, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    func expired() -> MTError { MTError(code: .timeout, message: "清理未在停机预算内确认") }
    guard ContinuousClock.now < deadline else { throw expired() }
    let (stream, reply) = AsyncStream<Result<T, Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let operation = Task { do { reply.yield(.success(try await work())) } catch { reply.yield(.failure(error)) } }
    let timer = Task { do { try await Task.sleep(until: deadline, clock: .continuous); reply.yield(.failure(expired())) } catch {} }
    defer { reply.finish(); operation.cancel(); timer.cancel() }
    var iterator = stream.makeAsyncIterator()
    guard let result = await iterator.next(), ContinuousClock.now < deadline else { throw expired() }
    return try result.get()
}

/// 一个运行时管理一个服务；跨线程配置/健康只通过锁保护的快照访问，不持锁调用用户回调。
public final class ServiceRuntime: @unchecked Sendable {
    private let spec: ServiceSpec, config: ConfigClient, server: HTTPServer
    private let lock = NSLock()
    private var checks: [@Sendable () async -> MTCheck] = []
    private var pressure: [@Sendable (Int64) async -> Void] = []
    private var results: [MTCheck] = []
    private var writers: [WeakWriter] = []
    private var eventSubscribers: [@Sendable (SSEWriter) -> Void] = []
    private var window = RSSWindow()
    private var ready = false
    private let began = ProcessInfo.processInfo.systemUptime

    /// 调用方先创建配置；run 依次打开本地库、启动监听、发布就绪健康状态和事件。
    public init(spec: ServiceSpec, config: ConfigClient, server: HTTPServer) {
        self.spec = spec; self.config = config; self.server = server
    }
    public func addCheck(_ check: @escaping @Sendable () async -> MTCheck) { lock.withLock { checks.append(check) } }
    public func onMemoryPressure(_ handler: @escaping @Sendable (Int64) async -> Void) { lock.withLock { pressure.append(handler) } }

    /// 接收已建立的 SSE 连接，不覆盖 runtime 的 system.health 发布。
    /// 在锁之外调用应用回调；在 run 前注册以覆盖首个连接。
    public func addEventSubscriber(_ handler: @escaping @Sendable (SSEWriter) -> Void) {
        lock.withLock { eventSubscribers.append(handler) }
    }

    private func subscribe(_ writer: SSEWriter) {
        let subscribers = lock.withLock {
            writers.removeAll { $0.value == nil }
            writers.append(WeakWriter(writer))
            return eventSubscribers
        }
        for subscriber in subscribers { subscriber(writer) }
    }

    private func health() -> MTHealth {
        let (ready, values, degraded) = lock.withLock { (self.ready, results, window.degraded) }
        return MTHealth(module: spec.module, status: ready && !degraded && values.allSatisfy(\.ok) ? .ok : .degraded,
                        version: spec.version, uptimeSec: Int(ProcessInfo.processInfo.systemUptime - began),
                        rssBytes: Self.currentRSSBytes(), checks: [MTCheck(name: "runtime.ready", ok: ready)] + values,
                        metrics: ["memoryPressure": Double(Self.memoryPressureLevel())])
    }
    private func checkHealth() async {
        let all = lock.withLock { checks }; var values = [MTCheck]()
        for check in all { if Task.isCancelled { return }; values.append(await check()) }
        lock.withLock { results = values }
    }
    private func heartbeat() {
        do {
            let bytes = try MTJSONCoding.encoder().encode(health())
            let event = MTEvent(topic: MTEventTopic.systemHealth, payload: try MTJSONCoding.decoder().decode(MTJSON.self, from: bytes))
            let active = lock.withLock { writers.removeAll { $0.value == nil }; return writers.compactMap { $0.value as? SSEWriter } }
            for writer in active { writer.send(event) }
            MTLog.info("system.health", ["subscribers": String(active.count)])
        } catch { MTLog.error("runtime.heartbeat.failed") }
    }
    private func watch() async {
        let rss = Self.currentRSSBytes(), now = ProcessInfo.processInfo.systemUptime
        let (triggered, handlers) = lock.withLock { (window.sample(bytes: rss, budget: spec.rssBudgetBytes, at: now), pressure) }
        if triggered {
            MTLog.critical("runtime.memory.degraded", ["rssBytes": String(rss), "budgetBytes": String(spec.rssBudgetBytes)])
            for handler in handlers { await handler(rss) }
        }
    }

    /// Original entry point: no service-specific cleanup or change in public call signature.
    public func run(_ configure: @escaping @Sendable (HTTPServer) async throws -> Void) async throws {
        try await runProcess(onStop: nil, pendingCleanup: nil, configure: configure)
    }

    /// Business-owned resources are closed within the same five seconds, not a second budget.
    /// pendingCleanup returns safe identifiers only, without hostnames, credentials or full paths.
    public func run(onStop: @escaping @Sendable () async throws -> Void,
                    pendingCleanup: (@Sendable () async -> [String])? = nil,
                    _ configure: @escaping @Sendable (HTTPServer) async throws -> Void) async throws {
        try await runProcess(onStop: onStop, pendingCleanup: pendingCleanup, configure: configure)
    }

    private func runProcess(onStop: (@Sendable () async throws -> Void)?, pendingCleanup: (@Sendable () async -> [String])?,
                            configure: @escaping @Sendable (HTTPServer) async throws -> Void) async throws {
        let root = MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("db")
        let (stop, continuation) = AsyncStream<ContinuousClock.Instant>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let budget = StopBudget()
        let oldTerm = signal(SIGTERM, SIG_IGN), oldInt = signal(SIGINT, SIG_IGN)
        let signals = [SIGTERM, SIGINT].map { number in
            let s = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInitiated))
            s.setEventHandler { continuation.yield(budget.arm()); continuation.finish() }; s.resume(); return s
        }
        defer { MTLog.flush(); budget.disarm(); signals.forEach { $0.cancel() }; signal(SIGTERM, oldTerm); signal(SIGINT, oldInt) }
        do { try await serve(directory: root, stop: stop, onStop: onStop, pendingCleanup: pendingCleanup,
                             failureDeadline: { budget.arm() }, report: { budget.report($0) }, configure: configure) }
        catch { _ = budget.arm(); MTLog.error("runtime.failed", ["moduleId": spec.module]); throw error }
    }

    func serve(directory: URL, stop: AsyncStream<ContinuousClock.Instant>,
               onStop: (@Sendable () async throws -> Void)? = nil, pendingCleanup: (@Sendable () async -> [String])? = nil,
               failureDeadline: @escaping @Sendable () -> ContinuousClock.Instant = { .now.advanced(by: .seconds(5)) },
               report: @escaping @Sendable (String) -> Void = { _ in },
               configure: @escaping @Sendable (HTTPServer) async throws -> Void) async throws {
        guard !spec.name.isEmpty, spec.name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }), spec.rssBudgetBytes > 0 else {
            throw MTError(code: .badRequest, message: "服务配置无效")
        }
        MTLog.info("runtime.config.ready")
        // Pre-register the fuse before any post-open failure can enter the synchronous close path.
        let db: SQLiteStore
        do { db = try SQLiteStore(url: directory.appendingPathComponent(spec.name + ".sqlite")) }
        catch { _ = failureDeadline(); throw error }
        defer { db.close(); MTLog.info("runtime.database.closed") }
        do {
            var schemaVersion: Int64 = -1; try db.query("PRAGMA user_version") { schemaVersion = $0.int("user_version") ?? -1 }
            guard schemaVersion >= 0 else { throw MTError(code: .internalError, message: "数据库不可用") }
        } catch { _ = failureDeadline(); throw error }
        MTLog.info("runtime.database.ready")
        let (events, sender) = AsyncStream<LifeEvent>.makeStream()
        let watcher = Task {
            var si = stop.makeAsyncIterator()
            let d = await si.next() ?? failureDeadline()
            sender.yield(.stop(min(d, ContinuousClock.now.advanced(by: .seconds(5)))))
        }
        let startup = Task { [self] in
            do {
                try Task.checkCancellation(); try await configure(server); try Task.checkCancellation()
                server.setHealthProvider { [weak self, spec] in self?.health() ?? MTHealth(module: spec.module, status: .down, version: spec.version, uptimeSec: 0, rssBytes: 0) }
                server.stream { [weak self] writer in self?.subscribe(writer) }
                try await server.start(); MTLog.info("runtime.http.ready")
                sender.yield(.configured(.success(())))
            } catch {
                // Arm the process fuse at failure, before startup cleanup/close/flush can block.
                _ = failureDeadline()
                sender.yield(.configured(.failure(error)))
            }
        }
        defer { watcher.cancel(); startup.cancel(); sender.finish() }
        var ei = events.makeAsyncIterator()
        var startupFailure: Error?, earlyDeadline: ContinuousClock.Instant?
        switch await ei.next() {
        case .configured(.success): break
        case .configured(.failure(let error)): earlyDeadline = failureDeadline(); startupFailure = error
        case .stop(let d): earlyDeadline = d; startup.cancel()
        case nil: earlyDeadline = failureDeadline(); startup.cancel(); startupFailure = CancellationError()
        }
        let timer = earlyDeadline != nil ? nil : Task {
            await checkHealth()
            guard !Task.isCancelled else { return }
            lock.withLock { ready = true }; MTLog.info("runtime.health.ready")
            var ticks = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                await watch(); ticks += 1
                if ticks == 30 { await checkHealth(); heartbeat(); ticks = 0 }
            }
        }
        let deadline: ContinuousClock.Instant
        if let earlyDeadline { deadline = earlyDeadline }
        else if case .stop(let d) = await ei.next() { deadline = d }
        else { deadline = failureDeadline() }
        timer?.cancel(); lock.withLock { ready = false }
        let latest = deadline.advanced(by: .milliseconds(-150))
        await server.stopGracefully(until: onStop == nil ? deadline.advanced(by: .milliseconds(-250)) : min(latest, .now.advanced(by: .seconds(2))))
        MTLog.info("runtime.http.stopped")
        if earlyDeadline != nil && startupFailure == nil {
            // Let cooperative configure unwind before its resources are reclaimed. If it doesn't,
            // still attempt cleanup but never certify success on a snapshot taken during startup.
            do { try await beforeDeadline(min(latest, .now.advanced(by: .milliseconds(150)))) { await startup.value } }
            catch { startupFailure = MTError(code: .timeout, message: "部分启动未确认停止", detail: "startup still in flight") }
        }
        if let onStop {
            // Snapshot before starting cleanup: if a backend blocks, retain useful last-known ownership.
            var known: [String]?; var stage = "business cleanup"
            if let pendingCleanup {
                known = try? await beforeDeadline(min(latest, .now.advanced(by: .milliseconds(100)))) { await pendingCleanup() }
            }
            func detail(_ ids: [String]?) -> String {
                guard let ids else { return "unknown" }; return ids.isEmpty ? "no known owned items" : ids.joined(separator: ",")
            }
            report("business cleanup (last known: \(detail(known))), database/log flush")
            do {
                try await beforeDeadline(latest.advanced(by: .milliseconds(-100)), onStop)
                if let pendingCleanup {
                    stage = "remaining ownership verification"
                    known = try await beforeDeadline(latest) { await pendingCleanup() }
                    guard known?.isEmpty == true else { throw MTError(code: .internalError, message: "业务资源仍有残留") }
                }
            } catch {
                if let pendingCleanup, let snapshot = try? await beforeDeadline(latest, { await pendingCleanup() }) { known = snapshot }
                let msg = "\(stage) unconfirmed; lastKnown=\(detail(known))"
                FileHandle.standardError.write(Data(("runtime.cleanup.incomplete: " + msg + "\n").utf8))
                MTLog.error("runtime.cleanup.incomplete", ["moduleId":spec.module,"pending":msg]); report(msg)
                throw MTError(code: (error as? MTError)?.knownCode ?? .internalError, message: "服务清理未完成", detail: msg)
            }
        }
        // If startup was interrupted, never declare a clean exit while configuration could still allocate.
        if earlyDeadline != nil {
            do { try await beforeDeadline(latest) { await startup.value } }
            catch {
                report("startup still in flight"); MTLog.error("runtime.cleanup.incomplete", ["pending":"startup still in flight"])
                throw MTError(code: .timeout, message: "启动任务未确认结束", detail: "startup still in flight")
            }
            // A cancelled start racing listener creation must not leave its listener alive.
            await server.stopGracefully(until: latest)
        }
        report("database/log flush")
        if let startupFailure {
            if let e = startupFailure as? MTError, e.detail == "startup still in flight" {
                report("startup not quiescent before cleanup")
                FileHandle.standardError.write(Data("runtime.cleanup.incomplete: startup not quiescent before cleanup\n".utf8))
            }
            throw startupFailure
        }
        withExtendedLifetime(config) {}
    }

    /// 读取当前 task 常驻字节，系统调用失败时返回 0。
    public static func currentRSSBytes() -> Int64 {
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info)/MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) { ptr in ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        } }; return rc == KERN_SUCCESS ? Int64(clamping: info.resident_size) : 0
    }
    /// Darwin 报告 normal/warn/critical；映射到 0/2/3，读不到时返回 0。
    public static func memoryPressureLevel() -> Int {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 0 }
        return level >= 4 ? 3 : level >= 2 ? 2 : 0
    }
}
