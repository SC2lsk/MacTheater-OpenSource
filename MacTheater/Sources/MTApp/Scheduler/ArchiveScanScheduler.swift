// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

/// A single replayable scan, not a general-purpose job runner. The persisted due
/// date stays due until scan completion, so a crash can replay *only* a scan.
/// Side effects must remain behind the organizer's own fresh approval and ledger.
@MainActor final class ArchiveScanScheduler {
    enum Issue: Error { case busy, invalid, unavailable }
    private struct Plan: Codable {
        var version = 1
        var due: Date?
        var attempt = 0
    }
    private final class Owner: Sendable {
        let fd: Int32
        init(file: URL) throws {
            guard file.isFileURL, !file.hasDirectoryPath, !file.path.contains("\0") else { throw Issue.invalid }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let descriptor = open(file.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard descriptor >= 0 else { throw Issue.unavailable }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else {
                close(descriptor); throw Issue.unavailable
            }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { close(descriptor); throw Issue.busy }
            fd = descriptor
        }
        deinit { close(fd) }
    }
    private let file: URL
    private let interval: TimeInterval
    private let now: @MainActor () -> Date
    private static let retries: [TimeInterval] = [60, 300, 1800]
    private var plan = Plan()
    private var owner: Owner?
    private var scan: (@MainActor () async throws -> Void)?
    private var timer: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var queued = false
    private var generation = UUID()
    private(set) var lastError: String?
    var nextRun: Date? { plan.due }
    var isRunning: Bool { worker != nil }

    init(file: URL, interval: TimeInterval = 900, now: @escaping @MainActor () -> Date = { Date() }) {
        self.file = file; self.interval = interval; self.now = now
    }

    func start(enabled: Bool, scan: @escaping @MainActor () async throws -> Void) throws {
        guard owner == nil, worker == nil else { throw Issue.busy }
        guard interval.isFinite, interval >= 1, interval <= 86400 else { throw Issue.invalid }
        let lock = try Owner(file: file)
        var info = stat()
        if lstat(file.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
                  (1...4096).contains(info.st_size),
                  let saved = try? JSONDecoder().decode(Plan.self, from: Data(contentsOf: file)),
                  saved.version == 1, (0...Self.retries.count).contains(saved.attempt),
                  saved.due?.timeIntervalSince1970.isFinite != false else { throw Issue.invalid }
            plan = saved
        } else if errno == ENOENT { plan = Plan() }
        else { throw Issue.unavailable }
        owner = lock; self.scan = scan
        do { try setEnabled(enabled) } catch { stop(); throw error }
    }

    /// The host's current grant, not a persisted date, authorizes execution.
    func setEnabled(_ enabled: Bool) throws {
        guard owner != nil else { throw Issue.unavailable }
        if !enabled {
            invalidate()
            try persist(Plan())
            return
        }
        if plan.due == nil { try persist(Plan(due: now())) }
        lastError = plan.attempt == 0 ? nil : "上次扫描未成功，等待重试。"
        wake()
    }

    /// Timer and wake signals are idempotent: an in-flight scan covers all
    /// elapsed periods. An explicit download change queues at most one follow-up.
    func wake() {
        guard owner != nil, let due = plan.due, worker == nil else { return }
        if due <= now() { launch() } else { armTimer() }
    }
    func request() {
        guard owner != nil, plan.due != nil else { return }
        if worker != nil { queued = true; return }
        do { try persist(Plan(due: now())); launch() } catch { return }
    }
    func cancel() {
        guard owner != nil, plan.due != nil else { return }
        invalidate()
        do { try persist(Plan(due: now().addingTimeInterval(interval))); armTimer() } catch { return }
    }
    /// Stop serving while preserving the previous date for login catch-up.
    func stop() {
        invalidate(); scan = nil; owner = nil
    }
    private func invalidate() {
        generation = UUID(); queued = false
        timer?.cancel(); timer = nil; worker?.cancel()
    }
    private func persist(_ value: Plan) throws {
        guard owner != nil else { throw Issue.unavailable }
        do {
            try JSONEncoder().encode(value).write(to: file, options: .atomic)
            plan = value; lastError = nil
        } catch {
            plan = Plan(); invalidate()
            lastError = "计划无法保存，已暂停自动扫描。"
            throw Issue.unavailable
        }
    }
    private func armTimer() {
        timer?.cancel(); timer = nil
        guard owner != nil, let due = plan.due, worker == nil else { return }
        // Re-evaluate the wall clock at least every 15 minutes; never schedule a system wake.
        let delay = max(0.01, min(900, due.timeIntervalSince(now())))
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.wake()
        }
    }
    private func launch() {
        guard worker == nil, let owner, let scan else { return }
        timer?.cancel(); timer = nil
        let token = generation
        worker = Task { @MainActor [weak self, owner] in
            // Hold the file lock through cancellation propagation, even if the
            // scheduler itself has been released while a scan drains.
            defer { withExtendedLifetime(owner) {} }
            var success = false
            do { try Task.checkCancellation(); try await scan(); success = true } catch { }
            guard let self else { return }
            self.worker = nil
            guard self.owner === owner, self.plan.due != nil else { return }
            if self.queued { self.queued = false; self.request(); return }
            guard token == self.generation else { self.wake(); return }
            let retry = !success && self.plan.attempt < Self.retries.count
            let delay = retry ? Self.retries[self.plan.attempt] : self.interval
            let attempt = retry ? self.plan.attempt + 1 : 0
            do { try self.persist(Plan(due: self.now().addingTimeInterval(delay), attempt: attempt)) }
            catch { return }
            if !success { self.lastError = retry ? "扫描失败，已安排重试。" : "重试次数已用完，等待下一个周期。" }
            self.armTimer()
        }
    }
    deinit { timer?.cancel(); worker?.cancel() }
}
