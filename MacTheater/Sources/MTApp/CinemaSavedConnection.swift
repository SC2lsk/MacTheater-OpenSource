// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Only the explicit M05 rejection codes below inhibit automatic retries. `network` and
/// transport failures are deliberately not credentials errors.
enum CinemaSavedRejection: String, Error, CaseIterable {
    case credentials, savedMissing, savedBlocked, savedCancelled, accountPolicy, mountPermission
    case catalogNoPasswordPrompt, catalogRepeatedPrompt, catalogTTY, catalogTool, catalogAuthRejected, catalogUnverified
    case incompatible = "protocol"
    /// These results prove M05 did not submit a password to the server. In contrast,
    /// catalogTTY/tool/unverified can also occur *after* submission: do not guess.
    var allowsUserRetry: Bool {
        switch self { case .catalogNoPasswordPrompt,.savedBlocked,.savedCancelled: true; default: false }
    }
}

/// One immutable account per IPC attempt. No window, sheet, navigation stream or vault writer.
@MainActor final class CinemaSavedConnection<Key: Equatable & Sendable, Value: Sendable> {
    typealias Fetch = @MainActor (Key) async throws -> Value
    private var denied: [(key: Key, reason: CinemaSavedRejection, retryAt: ContinuousClock.Instant)] = []
    func rejection(for key: Key) -> CinemaSavedRejection? { denied.first { $0.key == key }?.reason }
    private var verified: [(key:Key, stamp:UUID)] = []
    private func proof(_ key:Key) -> UUID? { verified.first { $0.key == key }?.stamp }
    func reject(_ key: Key, reason: CinemaSavedRejection) { denied.removeAll { $0.key == key }; denied.append((key,reason,now().advanced(by:cooldown))) }
    func verifiedNewLogin(_ key: Key) { verified.removeAll { $0.key == key }; verified.append((key, UUID())); denied.removeAll { $0.key == key } }
    private var flight: (UUID, Key, Task<Value, Error>)?
    private var generation = UUID()
    private var loop: Task<Void, Never>?
    private let now: () -> ContinuousClock.Instant, cooldown: Duration
    private let delays: [Duration]
    func manualRetryWait(_ key: Key) -> Duration? {
        guard let record = denied.first(where:{$0.key == key}), record.reason.allowsUserRetry else { return nil }
        return max(.zero,now().duration(to:record.retryAt))
    }
    init(delays: [Duration] = [.seconds(3), .seconds(10), .seconds(30), .seconds(60)], cooldown: Duration = .seconds(15), now: @escaping () -> ContinuousClock.Instant = { .now }) { self.delays = delays; self.cooldown=max(.seconds(1),cooldown); self.now=now }
    /// Invalidate any reply from an older identity/manual form. Keep physical IPC single-flight
    /// even when private synchronous I/O cannot observe Swift task cancellation immediately.
    func invalidate() { generation = UUID(); loop?.cancel(); loop = nil; flight?.2.cancel() }
    func get(_ key: Key, userInitiated: Bool = false, current: @escaping @MainActor () -> Key?, fetch: @escaping Fetch) async throws -> Value {
        func checkBlock() throws {
            if let reason = rejection(for:key), !(userInitiated && manualRetryWait(key) == .zero) { throw reason }
        }
        try checkBlock()
        let epoch = generation
        while let (stamp, activeKey, task) = flight {
            if activeKey == key && stamp == epoch && !task.isCancelled { return try await checked(task,epoch,key,current) }
            _ = await task.result
            if flight?.2 == task { flight = nil }
            guard generation == epoch, current() == key, !Task.isCancelled else { throw CancellationError() }
        }
        guard current() == key, !Task.isCancelled else { throw CancellationError() }
        // Capture explicit rejection at the transport boundary, even if the form was opened
        // (and the waiting consumer cancelled) just before the daemon's reply. A subsequent
        // verified manual login wins over this old operation.
        let priorProof = proof(key)
        try checkBlock()
        let explicitProbe = userInitiated && rejection(for:key) != nil
        if explicitProbe, let reason = rejection(for:key) { reject(key,reason:reason) } // reserve this cooldown; background remains inhibited
        let task = Task { @MainActor in
            try Task.checkCancellation()
            do {
                let value = try await fetch(key)
                if explicitProbe && generation == epoch && current() == key && !Task.isCancelled { denied.removeAll { $0.key == key } }
                return value
            }
            catch let reason as CinemaSavedRejection {
                if proof(key) == priorProof { reject(key,reason:reason) }; throw reason
            }
        }
        flight = (epoch,key,task)
        defer { if flight?.2 == task { flight = nil } }
        return try await checked(task,epoch,key,current)
    }
    private func checked(_ task: Task<Value,Error>,_ epoch: UUID,_ key:Key,_ current:@MainActor ()->Key?) async throws -> Value {
        let result = await task.result
        guard generation == epoch, current() == key, !Task.isCancelled, !task.isCancelled else { throw CancellationError() }
        return try result.get()
    }
    func start(current: @escaping @MainActor () -> Key?, satisfied: @escaping @MainActor (Key) -> Bool, fetch: @escaping Fetch, commit: @escaping @MainActor (Key,Value) -> Void) {
        guard loop == nil, let key = current(), rejection(for:key) == nil, !satisfied(key) else { return }
        let epoch = generation, delays = delays
        loop = Task { @MainActor [weak self] in
            defer { if self?.generation == epoch { self?.loop = nil } }
            var failures = 0
            while !Task.isCancelled, current() == key, !satisfied(key) {
                do {
                    guard let value = try await self?.get(key,current:current,fetch:fetch) else { return }
                    guard !Task.isCancelled, self?.generation == epoch, current() == key else { return }
                    commit(key,value); return
                } catch {
                    guard !Task.isCancelled, self?.generation == epoch, current() == key, self?.rejection(for:key) == nil else { return }
                    guard !delays.isEmpty else { return } // Explicit diagnostic session: at most one automatic attempt.
                    do { try await Task.sleep(for:delays[min(failures,delays.count-1)]) } catch { return }
                    failures = min(failures+1,delays.count-1)
                }
            }
        }
    }
    deinit { loop?.cancel(); flight?.2.cancel() }
}
