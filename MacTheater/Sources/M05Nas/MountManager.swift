// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Darwin
import Foundation

public struct M05MountLease: Sendable {
    public let root: URL
    public let generation: UUID
    /// When present the resolver verifies this directory identity during its actual descriptor walk.
    var authorizationGeneration: UUID? = nil
    var directoryGuard: (depth: Int, inode: ino_t)? = nil
    public let identity: M05MountIdentity?

    public init(root: URL, generation: UUID, identity: M05MountIdentity? = nil) {
        self.root = root; self.generation = generation; self.identity = identity
    }
}

/// Runtime ownership is never reconstructed from a path, database, or prior process.
/// A hard kill can leave an old mount; the next process ignores it rather than adopting it.
public actor MountManager {
    public static var defaultMountBase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTheater/mnt", isDirectory: true)
    }

    private struct Slot {
        let configuration: M05ShareConfiguration
        var wanted = true
        var active: UUID?
        var attempt: UUID?
        var retry: ContinuousClock.Instant?
        var failures = 0
        var capabilities = CapabilityProbe.unknown
    }

    private struct Attempt {
        let key: String
        let point: Point
        var stale = false
        var waiters: [UUID: CheckedContinuation<MTShareInfo, any Error>] = [:]
        var timer: Task<Void, Never>?
    }

    private struct Point: Sendable {
        let url: URL
        let device: dev_t
        let inode: ino_t

        func removeIfEmpty() {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_dev == device, st.st_ino == inode else { return }
            // Never traverse the mount or delete content that may belong to someone else.
            _ = rmdir(url.path)
        }
    }

    private struct Ownership {
        let key: String
        let point: Point
        let volume: M05MountedVolume
        var releasing = false
        var inspectID: UUID?
        var cleanupAfter: ContinuousClock.Instant?
    }

    private let backend: any M05MountBackend
    private let credentials: any M05CredentialStore
    private let mountBase: URL
    private let prober: any M05CapabilityProbing
    private let timeout: Duration
    private let clock = ContinuousClock()
    private var slots: [String: Slot] = [:]
    private var attempts: [UUID: Attempt] = [:]
    private var owned: [UUID: Ownership] = [:]
    private var inspections: [UUID: (generation: UUID, waiters: [CheckedContinuation<Void, Never>])] = [:]
    private var probes: [UUID: (token: UUID, expired: Bool, waiters: [CheckedContinuation<MTShareCapabilities?, Never>])] = [:]
    private var subscribers: [UUID: AsyncStream<MTEvent>.Continuation] = [:]
    private var stopped = false

    public init(backend: any M05MountBackend = M05NetFSMountBackend(),
                credentials: any M05CredentialStore = M05LocalVaultCredentialStore(),
                mountBase: URL = MountManager.defaultMountBase,
                timeout: Duration = .seconds(20),
                capabilityProbe: any M05CapabilityProbing = CapabilityProbe()) {
        self.backend = backend; self.credentials = credentials; self.mountBase = mountBase
        self.timeout = max(.milliseconds(1), timeout); self.prober = capabilityProbe
    }

    public func events() -> AsyncStream<MTEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<MTEvent>.makeStream(bufferingPolicy: .bufferingNewest(128))
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return stream
    }

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    /// Register a persisted configuration without starting I/O; inspect starts due mounts.
    public func prime(_ configuration: M05ShareConfiguration) {
        let key = Self.key(configuration.name)
        guard !stopped, (try? configuration.validate()) != nil, slots[key] == nil else { return }
        slots[key] = Slot(configuration: configuration)
    }

    public func connect(_ configuration: M05ShareConfiguration) async throws -> MTShareInfo {
        try configuration.validate()
        guard !stopped else { throw M05Failure.unmounted }
        let key = Self.key(configuration.name)
        if slots[key] == nil { slots[key] = Slot(configuration: configuration) }
        guard let slot = slots[key], slot.wanted, Self.same(slot.configuration, configuration) else { throw M05Failure.conflict }
        if slot.active != nil { return info(configuration) }
        let id = try slot.attempt ?? start(key)
        guard attempts[id]?.stale == false else { throw M05Failure.unmounted }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: M05Failure.unmounted) }
                else { attempts[id]?.waiters[waiter] = continuation }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiter, attempt: id) }
        }
    }

    private func cancelWaiter(_ waiter: UUID, attempt: UUID) {
        attempts[attempt]?.waiters.removeValue(forKey: waiter)?.resume(throwing: M05Failure.unmounted)
    }

    public func disconnect(_ name: String) async throws {
        guard M05ShareConfiguration.validName(name) else { throw M05Failure.invalid }
        let key = Self.key(name)
        guard slots[key]?.configuration.name == name else { return }
        withdraw(key)
        try await drain(key: key)
        if slots[key]?.wanted == false, cleared(key) { slots[key] = nil }
    }

    public func lease(_ name: String) throws -> M05MountLease {
        guard !stopped, let slot = slots[Self.key(name)], slot.configuration.name == name,
              let id = slot.active, let volume = owned[id]?.volume else { throw M05Failure.unmounted }
        return M05MountLease(root: volume.root, generation: id, identity: volume.identity)
    }

    public func isCurrent(_ lease: M05MountLease, for name: String) -> Bool {
        guard let current = try? self.lease(name) else { return false }
        return current.generation == lease.generation && current.root == lease.root && current.identity == lease.identity
    }

    public func info(_ configuration: M05ShareConfiguration) -> MTShareInfo {
        let slot = slots[Self.key(configuration.name)]
        let current = slot.flatMap { Self.same($0.configuration, configuration) ? $0 : nil }
        let root = current?.active.flatMap { owned[$0]?.volume.root }
        return MTShareInfo(name: configuration.name, host: configuration.host, share: configuration.share,
                           mountPath: root?.path ?? "", connected: root != nil,
                           capabilities: current?.capabilities ?? CapabilityProbe.unknown)
    }

    public func refreshCapabilities(for name: String) async throws -> MTShareInfo {
        let current = try lease(name)
        guard let result = await capabilities(current.generation), isCurrent(current, for: name),
              let configuration = slots[Self.key(name)]?.configuration else { throw M05Failure.unmounted }
        slots[Self.key(name)]?.capabilities = result
        return info(configuration)
    }

    /// Await bounded health observations and schedule due reconnects. A path change can
    /// bypass backoff but never overlap mount calls for the same configuration.
    public func inspect(retryImmediately: Bool = false) async {
        guard !stopped else { return }
        let active = slots.values.compactMap(\.active)
        await withTaskGroup(of: Void.self) { group in
            for generation in active { group.addTask { await self.check(generation) } }
        }
        guard !stopped else { return }
        let now = clock.now
        for (id, record) in owned where slots[record.key]?.active != id {
            if retryImmediately || record.cleanupAfter.map({ $0 <= now }) != false { release(id) }
        }
        for (key, slot) in slots where slot.wanted && slot.active == nil && slot.attempt == nil {
            if retryImmediately || slot.retry.map({ $0 <= now }) != false {
                if slot.failures >= 5 { slots[key]?.failures = 0 }
                _ = try? start(key)
            }
        }
    }

    /// Stop reconnects and wait, up to the configured deadline, for ongoing mount/cleanup.
    /// Failed or still-running cleanup remains registered for a later call; late success
    /// from a timed-out mount is always reaped while this process is alive.
    public func unmountAll() async throws {
        stopped = true
        for key in Array(slots.keys) { withdraw(key) }
        try await drain(key: nil)
        slots.removeAll()
    }

    public func ownedMountPaths() -> [String] { owned.values.map { $0.volume.root.path }.sorted() }

    private static func key(_ name: String) -> String { name.lowercased() }

    private static func same(_ lhs: M05ShareConfiguration, _ rhs: M05ShareConfiguration) -> Bool {
        lhs.name == rhs.name && lhs.host == rhs.host && lhs.share.utf8.elementsEqual(rhs.share.utf8)
            && lhs.user.utf8.elementsEqual(rhs.user.utf8) && lhs.secretRef == rhs.secretRef
    }

    private func event(_ name: String, _ state: String, _ generation: UUID? = nil) {
        let event = MTEvent(topic: MTEventTopic.nasMount, payload: .object([
            "name": .string(name), "state": .string(state), "connected": .bool(state == "connected" || state == "capabilitiesUpdated"),
            "generation": generation.map { .string($0.uuidString) } ?? .null
        ]))
        for subscriber in subscribers.values { subscriber.yield(event) }
    }

    private func allocate(_ name: String, _ id: UUID) throws -> Point {
        guard mountBase.isFileURL, mountBase.path.hasPrefix("/") else { throw M05Failure.invalid }
        do {
            try FileManager.default.createDirectory(at: mountBase, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw M05Failure.unmounted }
        let fd = Darwin.open(mountBase.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw M05Failure.unmounted }
        defer { Darwin.close(fd) }
        var base = stat(), fs = statfs()
        guard fstat(fd, &base) == 0, base.st_uid == geteuid(), (base.st_mode & 0o022) == 0,
              fstatfs(fd, &fs) == 0, (fs.f_flags & UInt32(MNT_LOCAL)) != 0 else {
            throw M05Failure.unmounted
        }
        // Foundation standardization on macOS may shorten /private/var to /var (a symlink).
        // NetFS hands this spelling to smbfs, which rejects symlink components with ELOOP.
        var native = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(fd, F_GETPATH, &native) == 0, let path = String(validatingCString: native),
              let resolved = realpath(path, nil) else { throw M05MountIssue.mountPath.error }
        defer { free(resolved) }
        guard let canonicalPath = String(validatingCString: resolved) else { throw M05MountIssue.mountPath.error }
        let baseURL = URL(fileURLWithPath: canonicalPath, isDirectory: true)
        let child = "\(name)-\(id.uuidString)"
        let point = baseURL.appendingPathComponent(child, isDirectory: true)
        guard !point.path.utf8.contains(0), point.path.utf8.count < MemoryLayout.size(ofValue: fs.f_mntonname),
              mkdirat(fd, child, 0o700) == 0 else { throw M05Failure.unmounted }
        var st = stat(), canonical = stat()
        guard fstatat(fd, child, &st, AT_SYMLINK_NOFOLLOW) == 0, (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_dev == base.st_dev, st.st_uid == geteuid(), (st.st_mode & 0o077) == 0,
              lstat(point.path, &canonical) == 0, canonical.st_dev == st.st_dev, canonical.st_ino == st.st_ino else {
            throw M05Failure.unmounted
        }
        return Point(url: point, device: st.st_dev, inode: st.st_ino)
    }

    private func start(_ key: String) throws -> UUID {
        guard !stopped, let slot = slots[key], slot.wanted, slot.active == nil, slot.attempt == nil else {
            throw M05Failure.unmounted
        }
        let id = UUID(), configuration = slot.configuration
        let point: Point
        do { point = try allocate(configuration.name, id) }
        catch { backoff(key); throw M05MountIssue.mountPath.error }
        attempts[id] = Attempt(key: key, point: point)
        slots[key]?.attempt = id
        if slot.failures > 0 { event(configuration.name, "reconnecting") }
        attempts[id]?.timer = afterTimeout { await self.expire(id) }
        // An HTTP cancellation or a logical mount timeout must not orphan a blocking NetFS call.
        // Keep its registration and exact mountpoint until the driver calls back.
        Task.detached { [backend, credentials] in
            let password: String
            do { password = try await credentials.password(for: configuration.secretRef) }
            catch { await self.finish(id, .failure(M05Failure.credentials)); return }
            guard await self.mayMount(id) else { await self.finish(id, .failure(M05Failure.unmounted)); return }
            do {
                let volume = try await backend.mount(configuration, password: password, at: point.url)
                await self.finish(id, .success(volume))
            } catch {
                let failure = M05MountIssue.from(error).error
                await self.finish(id, .failure(failure))
            }
        }
        return id
    }

    private func mayMount(_ id: UUID) -> Bool { !stopped && attempts[id]?.stale == false }

    private func expire(_ id: UUID) {
        guard let attempt = attempts[id], !attempt.stale else { return }
        backoff(attempt.key)
        invalidateAttempt(id, reason: M05MountIssue.timeout.error)
        if let name = slots[attempt.key]?.configuration.name { event(name, "disconnected") }
    }

    private func invalidateAttempt(_ id: UUID, reason: MTError = M05Failure.unmounted) {
        guard var attempt = attempts[id], !attempt.stale else { return }
        attempt.timer?.cancel()
        attempt.timer = nil
        attempt.stale = true
        let waiters = attempt.waiters
        attempt.waiters.removeAll()
        attempts[id] = attempt
        for waiter in waiters.values { waiter.resume(throwing: reason) }
    }

    private func finish(_ id: UUID, _ result: Result<M05MountedVolume, MTError>) {
        guard let attempt = attempts.removeValue(forKey: id) else { return }
        attempt.timer?.cancel()
        let key = attempt.key
        if slots[key]?.attempt == id { slots[key]?.attempt = nil }
        let current = !stopped && !attempt.stale && slots[key]?.wanted == true
        var response: Result<MTShareInfo, any Error> = .failure(M05Failure.unmounted)
        if case let .success(volume) = result, volume.root == attempt.point.url {
            owned[id] = Ownership(key: key, point: attempt.point, volume: volume)
            if current, volume.usable, let configuration = slots[key]?.configuration {
                slots[key]?.active = id
                slots[key]?.capabilities = CapabilityProbe.unknown
                slots[key]?.retry = nil
                slots[key]?.failures = 0
                response = .success(info(configuration))
                event(configuration.name, "connected", id)
                Task { _ = await self.capabilities(id) }
            } else {
                release(id)
                if current {
                    response = .failure((volume.verificationIssue ?? .mountIdentity).error)
                    failed(key)
                }
            }
        } else {
            attempt.point.removeIfEmpty()
            if current {
                failed(key)
                if case let .failure(error) = result { response = .failure(error) }
            }
        }
        for waiter in attempt.waiters.values { waiter.resume(with: response) }
    }

    private func failed(_ key: String) {
        backoff(key)
        if let name = slots[key]?.configuration.name { event(name, "disconnected") }
    }

    private func backoff(_ key: String) {
        guard let failures = slots[key]?.failures else { return }
        let delays = [1, 3, 9, 9, 60]
        slots[key]?.retry = clock.now.advanced(by: .seconds(delays[min(failures, 4)]))
        slots[key]?.failures = min(failures + 1, 5)
        if failures == 4, let name = slots[key]?.configuration.name {
            event(name, "degraded")
            let notice = MTEvent(topic: MTEventTopic.systemAlert, payload: .object([
                "id": .string("m05.mount.\(name)"), "code": .string("nas.mount.degraded"),
                "severity": .string("warn"), "title": .string("NAS 共享连接暂不可用"),
                "detail": .string("共享挂载重试已暂停，稍后将自动重试。"), "surface": .string("toast"),
                "actions": .array([]), "dedupeKey": .string("m05.mount.\(name)"), "ttlSec": .number(15),
                "createdAt": .string(MTISO8601.string(from: Date()))
            ]))
            for subscriber in subscribers.values { subscriber.yield(notice) }
        }
    }

    private func withdraw(_ key: String) {
        guard let slot = slots[key] else { return }
        slots[key]?.wanted = false
        if let attempt = slot.attempt { invalidateAttempt(attempt) }
        if let id = slot.active { deactivate(id, key: key) }
        for (id, record) in owned where record.key == key { release(id) }
    }

    private func deactivate(_ id: UUID, key: String) {
        guard slots[key]?.active == id, let name = slots[key]?.configuration.name else { return }
        slots[key]?.active = nil
        slots[key]?.capabilities = CapabilityProbe.unknown
        event(name, "disconnected", id)
    }

    private func release(_ id: UUID) {
        guard let record = owned[id], !record.releasing else { return }
        owned[id]?.releasing = true
        Task.detached { [backend] in
            let success: Bool
            do { try await backend.unmount(record.volume); success = true }
            catch { success = false }
            await self.released(id, success: success)
        }
    }

    private func released(_ id: UUID, success: Bool) {
        guard let record = owned[id] else { return }
        if success {
            owned[id] = nil
            record.point.removeIfEmpty()
        } else {
            owned[id]?.releasing = false
            owned[id]?.cleanupAfter = clock.now.advanced(by: .seconds(3))
        }
    }

    private func cleared(_ key: String?) -> Bool {
        !attempts.values.contains { key == nil || $0.key == key }
            && !owned.values.contains { key == nil || $0.key == key }
    }

    private func drain(key: String?) async throws {
        let end = clock.now.advanced(by: timeout)
        while !cleared(key) {
            let hasWork = attempts.values.contains { key == nil || $0.key == key }
                || owned.values.contains { (key == nil || $0.key == key) && $0.releasing }
            guard hasWork, clock.now < end else { throw M05Failure.unmounted }
            // Do not inherit a cancelled HTTP/task-group waiter, which could prematurely report successful cleanup.
            let pause = min(.milliseconds(20), clock.now.duration(to: end))
            await Task.detached { try? await Task.sleep(for: pause) }.value
        }
    }

    private func check(_ id: UUID) async {
        guard let record = owned[id], slots[record.key]?.active == id else { return }
        if let token = record.inspectID {
            return await withCheckedContinuation { inspections[token]?.waiters.append($0) ?? $0.resume() }
        }
        let token = UUID()
        owned[id]?.inspectID = token
        await withCheckedContinuation { continuation in
            inspections[token] = (id, [continuation])
            let timer = afterTimeout(min(timeout, .seconds(5))) { await self.checked(token, .unknown) }
            Task.detached { [backend] in
                let outcome = await backend.health(of: record.volume)
                timer.cancel()
                await self.checked(token, outcome)
            }
        }
    }

    private func checked(_ token: UUID, _ health: M05MountHealth) {
        guard let (id, waiters) = inspections.removeValue(forKey: token) else { return }
        defer { for waiter in waiters { waiter.resume() } }
        guard let record = owned[id], record.inspectID == token else { return }
        owned[id]?.inspectID = nil
        guard slots[record.key]?.active == id, health != .healthy else { return }
        deactivate(id, key: record.key)
        backoff(record.key)
        if health == .absent || health == .replaced {
            owned[id] = nil
            record.point.removeIfEmpty()
        } else { release(id) }
    }

    private func capabilities(_ id: UUID) async -> MTShareCapabilities? {
        guard let record = owned[id], slots[record.key]?.active == id else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<MTShareCapabilities?, Never>) in
            if let pending = probes[id] {
                if pending.expired { continuation.resume(returning: nil) }
                else { probes[id]?.waiters.append(continuation) }
                return
            }
            let token = UUID()
            probes[id] = (token, false, [continuation])
            // Bound the caller but don't start another blocking probe until this one exits.
            let timer = afterTimeout(min(timeout, .milliseconds(1500))) { await self.probeTimedOut(id, token: token) }
            Task.detached { [prober] in
                let result = await prober.probe(at: record.volume.root)
                timer.cancel()
                await self.probed(id, token: token, result)
            }
        }
    }

    private func probeTimedOut(_ id: UUID, token: UUID) {
        guard let probe = probes[id], probe.token == token else { return }
        probes[id]?.expired = true
        probes[id]?.waiters = []
        for waiter in probe.waiters { waiter.resume(returning: nil) }
    }

    private func probed(_ id: UUID, token: UUID, _ result: MTShareCapabilities) {
        guard let probe = probes[id], probe.token == token else { return }
        probes[id] = nil
        let key = owned[id]?.key
        let current = key.map { slots[$0]?.active == id } ?? false
        if current, let key, let name = slots[key]?.configuration.name {
            slots[key]?.capabilities = result
            event(name, "capabilitiesUpdated", id)
        }
        for waiter in probe.waiters { waiter.resume(returning: current ? result : nil) }
    }

    private func afterTimeout(_ budget: Duration? = nil,
                              _ action: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let delay = budget ?? timeout
        return Task.detached {
            do { try await Task.sleep(for: delay) } catch { return }
            await action()
        }
    }
}
