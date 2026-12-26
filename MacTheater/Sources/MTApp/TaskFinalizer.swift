// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One instance per task. Store it with the task, not with a page. All decisions
/// are synchronous on the UI actor; this type never closes a page or waits for I/O.
@MainActor
final class TaskFinalizer {
    enum Policy: Sendable { case background, preserve, home }
    enum Reason: Sendable { case success, failure, cancelled, timeout, denied }
    enum Action: Sendable { case none, handoff, dismissTemporary, showHome }
    enum Home: Sendable { case notRequested, pending, visible, timedOut, blocked, superseded }
    enum Cleanup: Sendable { case pending, done, timedOut, mediaStillActive, failed }

    struct Lease: Equatable, Sendable {
        let owner: UUID
        let ui: UUID
        let route: UInt64
        let game: UInt64?
    }

    struct Plan: Sendable {
        let taskID: UUID
        let action: Action
        let target: Lease?
        /// IDs refer only to this task's temporary handles, never handed-off results.
        let release: Set<UUID>

        /// Recheck immediately before applying a queued UI action. Resource release
        /// is independent: resolve only still-owned handles, never the current page.
        func applies(to current: Lease?) -> Bool {
            guard action != .none, let target else { return false }
            return target == current
        }
    }

    struct Outcome: Sendable {
        let reason: Reason
        var home: Home
        var cleanup: Cleanup
    }

    private let taskID: UUID
    private let policy: Policy
    private let lease: Lease?
    private let temporary: Set<UUID>
    private(set) var outcome: Outcome?
    var isFinished: Bool {
        guard let outcome else { return false }
        return outcome.home != .pending && outcome.cleanup != .pending
    }

    init(taskID: UUID, policy: Policy, lease: Lease?, temporary: Set<UUID>) {
        self.taskID = taskID
        self.policy = policy
        self.lease = lease
        self.temporary = temporary
    }

    /// Only the first terminal event returns work. Later callers consult outcome.
    func finish(_ reason: Reason, current: Lease?) -> Plan? {
        guard outcome == nil else { return nil }
        let action: Action
        if let lease, lease.owner == taskID, lease == current {
            switch policy {
            case .background: action = .none
            case .preserve: action = reason == .success ? .handoff : .dismissTemporary
            case .home: action = .showHome
            }
        } else {
            action = .none
        }
        outcome = Outcome(reason: reason, home: action == .showHome ? .pending : .notRequested,
                          cleanup: temporary.isEmpty ? .done : .pending)
        return Plan(taskID: taskID, action: action, target: action == .none ? nil : lease,
                    release: temporary)
    }

    /// These are terminal reports, not the initial acknowledgement of receipt.
    func homeReported(_ result: Home) {
        guard outcome?.home == .pending, result != .pending, result != .notRequested else { return }
        outcome?.home = result
    }

    func cleaned(_ result: Cleanup) {
        guard outcome?.cleanup == .pending, result != .pending else { return }
        outcome?.cleanup = result
    }

    /// One gate per UI instance. The host supplies already-authorized requests,
    /// and must use this route generation when issuing and validating leases.
    @MainActor
    final class EmergencyGate {
        struct Ticket: Equatable, Sendable {
            let ui: UUID
            let route: UInt64
        }
        private let ui: UUID
        private(set) var route: UInt64
        private var pending: Ticket?

        init(ui: UUID, route: UInt64) {
            self.ui = ui
            self.route = route
        }

        func request(ui: UUID, expectedRoute: UInt64) -> Ticket? {
            guard self.ui == ui, route == expectedRoute, pending == nil else { return nil }
            route += 1
            let ticket = Ticket(ui: ui, route: route)
            pending = ticket
            return ticket
        }

        func userNavigated() {
            route += 1
            pending = nil
        }

        func isCurrent(_ ticket: Ticket) -> Bool { pending == ticket }

        func complete(_ ticket: Ticket) {
            if isCurrent(ticket) { pending = nil }
        }
    }
}
