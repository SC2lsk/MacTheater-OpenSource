// SPDX-License-Identifier: GPL-3.0-or-later
//
// D: RFC 0004 §4 / §7 T139. Restart while waiting for approval (before
// consumption), after approval consumption / intent persistence, after an
// external submit before readback, and while cleanup/home finalization is in
// flight. The write is never replayed; old approvals are invalid; home is
// issued at most once and a verified HomeVisible is never repeated.
import Foundation

final class FakeExternalWriter {
    private(set) var submissions: [UUID] = []

    @discardableResult
    func submit(_ intent: ContinuityWriteIntent) -> Bool {
        submissions.append(intent.actionID)
        return true
    }
}

struct TaskHomeHarness {
    let clock: ManualCoordinationClock
    let core: UICoordinationCore
    let ui: UIHandshakeState
    let welcome: CoordWelcome

    init?(clock: ManualCoordinationClock, routeEpoch: UInt64 = 1) {
        self.clock = clock
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration, ownerEpoch: 1)
        let ui = UIHandshakeState(buildID: "task-ui", routeEpoch: routeEpoch)
        guard let connected = connectReadyUI(core, ui) else { return nil }
        self.core = core
        self.ui = ui
        self.welcome = connected.welcome
    }

    /// Dispatch `home` on the coordinator, let the UI accept it and publish a
    /// verified home readback. Returns true only when the coordinator reports
    /// the request returned.
    @discardableResult
    func driveHome(_ home: ContinuityHome, now: Int64) -> Bool {
        let outcome = core.dispatchReturnHome(home.draft)
        guard case .issued(let request) = outcome else { return false }
        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: now) else { return false }
        guard core.receiveAccepted(accepted, connectionID: welcome.connectionID) == .applied else { return false }
        guard let visible = ui.publishHome(requestID: home.requestID, readback: .verified, now: now) else { return false }
        return core.receiveHomeVisible(visible, connectionID: welcome.connectionID) == .applied
    }
}

@main struct TaskContinuityChecks {
    static func main() {
        var c = CheckRunner("task-continuity")
        happyPath(&c)
        restartBeforeConsumption(&c)
        restartAfterConsumptionBeforeSubmit(&c)
        restartAfterExternalCommitBeforeReadback(&c)
        restartDuringCleanup(&c)
        restartAfterCoordinatorHomeBeforeLocalRecord(&c)
        approvalWindowAndPermissionChecks(&c)
        c.finish()
    }

    // MARK: 1. Happy path: one outcome, one home, one cleanup pass

    private static func happyPath(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(1_000)
        guard let harness = TaskHomeHarness(clock: clock) else {
            c.check(false, "task harness")
            return
        }
        let writer = FakeExternalWriter()
        let taskID = UUID(), actionID = UUID()
        var t = TaskContinuity(taskID: taskID, bootEpoch: 1, permissionEpoch: 1)
        guard let approval = t.requestApproval(
            actionID: actionID, bindingDigest: "sha256:action-v1", target: "workspace:demo.txt", now: clock.nowMilliseconds()) else {
            c.check(false, "approval requested")
            return
        }
        c.equal(approval.state, .pending, "approval starts pending")
        c.equal(t.stage, .awaitingApproval, "awaiting approval")
        c.equal(t.tookForegroundLease, false, "approval wait holds no foreground lease")
        c.check(t.decide(approvalID: approval.approvalID, approved: true, now: clock.nowMilliseconds()), "approval approved")
        c.equal(t.stage, .approved, "stage approved")

        guard let intent = try? t.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds()) else {
            c.check(false, "approval consumed and intent persisted")
            return
        }
        c.equal(intent.state, .intended, "intent persisted as intended before external submit")
        c.equal(t.approval?.state, .consumed, "approval atomically consumed")
        c.equal(t.stage, .writeIntended, "stage writeIntended")
        c.equal(t.tookForegroundLease, true, "execution intent takes the foreground lease")
        c.equal(writer.submissions.count, 0, "no external effect before host submits")
        c.check(writer.submit(intent), "fake external writer submits once")
        c.equal(writer.submissions, [actionID], "exactly one external submit")
        c.check(t.markSubmitted(), "submission recorded")
        c.equal(t.stage, .writeSubmitted, "stage writeSubmitted")

        c.check(t.applyWriteProbe(.committed, now: clock.nowMilliseconds()), "committed readback recorded")
        c.equal(t.outcome?.business, .success, "business outcome success")
        c.equal(t.stage, .finalizing, "stage finalizing after readback")
        c.equal(t.homeReason, .taskFinished, "home reason taskFinished")
        c.check(!t.applyWriteProbe(.unknown, now: clock.nowMilliseconds()), "second probe cannot rewrite the outcome")

        let h1 = UUID(), h2 = UUID()
        c.equal(t.addCleanupHandles([h1, h2]), 2, "two old handles registered for cleanup")
        let homeRequestID = UUID()
        guard let home = t.prepareHomeRequest(
            requestID: homeRequestID, targetUI: harness.ui.uiInstanceID,
            sessionID: harness.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, budget: .warm, now: clock.nowMilliseconds()) else {
            c.check(false, "home request prepared once")
            return
        }
        c.equal(t.prepareHomeRequest(
            requestID: UUID(), targetUI: harness.ui.uiInstanceID, sessionID: harness.welcome.sessionID,
            ownerEpoch: 1, expectedRouteEpoch: 2, gameEpoch: nil, budget: .warm,
            now: clock.nowMilliseconds()), nil, "second home request is refused (one per task)")
        c.equal(home.reason, .taskFinished, "home reason carried")
        c.check(harness.driveHome(home, now: clock.nowMilliseconds()), "home verified by coordinator")
        c.equal(harness.core.returnRequestCount, 1, "one ReturnHome record")
        c.equal(harness.core.returnProgress(homeRequestID)?.status, .returned, "coordinator reports returned")

        c.check(t.noteHomeVisible(now: clock.nowMilliseconds()), "home visible recorded")
        c.equal(t.home?.state, .visible, "home state visible")
        c.equal(t.finalizeIfReady(now: clock.nowMilliseconds()), false, "not finished while cleanup pending")
        c.check(t.recordCleanup(resourceID: h1, state: .done), "old handle 1 cleaned")
        c.check(!t.recordCleanup(resourceID: UUID(), state: .done), "unknown handle is not recorded")
        c.equal(t.finalizeIfReady(now: clock.nowMilliseconds()), false, "still finalizing with handle 2 pending")
        c.check(t.recordCleanup(resourceID: h2, state: .done), "old handle 2 cleaned")
        c.equal(t.finalizeIfReady(now: clock.nowMilliseconds()), true, "task finishes exactly once")
        c.equal(t.stage, .finished, "stage finished")
        c.check(!t.finalizeIfReady(now: clock.nowMilliseconds()), "finalizeIfReady is idempotent")
        c.equal(t.outcome?.business, .success, "single business outcome kept")
        c.equal(t.outcome?.recordedBootEpoch, 1, "outcome records the boot epoch")
        c.equal(writer.submissions.count, 1, "still one external submit")
        c.equal(harness.core.returnRequestCount, 1, "still one ReturnHome record")
        c.check(t.stateVersion > 0, "stateVersion advanced")
    }

    // MARK: 2. T139 restart before approval consumption (approved, not consumed)

    private static func restartBeforeConsumption(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(2_000)
        let writer = FakeExternalWriter()
        let taskID = UUID(), actionID = UUID()
        var t = TaskContinuity(taskID: taskID, bootEpoch: 1, permissionEpoch: 1)
        guard let approval = t.requestApproval(
            actionID: actionID, bindingDigest: "sha256:action-v1", target: "workspace:demo.txt", now: clock.nowMilliseconds()),
            t.decide(approvalID: approval.approvalID, approved: true, now: clock.nowMilliseconds()) else {
            c.check(false, "pre-consumption setup")
            return
        }
        guard let snapshot = try? t.encoded(), var recovered = try? TaskContinuity.decode(snapshot) else {
            c.check(false, "pre-consumption snapshot roundtrips")
            return
        }
        clock.advance(100)
        let directives = recovered.recover(afterRestartAt: clock.nowMilliseconds(), bootEpoch: 2)
        c.equal(recovered.stage, .finished, "pre-consumption restart ends without a write")
        c.equal(recovered.approval?.state, .invalidated, "old approval invalidated on restart")
        c.equal(recovered.outcome?.business, .denied, "pre-consumption restart outcome is denied")
        c.equal(recovered.outcome?.reason, .approvalInvalid, "reason APPROVAL_INVALID")
        c.equal(recovered.tookForegroundLease, false, "no foreground lease was taken")
        c.equal(recovered.writeIntent, nil, "no write intent exists")
        c.equal(recovered.home, nil, "no home request for a task that never took a lease")
        c.check(directives.contains(.invalidateApproval(approvalID: approval.approvalID, reason: .approvalInvalid)), "recovery directive invalidates the old approval")
        c.check(directives.contains(.noHomeRequired), "recovery declares no home required")
        c.equal(writer.submissions.count, 0, "no external submit after pre-consumption restart")

        do {
            _ = try recovered.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds())
            c.check(false, "old approval cannot be consumed after restart")
        } catch let error as ContinuityError {
            c.equal(error, .approvalInvalid, "old approval consumption fails APPROVAL_INVALID")
        } catch {
            c.check(false, "unexpected error type")
        }
        c.equal(recovered.writeIntent, nil, "failed consumption leaves no write intent")
        c.equal(writer.submissions.count, 0, "failed consumption produces no external submit")
        let second = recovered.recover(afterRestartAt: clock.nowMilliseconds(), bootEpoch: 3)
        c.equal(second, [.alreadyFinished], "finished task ignores a later restart")
    }

    // MARK: 3. T139 restart after approval consumption, before external submit

    private static func restartAfterConsumptionBeforeSubmit(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(3_000)
        guard let harness = TaskHomeHarness(clock: clock) else {
            c.check(false, "consumed-restart harness")
            return
        }
        let writer = FakeExternalWriter()
        let taskID = UUID(), actionID = UUID()
        var t = TaskContinuity(taskID: taskID, bootEpoch: 1, permissionEpoch: 1)
        guard let approval = t.requestApproval(
            actionID: actionID, bindingDigest: "sha256:action-v1", target: "workspace:demo.txt", now: clock.nowMilliseconds()),
            t.decide(approvalID: approval.approvalID, approved: true, now: clock.nowMilliseconds()),
            let intent = try? t.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds()),
            let snapshot = try? t.encoded(), var recovered = try? TaskContinuity.decode(snapshot) else {
            c.check(false, "consumed-restart setup")
            return
        }
        c.equal(intent.state, .intended, "intent persisted without submission evidence")
        clock.advance(100)
        let directives = recovered.recover(afterRestartAt: clock.nowMilliseconds(), bootEpoch: 2)
        c.check(directives.contains(.verifyWrite(actionID: actionID)), "restart must verify the pending write, not replay it")
        c.check(!directives.contains(.issueHome), "no home before the readback decides the outcome")
        c.equal(recovered.approval?.state, .invalidated, "consumed old approval is invalid on the new boot")
        c.equal(recovered.writeIntent?.state, .intended, "intent state preserved for the probe")
        c.equal(recovered.stage, .writeIntended, "stage waits for the probe")
        c.equal(recovered.outcome, nil, "outcome is not guessed before the probe")
        c.equal(recovered.home, nil, "no home request before the probe")
        c.equal(writer.submissions.count, 0, "recovery did not submit the write")

        // The real world says the write is absent: record it, never retry.
        c.check(recovered.applyWriteProbe(.absent, now: clock.nowMilliseconds(), reason: .approvalInvalid), "absent probe recorded")
        c.equal(recovered.outcome?.business, .notExecuted, "absent probe = notExecuted, not success")
        c.equal(recovered.outcome?.reason, .approvalInvalid, "reason keeps old approval invalid")
        c.equal(recovered.stage, .finalizing, "absent probe enters finalizing (home is still required)")
        c.equal(recovered.writeIntent?.state, .absent, "intent records absent")
        c.equal(writer.submissions.count, 0, "no replay of the unexecuted write")

        let h1 = UUID()
        c.equal(recovered.addCleanupHandles([h1]), 1, "old handle registered")
        let homeID = UUID()
        guard let home = recovered.prepareHomeRequest(
            requestID: homeID, targetUI: harness.ui.uiInstanceID,
            sessionID: harness.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, budget: .warm, now: clock.nowMilliseconds()) else {
            c.check(false, "home prepared after absence probe")
            return
        }
        c.equal(home.reason, .taskFailed, "failure path uses taskFailed home reason")
        c.check(harness.driveHome(home, now: clock.nowMilliseconds()), "home verified once")
        c.check(recovered.noteHomeVisible(now: clock.nowMilliseconds()), "home visible recorded")
        c.check(recovered.recordCleanup(resourceID: h1, state: .done), "old handle cleaned")
        c.check(recovered.finalizeIfReady(now: clock.nowMilliseconds()), "task finishes after cleanup")
        c.equal(writer.submissions.count, 0, "still no external submit after finishing")
        c.equal(harness.core.returnRequestCount, 1, "exactly one home request")
        c.equal(recovered.outcome?.business, .notExecuted, "single outcome remains notExecuted")
    }

    // MARK: 4. T139 restart after external commit, before readback

    private static func restartAfterExternalCommitBeforeReadback(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(4_000)
        guard let harness = TaskHomeHarness(clock: clock) else {
            c.check(false, "commit-restart harness")
            return
        }
        let writer = FakeExternalWriter()
        let taskID = UUID(), actionID = UUID()
        var t = TaskContinuity(taskID: taskID, bootEpoch: 1, permissionEpoch: 1)
        guard let approval = t.requestApproval(
            actionID: actionID, bindingDigest: "sha256:action-v1", target: "workspace:demo.txt", now: clock.nowMilliseconds()),
            t.decide(approvalID: approval.approvalID, approved: true, now: clock.nowMilliseconds()),
            let intent = try? t.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds()) else {
            c.check(false, "commit-restart setup")
            return
        }
        c.check(writer.submit(intent), "external commit happened")
        c.equal(writer.submissions.count, 1, "one external commit")
        c.check(t.markSubmitted(), "submission recorded")
        guard let snapshot = try? t.encoded(), var recovered = try? TaskContinuity.decode(snapshot) else {
            c.check(false, "commit-restart snapshot roundtrips")
            return
        }
        clock.advance(10)
        let directives = recovered.recover(afterRestartAt: clock.nowMilliseconds(), bootEpoch: 2)
        c.check(directives.contains(.verifyWrite(actionID: actionID)), "restart probes the committed write instead of replaying")
        c.equal(recovered.writeIntent?.state, .submitted, "submitted intent preserved for the real readback")
        c.equal(recovered.approval?.state, .invalidated, "old approval invalid after restart")
        c.equal(writer.submissions.count, 1, "no replay on restart")

        c.check(recovered.applyWriteProbe(.committed, now: clock.nowMilliseconds()), "committed probe recorded")
        c.equal(recovered.outcome?.business, .success, "committed probe records success")
        c.equal(recovered.writeIntent?.state, .committed, "intent records committed")
        c.equal(recovered.stage, .finalizing, "finalizing after committed probe")
        c.equal(writer.submissions.count, 1, "still one external commit")

        let h1 = UUID()
        _ = recovered.addCleanupHandles([h1])
        let homeID = UUID()
        guard let home = recovered.prepareHomeRequest(
            requestID: homeID, targetUI: harness.ui.uiInstanceID,
            sessionID: harness.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, budget: .warm, now: clock.nowMilliseconds()) else {
            c.check(false, "home prepared after committed probe")
            return
        }
        c.check(harness.driveHome(home, now: clock.nowMilliseconds()), "home verified after committed probe")
        c.check(recovered.noteHomeVisible(now: clock.nowMilliseconds()), "home visible recorded")
        c.check(recovered.recordCleanup(resourceID: h1, state: .done), "cleanup recorded")
        c.check(recovered.finalizeIfReady(now: clock.nowMilliseconds()), "task finishes with success")
        c.equal(recovered.outcome?.business, .success, "final business outcome success")
        c.equal(writer.submissions.count, 1, "no duplicate write after finishing")
        c.equal(harness.core.returnRequestCount, 1, "one home request")
    }

    // MARK: 5. T139 cleanup interruption after HomeVisible

    private static func restartDuringCleanup(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(5_000)
        guard let harness = TaskHomeHarness(clock: clock) else {
            c.check(false, "cleanup-restart harness")
            return
        }
        let writer = FakeExternalWriter()
        let taskID = UUID(), actionID = UUID()
        var t = TaskContinuity(taskID: taskID, bootEpoch: 1, permissionEpoch: 1)
        guard let approval = t.requestApproval(
            actionID: actionID, bindingDigest: "sha256:action-v1", target: "workspace:demo.txt", now: clock.nowMilliseconds()),
            t.decide(approvalID: approval.approvalID, approved: true, now: clock.nowMilliseconds()),
            let intent = try? t.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds()) else {
            c.check(false, "cleanup-restart setup")
            return
        }
        _ = writer.submit(intent)
        _ = t.markSubmitted()
        _ = t.applyWriteProbe(.committed, now: clock.nowMilliseconds())
        let h1 = UUID(), h2 = UUID()
        _ = t.addCleanupHandles([h1, h2])
        let homeID = UUID()
        guard let home = t.prepareHomeRequest(
            requestID: homeID, targetUI: harness.ui.uiInstanceID,
            sessionID: harness.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, budget: .warm, now: clock.nowMilliseconds()),
            harness.driveHome(home, now: clock.nowMilliseconds()) else {
            c.check(false, "first-run home verified before crash")
            return
        }
        c.check(t.noteHomeVisible(now: clock.nowMilliseconds()), "first-run home visible recorded")
        c.check(t.recordCleanup(resourceID: h1, state: .done), "first old handle already cleaned")
        c.equal(t.stage, .finalizing, "still finalizing with one cleanup pending")
        guard let snapshot = try? t.encoded(), var recovered = try? TaskContinuity.decode(snapshot) else {
            c.check(false, "cleanup-restart snapshot roundtrips")
            return
        }
        clock.advance(100)
        let directives = recovered.recover(afterRestartAt: clock.nowMilliseconds(), bootEpoch: 2)
        c.check(!directives.contains(.issueHome), "restart does not issue a new home")
        let reusesHome = directives.contains(where: { directive in
            if case .reuseHomeRequest = directive { return true }
            return false
        })
        c.check(!reusesHome, "restart must not reuse a home that is already visible")
        c.check(directives.contains(.resumeCleanup(resourceIDs: [h2])), "restart resumes cleanup only for the pending old handle")
        c.equal(recovered.home?.requestID, homeID, "home request ID unchanged across restart")
        c.equal(recovered.home?.state, .visible, "home stays visible after restart")
        c.equal(recovered.outcome?.business, .success, "business outcome unchanged")
        c.equal(writer.submissions.count, 1, "no write replay during cleanup restart")
        c.equal(harness.core.returnRequestCount, 1, "no second ReturnHome after cleanup restart")
        c.equal(recovered.finalizeIfReady(now: clock.nowMilliseconds()), false, "cannot finish while old handle still pending")
        c.check(recovered.recordCleanup(resourceID: h2, state: .done), "resumed old handle cleaned")
        c.equal(recovered.finalizeIfReady(now: clock.nowMilliseconds()), true, "task finishes after cleanup restart")
        c.equal(recovered.home?.state, .visible, "home remains visible after finishing")
        c.equal(writer.submissions.count, 1, "still one external write")
        c.equal(harness.core.returnRequestCount, 1, "still one ReturnHome")
    }

    // MARK: 6. T139 crash after coordinator verified home, before local record

    private static func restartAfterCoordinatorHomeBeforeLocalRecord(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(6_000)
        guard let harness = TaskHomeHarness(clock: clock) else {
            c.check(false, "coordinator-home-restart harness")
            return
        }
        let writer = FakeExternalWriter()
        let taskID = UUID(), actionID = UUID()
        var t = TaskContinuity(taskID: taskID, bootEpoch: 1, permissionEpoch: 1)
        guard let approval = t.requestApproval(
            actionID: actionID, bindingDigest: "sha256:action-v1", target: "workspace:demo.txt", now: clock.nowMilliseconds()),
            t.decide(approvalID: approval.approvalID, approved: true, now: clock.nowMilliseconds()),
            let intent = try? t.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds()) else {
            c.check(false, "coordinator-home-restart setup")
            return
        }
        _ = writer.submit(intent)
        _ = t.markSubmitted()
        _ = t.applyWriteProbe(.committed, now: clock.nowMilliseconds())
        let h1 = UUID()
        _ = t.addCleanupHandles([h1])
        let homeID = UUID()
        guard let home = t.prepareHomeRequest(
            requestID: homeID, targetUI: harness.ui.uiInstanceID,
            sessionID: harness.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, budget: .warm, now: clock.nowMilliseconds()) else {
            c.check(false, "home prepared before coordinator crash window")
            return
        }
        let outcome = harness.core.dispatchReturnHome(home.draft)
        guard case .issued(let request) = outcome,
              case .accepted(let accepted) = harness.ui.receiveReturnHome(request, now: clock.nowMilliseconds()),
              harness.core.receiveAccepted(accepted, connectionID: harness.welcome.connectionID) == .applied,
              let visible = harness.ui.publishHome(requestID: homeID, readback: .verified, now: clock.nowMilliseconds()),
              harness.core.receiveHomeVisible(visible, connectionID: harness.welcome.connectionID) == .applied else {
            c.check(false, "coordinator verified home before local snapshot")
            return
        }
        let cleanup = harness.ui.makeCleanupReport(
            requestID: homeID,
            items: [CoordCleanupItem(resourceID: h1, kind: .player, result: .stopped, elapsedMilliseconds: 100)],
            totalElapsedMilliseconds: 100, now: clock.nowMilliseconds())!
        c.equal(harness.core.receiveCleanupReport(cleanup, connectionID: harness.welcome.connectionID), .applied, "cleanup archived before crash")
        // The task snapshot still says home .requested: the crash hit before
        // noteHomeVisible. The coordinator already reports returned.
        guard let snapshot = try? t.encoded(), var recovered = try? TaskContinuity.decode(snapshot) else {
            c.check(false, "coordinator-home-restart snapshot roundtrips")
            return
        }
        c.equal(recovered.home?.state, .requested, "snapshot is behind the coordinator")
        clock.advance(100)
        let directives = recovered.recover(afterRestartAt: clock.nowMilliseconds(), bootEpoch: 2)
        c.check(directives.contains(.reuseHomeRequest(requestID: homeID)), "restart reuses the same home request ID")
        c.check(directives.contains(.resumeCleanup(resourceIDs: [h1])), "restart resumes cleanup for old handle")
        c.equal(recovered.home?.requestID, homeID, "home ID preserved for idempotent retry")

        guard let recoveredHome = recovered.home else {
            c.check(false, "recovered home exists")
            return
        }
        switch harness.core.dispatchReturnHome(recoveredHome.draft) {
        case .knownProgress(let known, let progress):
            c.equal(known.requestID, homeID, "retry uses the same request ID")
            c.equal(progress.status, .returned, "coordinator already has verified home")
            c.equal(progress.cleanupReported, true, "coordinator already archived cleanup")
        default:
            c.check(false, "retry of a returned request returns known progress")
        }
        c.equal(harness.core.returnRequestCount, 1, "known-progress retry creates no second ReturnHome record")
        c.equal(harness.core.returnRecord(homeID)?.cleanupReport?.items.count, 1, "cleanup archive not duplicated")
        c.equal(harness.ui.cleanupPublicationCount, 1, "UI cleanup generated once")

        c.check(recovered.adoptVerifiedHomeFromCoordinator(now: clock.nowMilliseconds()), "adopts the coordinator's verified home")
        c.equal(recovered.home?.state, .visible, "home visible after adoption")
        c.check(recovered.recordCleanup(resourceID: h1, state: .done), "old handle cleaned after restart")
        c.check(recovered.finalizeIfReady(now: clock.nowMilliseconds()), "task finishes after adopting verified home")
        c.equal(writer.submissions.count, 1, "external write never replayed")
        c.equal(harness.core.returnRequestCount, 1, "no duplicate home across crash + retry")
    }

    // MARK: 7. Approval window / permission / denial without lease

    private static func approvalWindowAndPermissionChecks(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(7_000)

        // Approval expires after 60 s.
        var expired = TaskContinuity(taskID: UUID(), bootEpoch: 1, permissionEpoch: 1)
        guard let expApproval = expired.requestApproval(
            actionID: UUID(), bindingDigest: "d", target: "t", now: clock.nowMilliseconds()),
            expired.decide(approvalID: expApproval.approvalID, approved: true, now: clock.nowMilliseconds()) else {
            c.check(false, "expiry approval setup")
            return
        }
        clock.advance(60_000)
        do {
            _ = try expired.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds())
            c.check(false, "expired approval cannot be consumed")
        } catch let error as ContinuityError {
            c.equal(error, .approvalExpired, "approval window is 60 s")
        } catch { c.check(false, "unexpected expiry error") }
        c.equal(expired.approval?.state, .expired, "expired approval marked")
        c.equal(expired.writeIntent, nil, "expired approval leaves no intent")
        c.equal(expired.home, nil, "expired approval needs no home")

        // Permission epoch change invalidates the approval before consumption.
        var revoked = TaskContinuity(taskID: UUID(), bootEpoch: 1, permissionEpoch: 1)
        guard let revApproval = revoked.requestApproval(
            actionID: UUID(), bindingDigest: "d", target: "t", now: clock.nowMilliseconds()),
            revoked.decide(approvalID: revApproval.approvalID, approved: true, now: clock.nowMilliseconds()) else {
            c.check(false, "revoked approval setup")
            return
        }
        c.check(revoked.revokePermission(now: clock.nowMilliseconds()), "permission epoch bumped")
        do {
            _ = try revoked.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds())
            c.check(false, "revoked permission blocks approval consumption")
        } catch let error as ContinuityError {
            c.equal(error, .permissionRevoked, "permission revocation reported")
        } catch { c.check(false, "unexpected permission error") }
        c.equal(revoked.approval?.state, .invalidated, "revoked approval invalidated")
        c.equal(revoked.writeIntent, nil, "revoked permission leaves no intent")

        // Denial ends without write or home.
        var denied = TaskContinuity(taskID: UUID(), bootEpoch: 1, permissionEpoch: 1)
        guard let deniedApproval = denied.requestApproval(
            actionID: UUID(), bindingDigest: "d", target: "t", now: clock.nowMilliseconds()) else {
            c.check(false, "denial setup")
            return
        }
        c.check(denied.decide(approvalID: deniedApproval.approvalID, approved: false, now: clock.nowMilliseconds()), "denied decision accepted")
        c.equal(denied.approval?.state, .denied, "approval denied")
        c.equal(denied.stage, .finished, "denial ends the task")
        c.equal(denied.outcome?.business, .denied, "business outcome denied")
        c.equal(denied.home, nil, "denial issued no home")
        c.equal(denied.tookForegroundLease, false, "denial never took a foreground lease")

        // A consumed+intent task that fails after taking the lease requires home.
        var leaseFailed = TaskContinuity(taskID: UUID(), bootEpoch: 1, permissionEpoch: 1)
        guard let lfApproval = leaseFailed.requestApproval(
            actionID: UUID(), bindingDigest: "d", target: "t", now: clock.nowMilliseconds()),
            leaseFailed.decide(approvalID: lfApproval.approvalID, approved: true, now: clock.nowMilliseconds()),
            (try? leaseFailed.consumeApprovalAndPersistIntent(now: clock.nowMilliseconds())) != nil else {
            c.check(false, "lease-failed setup")
            return
        }
        c.check(leaseFailed.fail(reason: .outcomeUnknown, business: .needsVerification, now: clock.nowMilliseconds()), "post-lease failure recorded")
        c.equal(leaseFailed.stage, .finalizing, "post-lease failure still needs finalization/home")
        c.equal(leaseFailed.outcome?.business, .needsVerification, "post-lease failure outcome kept")
        c.equal(leaseFailed.homeReason, .taskFailed, "post-lease failure home reason")
        c.equal(leaseFailed.outcome?.reason, .outcomeUnknown, "OUTCOME_UNKNOWN recorded")
    }
}
