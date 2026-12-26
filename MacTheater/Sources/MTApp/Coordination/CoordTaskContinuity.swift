// SPDX-License-Identifier: GPL-3.0-or-later
//
// RFC 0004 §4 and §7 T139: restart safety for an approval-gated write that must
// end by returning to the home page.
//
// `TaskContinuity` is the small persisted state machine for ONE task:
//
//   preparing -> awaitingApproval -> approved -> writeIntended -> writeSubmitted
//      -> finalizing -> finished
//
// Every transition is a value change on a Codable snapshot. A crash is
// simulated by encoding the snapshot and decoding it under a new bootEpoch.
// Recovery never submits the write again: it asks for a real readback first.
// Approvals from the previous boot are invalid; a home request that was
// already issued is reused (same request ID + same digest) and a verified
// HomeVisible is never repeated. Cleanup only ever touches old handles.
import Foundation

enum ContinuityBudget {
    static let approvalMilliseconds: Int64 = 60_000
}

enum ContinuityApprovalState: String, Codable, Equatable, Sendable {
    case pending
    case approved
    case consumed
    case denied
    case invalidated
    case expired
}

struct ContinuityApproval: Codable, Equatable, Sendable {
    let approvalID: UUID
    let actionID: UUID
    let bindingDigest: String
    let target: String
    let nonce: UUID
    let bootEpoch: UInt64
    let permissionEpoch: UInt64
    let issuedAtMilliseconds: Int64
    let expiresAtMilliseconds: Int64
    var state: ContinuityApprovalState
}

enum ContinuityWriteState: String, Codable, Equatable, Sendable {
    /// Approval consumed, intent persisted, external submit not recorded yet.
    case intended
    /// External submit has begun; its outcome is not read back yet.
    case submitted
    case committed
    case absent
    case unknown
}

struct ContinuityWriteIntent: Codable, Equatable, Sendable {
    let actionID: UUID
    let approvalID: UUID
    let bindingDigest: String
    let target: String
    let permissionEpoch: UInt64
    let bootEpoch: UInt64
    let createdAtMilliseconds: Int64
    var state: ContinuityWriteState
}

enum ContinuityWriteProbe: String, Equatable, Sendable {
    /// The external object proves the side effect committed.
    case committed
    /// The external object proves the side effect did not commit.
    case absent
    /// The real result cannot be proven; never retry blindly.
    case unknown
}

enum ContinuityBusinessOutcome: String, Codable, Equatable, Sendable {
    case success
    case failed
    case cancelled
    case timedOut
    case denied
    case notExecuted
    case needsVerification
}

struct ContinuityOutcome: Codable, Equatable, Sendable {
    var business: ContinuityBusinessOutcome
    var reason: CoordReason?
    var recordedAtMilliseconds: Int64
    var recordedBootEpoch: UInt64
}

enum ContinuityHomeState: String, Codable, Equatable, Sendable {
    case requested
    case visible
    case timedOut
    case superseded

    var isTerminal: Bool { self != .requested }
}

/// Everything needed to re-issue exactly the same request semantics after a
/// restart (same request ID + same digest). `draft` recomputes the digest from
/// these fields, which is why a persisted home can be replayed as a retry.
struct ContinuityHome: Codable, Equatable, Sendable {
    let requestID: UUID
    let taskID: UUID
    let targetUI: UUID
    let sessionID: UUID
    let ownerEpoch: UInt64
    let expectedRouteEpoch: UInt64
    let gameEpoch: UInt64?
    let reason: CoordReturnReason
    let budget: CoordReturnBudget
    let dispatchedAtMilliseconds: Int64
    let deadlineMilliseconds: Int64
    var state: ContinuityHomeState
    var reasonCode: CoordReason?

    var draft: CoordReturnDraft {
        CoordReturnDraft(
            requestID: requestID, taskID: taskID, targetUI: targetUI, sessionID: sessionID,
            ownerEpoch: ownerEpoch, expectedRouteEpoch: expectedRouteEpoch,
            gameEpoch: gameEpoch, reason: reason, budget: budget)
    }
}

enum ContinuityCleanupState: String, Codable, Equatable, Sendable {
    case pending
    case done
    case failed
    case timedOut
    case stillActive

    var isTerminal: Bool { self != .pending }
}

struct ContinuityCleanup: Codable, Equatable, Sendable {
    let resourceID: UUID
    var state: ContinuityCleanupState
}

enum ContinuityStage: String, Codable, Equatable, Sendable {
    case preparing
    case awaitingApproval
    case approved
    case writeIntended
    case writeSubmitted
    case finalizing
    case finished
}

enum ContinuityError: Error, Equatable {
    case wrongStage
    case approvalInvalid
    case approvalNotYetDecided
    case approvalExpired
    case permissionRevoked
    case bootMismatch
    case noWriteIntent
}

enum ContinuityRecoveryDirective: Equatable, Sendable {
    case invalidateApproval(approvalID: UUID, reason: CoordReason)
    /// Re-read the real external state; never call the writer again.
    case verifyWrite(actionID: UUID)
    /// A home was required but had not been issued yet; create it once.
    case issueHome
    /// Re-drive exactly this home request (same ID + digest = retry).
    case reuseHomeRequest(requestID: UUID)
    /// Continue cleanup, restricted to these old handle IDs.
    case resumeCleanup(resourceIDs: [UUID])
    case alreadyFinished
    case noHomeRequired
}

/// One task's persisted state. A value type: copying it is a snapshot.
struct TaskContinuity: Codable, Equatable, Sendable {
    let taskID: UUID
    private(set) var bootEpoch: UInt64
    private(set) var permissionEpoch: UInt64
    private(set) var stage: ContinuityStage
    private(set) var stateVersion: Int
    private(set) var approval: ContinuityApproval?
    private(set) var writeIntent: ContinuityWriteIntent?
    private(set) var outcome: ContinuityOutcome?
    private(set) var home: ContinuityHome?
    private(set) var cleanup: [ContinuityCleanup] = []
    private(set) var homeReason: CoordReturnReason?
    /// True once an execution intent was persisted; from then on ending the
    /// task requires the home-return protocol (approval waiting holds no lease).
    private(set) var tookForegroundLease: Bool = false
    private(set) var recoveredBootEpoch: UInt64?

    init(taskID: UUID, bootEpoch: UInt64 = 1, permissionEpoch: UInt64 = 1) {
        self.taskID = taskID
        self.bootEpoch = bootEpoch
        self.permissionEpoch = permissionEpoch
        self.stage = .preparing
        self.stateVersion = 0
    }

    // MARK: Snapshot helpers

    func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    static func decode(_ data: Data) throws -> TaskContinuity {
        try JSONDecoder().decode(TaskContinuity.self, from: data)
    }

    var pendingCleanupResourceIDs: [UUID] {
        cleanup.filter { !$0.state.isTerminal }.map(\.resourceID)
    }

    private mutating func bump() { stateVersion += 1 }

    // MARK: Approval

    /// Create a pending one-time approval bound to one action + digest +
    /// target and the current boot/permission epochs. It expires after 60 s.
    @discardableResult
    mutating func requestApproval(
        actionID: UUID, bindingDigest: String, target: String, now: Int64
    ) -> ContinuityApproval? {
        guard stage == .preparing, approval == nil else { return nil }
        let record = ContinuityApproval(
            approvalID: UUID(), actionID: actionID, bindingDigest: bindingDigest,
            target: target, nonce: UUID(), bootEpoch: bootEpoch,
            permissionEpoch: permissionEpoch, issuedAtMilliseconds: now,
            expiresAtMilliseconds: now + ContinuityBudget.approvalMilliseconds,
            state: .pending)
        approval = record
        stage = .awaitingApproval
        bump()
        return record
    }

    /// The user decision. Denial ends the task without any write or home
    /// (approval happens before a foreground lease is taken).
    @discardableResult
    mutating func decide(approvalID: UUID, approved: Bool, now: Int64) -> Bool {
        guard var record = approval, record.approvalID == approvalID, record.state == .pending else { return false }
        guard record.bootEpoch == bootEpoch, record.permissionEpoch == permissionEpoch else { return false }
        guard now < record.expiresAtMilliseconds else {
            record.state = .expired
            approval = record
            bump()
            return false
        }
        approval = record
        if approved {
            record.state = .approved
            approval = record
            stage = .approved
        } else {
            record.state = .denied
            approval = record
            outcome = ContinuityOutcome(
                business: .denied, reason: nil, recordedAtMilliseconds: now, recordedBootEpoch: bootEpoch)
            stage = .finished
        }
        bump()
        return true
    }

    /// Approval 60 s one-time window expired or permission epoch changed:
    /// invalidate and end without executing anything.
    @discardableResult
    mutating func revokePermission(now: Int64) -> Bool {
        permissionEpoch += 1
        guard var record = approval else { return false }
        record.state = .invalidated
        approval = record
        bump()
        return true
    }

    // MARK: Approval consumption + write intent

    /// Re-check the approval tuple in one transaction, atomically consume it,
    /// and persist the execution intent. The external write is NOT performed
    /// here; the host may submit only after this returns and the snapshot was
    /// written. Throws without side effects when anything is stale.
    @discardableResult
    mutating func consumeApprovalAndPersistIntent(now: Int64) throws -> ContinuityWriteIntent {
        guard let record = approval else { throw ContinuityError.approvalInvalid }
        guard record.bootEpoch == bootEpoch else { throw ContinuityError.approvalInvalid }
        guard record.permissionEpoch == permissionEpoch else {
            var invalid = record
            invalid.state = .invalidated
            approval = invalid
            bump()
            throw ContinuityError.permissionRevoked
        }
        guard record.state == .approved else {
            throw record.state == .invalidated ? ContinuityError.approvalInvalid : .approvalNotYetDecided
        }
        guard stage == .approved else { throw ContinuityError.wrongStage }
        guard now < record.expiresAtMilliseconds else {
            var expired = record
            expired.state = .expired
            approval = expired
            bump()
            throw ContinuityError.approvalExpired
        }
        var consumed = record
        consumed.state = .consumed
        approval = consumed
        let intent = ContinuityWriteIntent(
            actionID: record.actionID, approvalID: record.approvalID,
            bindingDigest: record.bindingDigest, target: record.target,
            permissionEpoch: record.permissionEpoch, bootEpoch: bootEpoch,
            createdAtMilliseconds: now, state: .intended)
        writeIntent = intent
        tookForegroundLease = true
        stage = .writeIntended
        bump()
        return intent
    }

    /// Host reports that it has started the external submission for the intent
    /// just persisted. Call only once per intent.
    @discardableResult
    mutating func markSubmitted() -> Bool {
        guard var intent = writeIntent, stage == .writeIntended, intent.state == .intended else { return false }
        intent.state = .submitted
        writeIntent = intent
        stage = .writeSubmitted
        bump()
        return true
    }

    // MARK: Readback / finalization

    /// Readback after the write. `committed` is success; `absent` means the
    /// write did not happen (not retried); `unknown` is OUTCOME_UNKNOWN and
    /// needs manual verification. All three begin finalization once.
    @discardableResult
    mutating func applyWriteProbe(_ probe: ContinuityWriteProbe, now: Int64, reason: CoordReason? = nil) -> Bool {
        guard var intent = writeIntent, stage == .writeIntended || stage == .writeSubmitted else { return false }
        guard outcome == nil else { return false }
        switch probe {
        case .committed:
            intent.state = .committed
            outcome = ContinuityOutcome(
                business: .success, reason: reason, recordedAtMilliseconds: now,
                recordedBootEpoch: bootEpoch)
            homeReason = .taskFinished
        case .absent:
            intent.state = .absent
            outcome = ContinuityOutcome(
                business: .notExecuted, reason: reason, recordedAtMilliseconds: now,
                recordedBootEpoch: bootEpoch)
            homeReason = .taskFailed
        case .unknown:
            intent.state = .unknown
            outcome = ContinuityOutcome(
                business: .needsVerification, reason: reason ?? .outcomeUnknown,
                recordedAtMilliseconds: now, recordedBootEpoch: bootEpoch)
            homeReason = .taskFailed
        }
        writeIntent = intent
        stage = .finalizing
        bump()
        return true
    }

    /// End the task without a write when no foreground lease was taken:
    /// ends directly. If a lease was taken (intent existed), the outcome is
    /// recorded and finalization (home once + cleanup) is required.
    @discardableResult
    mutating func fail(reason: CoordReason, business: ContinuityBusinessOutcome = .failed, now: Int64) -> Bool {
        guard stage != .finished, outcome == nil else { return false }
        outcome = ContinuityOutcome(
            business: business, reason: reason, recordedAtMilliseconds: now,
            recordedBootEpoch: bootEpoch)
        if tookForegroundLease {
            homeReason = business == .denied ? .approvalDenied : .taskFailed
            stage = .finalizing
        } else {
            stage = .finished
        }
        bump()
        return true
    }

    /// Old handles this task owns; cleanup applies only to these IDs, never to
    /// the current page.
    @discardableResult
    mutating func addCleanupHandles(_ resourceIDs: [UUID]) -> Int {
        guard stage != .finished else { return 0 }
        var added = 0
        for id in resourceIDs where !cleanup.contains(where: { $0.resourceID == id }) {
            cleanup.append(ContinuityCleanup(resourceID: id, state: .pending))
            added += 1
        }
        if added > 0 { bump() }
        return added
    }

    /// Issue exactly one home request after finalization has begun. Returns
    /// nil if the stage is wrong or a home was already prepared (a retry must
    /// reuse the existing ID and digest, never allocate a new one).
    @discardableResult
    mutating func prepareHomeRequest(
        requestID: UUID,
        targetUI: UUID,
        sessionID: UUID,
        ownerEpoch: UInt64,
        expectedRouteEpoch: UInt64,
        gameEpoch: UInt64?,
        budget: CoordReturnBudget,
        now: Int64
    ) -> ContinuityHome? {
        guard stage == .finalizing, home == nil, tookForegroundLease else { return nil }
        let record = ContinuityHome(
            requestID: requestID, taskID: taskID, targetUI: targetUI, sessionID: sessionID,
            ownerEpoch: ownerEpoch, expectedRouteEpoch: expectedRouteEpoch,
            gameEpoch: gameEpoch, reason: homeReason ?? .taskFinished, budget: budget,
            dispatchedAtMilliseconds: now, deadlineMilliseconds: now + budget.homeMilliseconds,
            state: .requested, reasonCode: nil)
        home = record
        bump()
        return record
    }

    @discardableResult
    mutating func noteHomeVisible(now: Int64) -> Bool {
        guard var record = home, record.state == .requested else { return false }
        record.state = .visible
        home = record
        bump()
        _ = finalizeIfReady(now: now)
        return true
    }

    @discardableResult
    mutating func noteHomeTimedOut(reason: CoordReason = .homeTimeout, now: Int64) -> Bool {
        guard var record = home, record.state == .requested else { return false }
        record.state = .timedOut
        record.reasonCode = reason
        home = record
        bump()
        return true
    }

    @discardableResult
    mutating func noteHomeSuperseded(reason: CoordReason = .staleEpoch, now: Int64) -> Bool {
        guard var record = home, record.state == .requested else { return false }
        record.state = .superseded
        record.reasonCode = reason
        home = record
        bump()
        return true
    }

    @discardableResult
    mutating func recordCleanup(resourceID: UUID, state: ContinuityCleanupState) -> Bool {
        guard let index = cleanup.firstIndex(where: { $0.resourceID == resourceID }) else { return false }
        guard cleanup[index].state != state else { return false }
        cleanup[index].state = state
        bump()
        return true
    }

    /// Finish only when the business outcome is recorded, home is terminal (or
    /// was never required) and every cleanup handle is terminal. Called after
    /// cleanup updates; returns true only on the transition to `.finished`.
    @discardableResult
    mutating func finalizeIfReady(now: Int64) -> Bool {
        guard stage == .finalizing, outcome != nil else { return false }
        let homeSettled: Bool
        if let home {
            homeSettled = home.state.isTerminal
        } else {
            homeSettled = !tookForegroundLease
        }
        guard homeSettled, cleanup.allSatisfy({ $0.state.isTerminal }) else { return false }
        _ = now
        stage = .finished
        bump()
        return true
    }

    // MARK: Restart recovery

    /// Recover from a snapshot under a new boot epoch. Invalidates approvals
    /// from the previous boot, and returns what the host must do (probe the
    /// write, reuse one home request, resume cleanup). Calling with the same
    /// bootEpoch is a no-op.
    @discardableResult
    mutating func recover(afterRestartAt now: Int64, bootEpoch newBootEpoch: UInt64) -> [ContinuityRecoveryDirective] {
        guard newBootEpoch > bootEpoch else { return [] }
        var directives: [ContinuityRecoveryDirective] = []
        if var record = approval, record.bootEpoch != newBootEpoch {
            if record.state != .denied && record.state != .invalidated && record.state != .expired {
                record.state = .invalidated
                directives.append(.invalidateApproval(approvalID: record.approvalID, reason: .approvalInvalid))
            }
            approval = record
        }
        bootEpoch = newBootEpoch
        bump()
        recoveredBootEpoch = newBootEpoch

        switch stage {
        case .finished:
            directives.append(.alreadyFinished)
            return directives
        case .preparing, .awaitingApproval, .approved:
            // Approval never got past consumption: it is invalid on this boot.
            // No foreground lease was taken, so no write and no home request.
            outcome = ContinuityOutcome(
                business: .denied, reason: .approvalInvalid,
                recordedAtMilliseconds: now, recordedBootEpoch: newBootEpoch)
            stage = .finished
            bump()
            directives.append(.noHomeRequired)
            return directives
        case .writeIntended, .writeSubmitted:
            if let intent = writeIntent {
                directives.append(.verifyWrite(actionID: intent.actionID))
            } else {
                outcome = ContinuityOutcome(
                    business: .needsVerification, reason: .outcomeUnknown,
                    recordedAtMilliseconds: now, recordedBootEpoch: newBootEpoch)
                stage = .finalizing
                homeReason = .taskFailed
                bump()
            }
            return directives
        case .finalizing:
            if let home {
                if home.state == .requested {
                    directives.append(.reuseHomeRequest(requestID: home.requestID))
                }
            } else if tookForegroundLease {
                directives.append(.issueHome)
            }
            let pending = pendingCleanupResourceIDs
            if !pending.isEmpty { directives.append(.resumeCleanup(resourceIDs: pending)) }
            return directives
        }
    }

    /// Mark the reused home request as visible when the coordinator already
    /// has a verified result for it (e.g. crash before the local snapshot was
    /// updated). Same request, no new home request.
    @discardableResult
    mutating func adoptVerifiedHomeFromCoordinator(now: Int64) -> Bool {
        guard let home, home.state == .requested else { return false }
        return noteHomeVisible(now: now)
    }
}
