// SPDX-License-Identifier: GPL-3.0-or-later
//
// A: RFC 0004 §3 UI registration + return-home protocol v1, on a fake clock.
// Covers hello/welcome/ready gating, version + capability intersection,
// replacement/reconnect, dedupe/retry, out-of-order receipts, stale receipts,
// readback gating, cleanup independence and the four default budgets.
import Foundation

@main struct RegistrationChecks {
    static func main() {
        var c = CheckRunner("registration")
        handshakeGates(&c)
        acceptedIsNotSuccess(&c)
        outOfOrderAndCleanupIndependence(&c)
        homeEvidenceGating(&c)
        staleReceipts(&c)
        dedupeAndRetry(&c)
        deadlines(&c)
        connectionReplacementAndOwnerEpoch(&c)
        multipleUIsAndCrossSession(&c)
        welcomeGameState(&c)
        uiSideRejections(&c)
        c.finish()
    }

    private static func rejectReason(_ result: CoordConnectResult) -> CoordReason? {
        if case .rejected(let reject) = result { return reject.reason }
        return nil
    }

    // MARK: 1. Handshake gates

    private static func handshakeGates(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(10_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration, ownerEpoch: 3)
        let peer = TestFixtures.peer()

        var hello = CoordHello(
            protocolMajor: 2, protocolMinor: 0, buildID: "build-1",
            uiInstanceID: UUID(), capabilities: [.homeReadback], routeEpoch: 1, launchTicket: nil)
        c.equal(rejectReason(core.connect(hello, peer: peer)), .protocolMismatch, "major mismatch rejected")
        hello.protocolMajor = 1

        c.equal(rejectReason(core.connect(hello, peer: TestFixtures.peer(userID: 999))), .peerDenied, "other user denied")
        c.equal(rejectReason(core.connect(hello, peer: TestFixtures.peer(loginSession: 8))), .peerDenied, "other login session denied")
        c.equal(rejectReason(core.connect(hello, peer: TestFixtures.peer(signing: "store-signed"))), .peerDenied, "other signing identity denied")
        c.equal(rejectReason(core.connect(hello, peer: TestFixtures.peer(executable: "/tmp/other-ui"))), .peerDenied, "other executable identity denied")
        var strict = TestFixtures.configuration
        strict.allowedChannels = [.development]
        let strictCore = UICoordinationCore(clock: clock, configuration: strict)
        c.equal(rejectReason(strictCore.connect(hello, peer: TestFixtures.peer(channel: .release))), .peerDenied, "other channel denied")
        c.check(core.allConnectionViews().isEmpty, "rejected handshakes install no connection")

        // Minor version is the intersection: supported 0...2, UI announced 1.
        let ui1 = UIHandshakeState(
            buildID: "build-1", capabilities: [.homeReadback, .cleanupReport, .coldStart],
            routeEpoch: 3, protocolMinor: 1)
        guard case .welcome(let welcome1) = core.connect(ui1.makeHello(), peer: peer) else {
            c.check(false, "UI minor 1 connects")
            return
        }
        c.equal(welcome1.negotiatedProtocol, CoordProtocolVersion(major: 1, minor: 1), "minor 1 negotiated from range 0...2")
        c.equal(welcome1.grantedCapabilities, [.homeReadback, .cleanupReport], "granted = supported ∩ offered")
        c.equal(welcome1.ownerEpoch, 3, "Welcome carries ownerEpoch")
        c.equal(welcome1.displayAllowed, true, "idle game state allows display")

        let uiHigh = UIHandshakeState(buildID: "build-1", routeEpoch: 1, protocolMinor: 9)
        guard case .welcome(let welcomeHigh) = core.connect(uiHigh.makeHello(), peer: peer) else {
            c.check(false, "UI minor 9 connects")
            return
        }
        c.equal(welcomeHigh.negotiatedProtocol, CoordProtocolVersion(major: 1, minor: 2), "minor above range clamps to supported max")
        c.check(uiHigh.receiveWelcome(welcomeHigh), "UI accepts a lower negotiated minor")

        var narrow = TestFixtures.configuration
        narrow.protocolMinorRange = 2...3
        let narrowCore = UICoordinationCore(clock: clock, configuration: narrow)
        let uiLow = UIHandshakeState(buildID: "build-1", routeEpoch: 1, protocolMinor: 1)
        c.equal(rejectReason(narrowCore.connect(uiLow.makeHello(), peer: peer)), .protocolMismatch, "minor below supported range rejected")

        // Ready is the only point after which foreground dispatch is allowed.
        guard ui1.receiveWelcome(welcome1) else {
            c.check(false, "UI1 accepts Welcome")
            return
        }
        c.equal(ui1.sessionID, welcome1.sessionID, "UI accepted the Welcome session")
        let draftBeforeReady = CoordReturnDraft(
            requestID: UUID(), taskID: UUID(), targetUI: ui1.uiInstanceID,
            sessionID: welcome1.sessionID, ownerEpoch: 3, expectedRouteEpoch: ui1.routeEpoch + 1,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        c.equal(core.dispatchReturnHome(draftBeforeReady), .rejected(.uiUnavailable), "dispatch before Ready refused")
        let wrongReady = CoordReady(
            sessionID: UUID(), uiInstanceID: ui1.uiInstanceID, routeEpoch: ui1.routeEpoch,
            windowState: .front, interactive: true)
        c.equal(core.receiveReady(wrongReady, connectionID: welcome1.connectionID), .dropped(.staleEpoch), "Ready with wrong session dropped")
        c.equal(core.connectionView(for: ui1.uiInstanceID)?.isReady, false, "wrong Ready leaves connection unready")
        c.equal(ui1.markReady(window: .absent, interactive: true), nil, "UI refuses Ready for an uninitialised window")
        guard let ready1 = ui1.markReady(window: .front, interactive: true) else {
            c.check(false, "UI1 emits Ready")
            return
        }
        c.equal(core.receiveReady(ready1, connectionID: welcome1.connectionID), .applied, "Ready applied after Welcome")
        c.equal(core.connectionView(for: ui1.uiInstanceID)?.isReady, true, "connection becomes Ready")
        c.equal(core.receiveReady(ready1, connectionID: welcome1.connectionID), .duplicateIgnored, "duplicate Ready ignored")
        let draftAfterReady = CoordReturnDraft(
            requestID: UUID(), taskID: UUID(), targetUI: ui1.uiInstanceID,
            sessionID: welcome1.sessionID, ownerEpoch: 3, expectedRouteEpoch: ui1.routeEpoch + 1,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        if case .issued = core.dispatchReturnHome(draftAfterReady) {
            c.check(true, "dispatch allowed after Ready")
        } else {
            c.check(false, "dispatch allowed after Ready")
        }
    }

    // MARK: 2. Accepted is not success; readback succeeds; late receipt dropped

    private static func acceptedIsNotSuccess(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(20_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 5)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "happy path handshake")
            return
        }
        let cid = connected.welcome.connectionID
        let taskID = UUID(), requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: taskID, targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 6,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "ReturnHome issued")
            return
        }
        c.equal(request.deadlineMilliseconds, clock.nowMilliseconds() + 2_000, "warm home deadline = issuedAt + 2 s")
        c.equal(request.remainingMilliseconds, 2_000, "warm request carries the full remaining budget")
        c.equal(request.digest, draft.digest, "request digest matches draft")
        c.equal(request.ownerEpoch, 1, "request carries ownerEpoch")

        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts ReturnHome")
            return
        }
        c.equal(accepted.routeEpoch, 5, "Accepted echoes the source route epoch")
        c.equal(core.receiveAccepted(accepted, connectionID: cid), .applied, "Accepted receipt applied")
        c.equal(core.returnRecord(requestID)?.accepted, true, "record has Accepted")
        c.equal(core.returnProgress(requestID)?.status, .pending, "Accepted alone is not success")
        c.check(core.returnRecord(requestID)?.homeState == .pending, "home state still pending after Accepted")

        clock.advance(2_001)
        core.tick()
        c.equal(core.returnProgress(requestID)?.status, .timedOut(.homeTimeout), "Accepted then no readback times out HOME_TIMEOUT")
        let late = makeHomeVisible(request)
        c.equal(core.receiveHomeVisible(late, connectionID: cid), .dropped(.homeTimeout), "late HomeVisible after deadline dropped")
        c.check(core.returnRecord(requestID)?.homeEvidence.isEmpty == true, "late evidence was not archived")
        c.equal(core.returnProgress(requestID)?.status, .timedOut(.homeTimeout), "late receipt leaves timed-out status")

        // The UI is still at route 5 because no home was published. A new
        // request (new ID, same semantics) must prove HomeVisible readback.
        let requestID2 = UUID()
        let draft2 = CoordReturnDraft(
            requestID: requestID2, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 6,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request2) = core.dispatchReturnHome(draft2) else {
            c.check(false, "second ReturnHome issued")
            return
        }
        guard case .accepted = ui.receiveReturnHome(request2, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts second ReturnHome")
            return
        }
        guard let visible = ui.publishHome(requestID: requestID2, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "UI publishes home readback")
            return
        }
        c.equal(visible.verified, true, "readback verifies home visible/interactive/front/no overlay")
        c.equal(core.receiveHomeVisible(visible, connectionID: cid), .applied, "verified HomeVisible applied")
        c.equal(core.returnProgress(requestID2)?.status, .returned, "verified HomeVisible is success")
        c.equal(core.connectionView(for: ui.uiInstanceID)?.routeEpoch, 6, "home readback advances connection route epoch")
        c.equal(core.receiveHomeVisible(visible, connectionID: cid), .duplicateIgnored, "duplicate HomeVisible ignored")
        c.equal(core.returnRecord(requestID2)?.homeEvidence.count, 1, "duplicate readback archived once")

        c.equal(ui.acceptedCount, 2, "UI accepted exactly two requests")
        c.equal(ui.cleanupPublicationCount, 0, "no cleanup produced yet")
        let player = UUID(), browser = UUID()
        let cleanup = ui.makeCleanupReport(
            requestID: requestID2,
            items: [
                CoordCleanupItem(resourceID: player, kind: .player, result: .stopped, elapsedMilliseconds: 120),
                CoordCleanupItem(resourceID: browser, kind: .browser, result: .stopped, elapsedMilliseconds: 80),
            ],
            totalElapsedMilliseconds: 180, now: clock.nowMilliseconds())!
        c.equal(core.receiveCleanupReport(cleanup, connectionID: cid), .applied, "CleanupResult archived independently after success")
        c.equal(core.returnProgress(requestID2)?.status, .returned, "cleanup does not change home status")
        c.equal(core.returnRecord(requestID2)?.cleanupReport?.items.count, 2, "both cleanup items archived")
        c.equal(core.receiveCleanupReport(cleanup, connectionID: cid), .duplicateIgnored, "duplicate CleanupResult ignored")
        c.equal(ui.cleanupPublicationCount, 1, "UI produced one cleanup report")
        _ = ui.makeCleanupReport(requestID: requestID2, items: [], totalElapsedMilliseconds: 0, now: clock.nowMilliseconds())
        c.equal(ui.cleanupPublicationCount, 1, "duplicate cleanup generation is idempotent")
    }

    // MARK: 3. Out-of-order receipts + cleanup independence

    private static func outOfOrderAndCleanupIndependence(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(30_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 3)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "out-of-order handshake")
            return
        }
        let cid = connected.welcome.connectionID
        let requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 4,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "out-of-order request issued")
            return
        }
        guard case .accepted = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts out-of-order request")
            return
        }

        // CleanupResult arrives first, while Accepted was not delivered yet.
        let player = UUID()
        guard let cleanup = ui.makeCleanupReport(
            requestID: requestID,
            items: [CoordCleanupItem(resourceID: player, kind: .player, result: .stillActive, elapsedMilliseconds: 300)],
            totalElapsedMilliseconds: 300, now: clock.nowMilliseconds()) else {
            c.check(false, "cleanup report generated")
            return
        }
        c.equal(core.receiveCleanupReport(cleanup, connectionID: cid), .applied, "cleanup before Accepted is archived")
        c.equal(core.returnProgress(requestID)?.cleanupReported, true, "cleanup reported while home pending")
        c.equal(core.returnProgress(requestID)?.mediaStillActive, true, "still-active player is a separate warning")
        c.equal(core.returnProgress(requestID)?.status, .pending, "cleanup does not imply home success")
        c.check(core.returnRecord(requestID)?.warnings.contains(.mediaStillActive) == true, "MEDIA_STILL_ACTIVE recorded independently")

        // HomeVisible arrives before Accepted (network reorder).
        guard let visible = ui.publishHome(requestID: requestID, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "home readback generated")
            return
        }
        c.equal(core.receiveHomeVisible(visible, connectionID: cid), .applied, "HomeVisible before Accepted applied")
        c.equal(core.returnProgress(requestID)?.status, .returned, "HomeVisible resolves the request without Accepted")
        c.equal(core.returnProgress(requestID)?.mediaStillActive, true, "home success does not rewrite media-still-active warning")
        c.check(core.returnRecord(requestID)?.cleanupReport != nil, "cleanup archive survives home success")

        guard case .duplicateAccepted(let accepted) = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "duplicate UI request returns duplicateAccepted")
            return
        }
        c.equal(core.receiveAccepted(accepted, connectionID: cid), .duplicateIgnored, "Accepted arriving after HomeVisible is ignored")
        c.equal(core.returnProgress(requestID)?.status, .returned, "late Accepted does not alter success")
        c.equal(core.receiveCleanupReport(cleanup, connectionID: cid), .duplicateIgnored, "duplicate cleanup after success ignored")
        c.equal(core.returnRecord(requestID)?.cleanupReport?.items.first?.resourceID, player, "cleanup archive is unchanged")

        // An unrelated request ID never joins this record.
        let stray = makeCleanupReport(
            makeReturnHome(taskID: UUID(), ownerEpoch: 1, sessionID: connected.welcome.sessionID,
                           targetUI: ui.uiInstanceID, expectedRouteEpoch: 4, deadlineMilliseconds: clock.nowMilliseconds() + 2_000),
            items: [])
        c.equal(core.receiveCleanupReport(stray, connectionID: cid), .dropped(.staleEpoch), "cleanup for unknown request dropped")
    }

    // MARK: 4. HomeVisible evidence gating

    private static func homeEvidenceGating(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(40_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 2)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "evidence handshake")
            return
        }
        let cid = connected.welcome.connectionID
        let requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 3,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "evidence request issued")
            return
        }
        guard case .accepted = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "evidence request accepted")
            return
        }

        let bad: [(CoordHomeVisible, String)] = [
            (makeHomeVisible(request, homeVisible: false), "homeVisible=false is not success"),
            (makeHomeVisible(request, interactive: false), "interactive=false is not success"),
            (makeHomeVisible(request, windowIsFront: false), "window not front is not success"),
            (makeHomeVisible(request, interactive: false, blockingOverlay: true), "blocking overlay is not success"),
        ]
        for (index, item) in bad.enumerated() {
            c.equal(core.receiveHomeVisible(item.0, connectionID: cid), .applied, "unverified evidence #\(index + 1) archived")
            c.equal(core.returnProgress(requestID)?.status, .pending, "unverified evidence #\(index + 1) keeps pending")
        }
        c.equal(core.returnRecord(requestID)?.homeEvidence.count, 4, "all four unverified readbacks archived")
        c.equal(core.connectionView(for: ui.uiInstanceID)?.windowState, .blocked, "blocking overlay reflected in connection window state")

        let good = makeHomeVisible(request, observedAtMilliseconds: clock.nowMilliseconds())
        c.equal(core.receiveHomeVisible(good, connectionID: cid), .applied, "clean readback applied after blocked evidence")
        c.equal(core.returnProgress(requestID)?.status, .returned, "only the complete readback is success")
        c.equal(core.returnRecord(requestID)?.homeEvidence.count, 5, "successful evidence also archived")
        c.equal(core.connectionView(for: ui.uiInstanceID)?.windowState, .key, "interactive front window recorded")
    }

    // MARK: 5. Stale receipts and connection replacement

    private static func staleReceipts(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(50_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "stale receipt handshake")
            return
        }
        let cid = connected.welcome.connectionID
        let otherUI = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard let otherConnected = connectReadyUI(core, otherUI) else {
            c.check(false, "second UI handshake")
            return
        }
        let otherCID = otherConnected.welcome.connectionID

        let requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "stale receipt request issued")
            return
        }
        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts stale-receipt request")
            return
        }

        var wrongInstance = accepted
        wrongInstance.uiInstanceID = UUID()
        c.equal(core.receiveAccepted(wrongInstance, connectionID: cid), .dropped(.targetChanged), "Accepted from a wrong instance dropped")

        // A different UI's current connection cannot deliver this request's receipt.
        c.equal(core.receiveAccepted(accepted, connectionID: otherCID), .dropped(.targetChanged), "Accepted on another UI's connection dropped")

        var wrongOwner = accepted
        wrongOwner.ownerEpoch = 99
        c.equal(core.receiveAccepted(wrongOwner, connectionID: cid), .dropped(.staleEpoch), "Accepted with wrong ownerEpoch dropped")

        var wrongGame = accepted
        wrongGame.gameEpoch = 7
        c.equal(core.receiveAccepted(wrongGame, connectionID: cid), .dropped(.targetChanged), "Accepted with wrong gameEpoch dropped")

        var wrongRoute = accepted
        wrongRoute.routeEpoch = 2
        c.equal(core.receiveAccepted(wrongRoute, connectionID: cid), .dropped(.targetChanged), "Accepted with wrong routeEpoch dropped")

        c.equal(core.returnRecord(requestID)?.accepted, false, "no dropped Accepted changed record")
        c.equal(core.returnRecord(requestID)?.droppedReceipts.count, 5, "all five dropped receipts are logged")

        c.equal(core.receiveAccepted(accepted, connectionID: cid), .applied, "correct Accepted applied after drops")

        // HomeVisible identity/epoch checks. None of these may touch the record.
        let unknown = makeReturnHome(
            taskID: UUID(), ownerEpoch: 1, sessionID: connected.welcome.sessionID,
            targetUI: ui.uiInstanceID, expectedRouteEpoch: 2,
            deadlineMilliseconds: clock.nowMilliseconds() + 2_000)
        c.equal(core.receiveHomeVisible(makeHomeVisible(unknown), connectionID: cid), .dropped(.staleEpoch), "HomeVisible for unknown request dropped")
        c.equal(core.receiveHomeVisible(makeHomeVisible(request, routeEpoch: 3), connectionID: cid), .dropped(.targetChanged), "HomeVisible with wrong routeEpoch dropped")
        c.equal(core.receiveHomeVisible(makeHomeVisible(request, gameEpoch: 5), connectionID: cid), .dropped(.targetChanged), "HomeVisible with wrong gameEpoch dropped")
        c.equal(core.receiveHomeVisible(makeHomeVisible(request, uiInstanceID: UUID()), connectionID: cid), .dropped(.targetChanged), "HomeVisible from wrong instance dropped")
        c.equal(core.returnProgress(requestID)?.status, .pending, "stale HomeVisible does not complete the request")
        c.check(core.returnRecord(requestID)?.homeEvidence.isEmpty == true, "stale HomeVisible not archived")

        // Reconnect the same UI instance: the old connection is replaced and
        // its queued request becomes stale.
        ui.prepareReconnect()
        guard case .welcome(let welcome2) = core.connect(ui.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "same instance reconnect")
            return
        }
        c.check(welcome2.connectionID != cid, "reconnect gets a new connection ID")
        c.check(welcome2.sessionID != connected.welcome.sessionID, "reconnect gets a new session")
        c.equal(core.returnProgress(requestID)?.status, .superseded(.staleEpoch), "old-session request superseded on replacement")
        c.equal(core.allConnectionViews().filter { $0.uiInstanceID == ui.uiInstanceID }.count, 1, "only one live connection per instance")
        c.equal(core.receiveAccepted(accepted, connectionID: cid), .dropped(.staleEpoch), "receipt on the replaced connection dropped")
        c.equal(core.receiveHomeVisible(makeHomeVisible(request), connectionID: cid), .dropped(.staleEpoch), "HomeVisible on the replaced connection dropped")
        c.check(ui.receiveWelcome(welcome2), "UI accepts reconnect Welcome")
        guard let ready2 = ui.markReady(window: .front, interactive: true) else {
            c.check(false, "reconnected UI emits Ready")
            return
        }
        c.equal(core.receiveReady(ready2, connectionID: welcome2.connectionID), .applied, "reconnected Ready applied")

        let requestID2 = UUID()
        let draft2 = CoordReturnDraft(
            requestID: requestID2, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: welcome2.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request2) = core.dispatchReturnHome(draft2) else {
            c.check(false, "new request after re-handshake issued")
            return
        }
        guard case .accepted = ui.receiveReturnHome(request2, now: clock.nowMilliseconds()),
              let visible2 = ui.publishHome(requestID: requestID2, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "reconnected UI returns home")
            return
        }
        c.equal(core.receiveHomeVisible(visible2, connectionID: welcome2.connectionID), .applied, "reconnected HomeVisible applied")
        c.equal(core.returnProgress(requestID2)?.status, .returned, "new-session request returns home")
        c.equal(core.returnProgress(requestID)?.status, .superseded(.staleEpoch), "old superseded request stays superseded")
    }

    // MARK: 6. Dedupe / retry / conflict

    private static func dedupeAndRetry(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(60_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 4)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "dedupe handshake")
            return
        }
        let cid = connected.welcome.connectionID
        let requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 5,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "dedupe request issued")
            return
        }
        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts dedupe request")
            return
        }
        c.equal(core.receiveAccepted(accepted, connectionID: cid), .applied, "dedupe request Accepted delivered")
        let cleanup = ui.makeCleanupReport(
            requestID: requestID,
            items: [CoordCleanupItem(resourceID: UUID(), kind: .browser, result: .stopped, elapsedMilliseconds: 50)],
            totalElapsedMilliseconds: 50, now: clock.nowMilliseconds())!
        c.equal(core.receiveCleanupReport(cleanup, connectionID: cid), .applied, "cleanup delivered before retry")

        clock.advance(1_000)
        switch core.dispatchReturnHome(draft) {
        case .knownProgress(let known, let progress):
            c.equal(known.deadlineMilliseconds, request.deadlineMilliseconds, "retry returns the original deadline")
            c.equal(progress.remainingMilliseconds, 1_000, "known progress reports reduced remaining time")
            c.equal(progress.status, .pending, "known progress is still pending")
            c.equal(progress.cleanupReported, true, "known progress includes archived cleanup")
            c.equal(progress.accepted, true, "known progress reports Accepted")
        default:
            c.check(false, "same ID + same digest returns known progress")
        }
        c.equal(core.returnRequestCount, 1, "retry created no second request record")
        c.equal(core.returnRecord(requestID)?.request.deadlineMilliseconds, request.deadlineMilliseconds, "retry did not refresh stored deadline")
        c.equal(core.returnRecord(requestID)?.cleanupReport?.items.count, 1, "retry did not duplicate archived cleanup")
        c.equal(ui.acceptedCount, 1, "UI accepted the request once")
        c.equal(ui.cleanupPublicationCount, 1, "UI generated cleanup once")

        // Retry at +1000 must not move the +2000 deadline.
        clock.advance(1_001)
        core.tick()
        c.equal(core.returnProgress(requestID)?.status, .timedOut(.homeTimeout), "retry did not extend the total budget")
        switch core.dispatchReturnHome(draft) {
        case .knownProgress(_, let progress):
            c.equal(progress.status, .timedOut(.homeTimeout), "known progress after timeout reports timed out")
        default:
            c.check(false, "retry after timeout still reports known progress")
        }
        c.equal(core.returnRequestCount, 1, "terminal retry still creates no new record")

        // Same ID with a different summary: conflict, original untouched.
        let requestID2 = UUID()
        let taskID2 = UUID()
        let draft2 = CoordReturnDraft(
            requestID: requestID2, taskID: taskID2, targetUI: ui.uiInstanceID,
            sessionID: connected.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 5,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request2) = core.dispatchReturnHome(draft2) else {
            c.check(false, "second dedupe request issued")
            return
        }
        var conflicting = draft2
        conflicting.taskID = UUID()
        switch core.dispatchReturnHome(conflicting) {
        case .conflict(let id, let existingDigest):
            c.equal(id, requestID2, "conflict is reported for the reused request ID")
            c.equal(existingDigest, request2.digest, "conflict exposes the existing digest")
        default:
            c.check(false, "same ID + different digest is a conflict")
        }
        c.equal(core.returnRecord(requestID2)?.digest, request2.digest, "conflict left the original record untouched")
        c.equal(core.returnRequestCount, 2, "conflict created no third record")
        switch core.dispatchReturnHome(draft2) {
        case .knownProgress(_, let progress):
            c.equal(progress.status, .pending, "original reference still retries after a conflict")
        default:
            c.check(false, "original reference retries after a conflict")
        }

        // UI side: same ID + same digest re-acks without repeating cleanup.
        guard case .accepted(let accepted2) = ui.receiveReturnHome(request2, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts second request")
            return
        }
        c.equal(core.receiveAccepted(accepted2, connectionID: cid), .applied, "second Accepted delivered")
        guard case .duplicateAccepted = ui.receiveReturnHome(request2, now: clock.nowMilliseconds()) else {
            c.check(false, "duplicate ReturnHome gets duplicateAccepted")
            return
        }
        c.equal(ui.acceptedCount, 2, "duplicate ReturnHome did not increase accepted count")
        c.equal(ui.duplicateAcceptedCount, 1, "duplicate ReturnHome counted once")
        c.equal(ui.cleanupPublicationCount, 1, "duplicate ReturnHome did not trigger cleanup")

        var altered = request2
        altered.taskID = UUID()
        altered.digest = CoordReturnDigest.make(
            taskID: altered.taskID, ownerEpoch: altered.ownerEpoch, sessionID: altered.sessionID,
            targetUI: altered.targetUI, expectedRouteEpoch: altered.expectedRouteEpoch,
            gameEpoch: altered.gameEpoch, reason: altered.reason)
        c.equal(ui.receiveReturnHome(altered, now: clock.nowMilliseconds()), .rejected(.requestConflict), "UI rejects same ID with different digest")
        c.equal(ui.rejectedRequestCount, 1, "UI conflict counted")
        c.equal(core.receiveAccepted(accepted2, connectionID: cid), .duplicateIgnored, "duplicate Accepted ignored by coordinator")
        c.equal(core.returnProgress(requestID2)?.duplicateReceiptCount, 1, "duplicate receipt counted")
    }

    // MARK: 7. Default budgets

    private static func deadlines(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(70_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "deadline handshake")
            return
        }
        let cid = connected.welcome.connectionID
        func issue(_ budget: CoordReturnBudget, expected: UInt64, reason: CoordReturnReason = .taskFinished) -> CoordReturnHome? {
            let draft = CoordReturnDraft(
                requestID: UUID(), taskID: UUID(), targetUI: ui.uiInstanceID,
                sessionID: connected.welcome.sessionID, ownerEpoch: 1,
                expectedRouteEpoch: expected, gameEpoch: nil, reason: reason, budget: budget)
            if case .issued(let request) = core.dispatchReturnHome(draft) { return request }
            return nil
        }

        // Accept 500 ms: expire, but home evidence may still arrive until the
        // total deadline; without it the terminal reason is ACCEPT_TIMEOUT.
        guard let acceptRequest = issue(.warm, expected: 2) else {
            c.check(false, "accept-timeout request issued")
            return
        }
        clock.advance(499)
        core.tick()
        c.equal(core.returnProgress(acceptRequest.requestID)?.acceptExpired, false, "accept still valid at 499 ms")
        clock.advance(1)
        core.tick()
        c.equal(core.returnProgress(acceptRequest.requestID)?.acceptExpired, true, "accept expires at 500 ms")
        c.equal(core.returnProgress(acceptRequest.requestID)?.status, .pending, "accept expiry alone does not end the total home budget")
        c.check(core.returnRecord(acceptRequest.requestID)?.warnings.contains(.acceptTimeout) == true, "ACCEPT_TIMEOUT warning recorded")
        clock.advance(1_500)
        core.tick()
        c.equal(core.returnProgress(acceptRequest.requestID)?.status, .timedOut(.acceptTimeout), "unaccepted request ends ACCEPT_TIMEOUT at total deadline")
        let lateAccepted = CoordAccepted(
            requestID: acceptRequest.requestID, uiInstanceID: ui.uiInstanceID, ownerEpoch: 1,
            routeEpoch: 1, gameEpoch: nil, acceptedAtMilliseconds: clock.nowMilliseconds())
        c.equal(core.receiveAccepted(lateAccepted, connectionID: cid), .dropped(.acceptTimeout), "very late Accepted dropped")
        _ = acceptRequest

        // Warm: 2 s from issue, accepted early.
        guard let warm = issue(.warm, expected: 2) else {
            c.check(false, "warm request issued")
            return
        }
        guard case .accepted(let warmAccepted) = ui.receiveReturnHome(warm, now: clock.nowMilliseconds()) else {
            c.check(false, "warm request accepted")
            return
        }
        c.equal(core.receiveAccepted(warmAccepted, connectionID: cid), .applied, "warm Accepted delivered")
        let warmIssued = warm.deadlineMilliseconds - 2_000
        clock.set(warmIssued + 1_999)
        core.tick()
        c.equal(core.returnProgress(warm.requestID)?.status, .pending, "warm still pending at +1999 ms")
        clock.set(warmIssued + 2_000)
        core.tick()
        c.equal(core.returnProgress(warm.requestID)?.status, .timedOut(.homeTimeout), "warm accepted request ends HOME_TIMEOUT at +2000 ms")

        // Cold: 10 s.
        guard let cold = issue(.cold, expected: 2) else {
            c.check(false, "cold request issued")
            return
        }
        c.equal(cold.deadlineMilliseconds - cold.remainingMilliseconds, clock.nowMilliseconds(), "cold deadline starts at issue tick")
        c.equal(cold.remainingMilliseconds, 10_000, "cold remaining budget is 10 s")
        guard case .accepted(let coldAccepted) = ui.receiveReturnHome(cold, now: clock.nowMilliseconds()) else {
            c.check(false, "cold request accepted")
            return
        }
        c.equal(core.receiveAccepted(coldAccepted, connectionID: cid), .applied, "cold Accepted delivered")
        clock.advance(9_999)
        core.tick()
        c.equal(core.returnProgress(cold.requestID)?.status, .pending, "cold still pending at +9999 ms")
        clock.advance(1)
        core.tick()
        c.equal(core.returnProgress(cold.requestID)?.status, .timedOut(.homeTimeout), "cold accepted request ends HOME_TIMEOUT at +10000 ms")

        // Cleanup: 5 s per request; timeout is a separate warning that never
        // rewrites a verified home success. A late report is still archived.
        guard let cleanupRequest = issue(.warm, expected: 2) else {
            c.check(false, "cleanup request issued")
            return
        }
        guard case .accepted(let cleanupAccepted) = ui.receiveReturnHome(cleanupRequest, now: clock.nowMilliseconds()),
              let cleanupVisible = ui.publishHome(requestID: cleanupRequest.requestID, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "cleanup request completes home")
            return
        }
        _ = cleanupAccepted
        c.equal(core.receiveAccepted(cleanupAccepted, connectionID: cid), .applied, "cleanup request Accepted")
        c.equal(core.receiveHomeVisible(cleanupVisible, connectionID: cid), .applied, "cleanup request home verified")
        c.equal(core.returnProgress(cleanupRequest.requestID)?.status, .returned, "cleanup request returned")
        clock.advance(5_000)
        core.tick()
        c.equal(core.returnProgress(cleanupRequest.requestID)?.cleanupTimedOut, true, "cleanup times out at +5000 ms")
        c.check(core.returnRecord(cleanupRequest.requestID)?.warnings.contains(.cleanupTimeout) == true, "CLEANUP_TIMEOUT warning recorded")
        c.equal(core.returnProgress(cleanupRequest.requestID)?.status, .returned, "cleanup timeout does not rewrite home success")
        let lateCleanup = ui.makeCleanupReport(
            requestID: cleanupRequest.requestID,
            items: [CoordCleanupItem(resourceID: UUID(), kind: .player, result: .stopped, elapsedMilliseconds: 4_800)],
            totalElapsedMilliseconds: 4_800, now: clock.nowMilliseconds())!
        c.equal(core.receiveCleanupReport(lateCleanup, connectionID: cid), .applied, "late CleanupResult still archived")
        if case .late = core.returnRecord(cleanupRequest.requestID)?.cleanupState {
            c.check(true, "late cleanup state archived as late")
        } else {
            c.check(false, "late cleanup state archived as late")
        }
        c.equal(core.returnProgress(cleanupRequest.requestID)?.status, .returned, "late cleanup still does not alter home success")

        // Still-active player + over-budget item: separate warnings only.
        guard let mediaRequest = issue(.warm, expected: 3) else {
            c.check(false, "media request issued")
            return
        }
        guard case .accepted(let mediaAccepted) = ui.receiveReturnHome(mediaRequest, now: clock.nowMilliseconds()),
              let mediaVisible = ui.publishHome(requestID: mediaRequest.requestID, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "media request home verified")
            return
        }
        _ = core.receiveAccepted(mediaAccepted, connectionID: cid)
        c.equal(core.receiveHomeVisible(mediaVisible, connectionID: cid), .applied, "media request home applied")
        let mediaReport = makeCleanupReport(
            mediaRequest,
            items: [
                CoordCleanupItem(resourceID: UUID(), kind: .player, result: .stillActive, elapsedMilliseconds: 100),
                CoordCleanupItem(resourceID: UUID(), kind: .browser, result: .stopped, elapsedMilliseconds: 5_001),
            ],
            totalElapsedMilliseconds: 5_101, observedAtMilliseconds: clock.nowMilliseconds())
        c.equal(core.receiveCleanupReport(mediaReport, connectionID: cid), .applied, "media cleanup archived")
        c.equal(core.returnProgress(mediaRequest.requestID)?.status, .returned, "media warning leaves home status returned")
        c.equal(core.returnProgress(mediaRequest.requestID)?.mediaStillActive, true, "MEDIA_STILL_ACTIVE warning set")
        c.check(core.returnRecord(mediaRequest.requestID)?.warnings.contains(.cleanupTimeout) == true, "per-item elapsed over 5 s sets CLEANUP_TIMEOUT")
        c.check(core.returnRecord(mediaRequest.requestID)?.warnings.contains(.mediaStillActive) == true, "player stillActive warning kept separately")
        c.equal(core.returnRecord(mediaRequest.requestID)?.homeState, .visible(mediaVisible), "home evidence remains the verified readback")
    }

    // MARK: 8. Replacement / reconnect / owner epoch

    private static func connectionReplacementAndOwnerEpoch(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(80_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard let first = connectReadyUI(core, ui) else {
            c.check(false, "epoch handshake")
            return
        }
        let oldConnection = first.welcome.connectionID
        let oldSession = first.welcome.sessionID
        let requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: oldSession, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "epoch request issued")
            return
        }
        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "epoch request accepted")
            return
        }

        ui.prepareReconnect()
        guard case .welcome(let second) = core.connect(ui.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "reconnect Welcome")
            return
        }
        c.check(second.sessionID != oldSession, "reconnect gets new session")
        c.equal(core.returnProgress(requestID)?.status, .superseded(.staleEpoch), "reconnect supersedes old queued request")
        c.equal(core.receiveAccepted(accepted, connectionID: oldConnection), .dropped(.staleEpoch), "old-connection Accepted dropped")
        c.check(ui.receiveWelcome(second), "UI accepts reconnect Welcome")
        guard let secondReady = ui.markReady(window: .front, interactive: true) else {
            c.check(false, "reconnect Ready")
            return
        }
        c.equal(core.receiveReady(secondReady, connectionID: second.connectionID), .applied, "reconnect Ready applied")

        let requestID2 = UUID()
        let draft2 = CoordReturnDraft(
            requestID: requestID2, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: second.sessionID, ownerEpoch: 1, expectedRouteEpoch: 2,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request2) = core.dispatchReturnHome(draft2) else {
            c.check(false, "post-reconnect request issued")
            return
        }
        guard case .accepted = ui.receiveReturnHome(request2, now: clock.nowMilliseconds()),
              let visible = ui.publishHome(requestID: requestID2, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "post-reconnect home")
            return
        }
        c.equal(core.receiveHomeVisible(visible, connectionID: second.connectionID), .applied, "post-reconnect HomeVisible applied")
        c.equal(core.returnProgress(requestID2)?.status, .returned, "post-reconnect request returned")
        c.equal(core.returnProgress(requestID)?.status, .superseded(.staleEpoch), "superseded request unchanged by later success")

        // Ownership epoch advance invalidates every session and queued request.
        let requestID3 = UUID()
        let draft3 = CoordReturnDraft(
            requestID: requestID3, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: second.sessionID, ownerEpoch: 1, expectedRouteEpoch: 3,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request3) = core.dispatchReturnHome(draft3) else {
            c.check(false, "pre-advance request issued")
            return
        }
        guard case .accepted(let accepted3) = ui.receiveReturnHome(request3, now: clock.nowMilliseconds()) else {
            c.check(false, "pre-advance request accepted")
            return
        }
        c.equal(core.advanceOwnerEpoch(), 2, "ownerEpoch increments")
        c.equal(core.returnProgress(requestID3)?.status, .superseded(.staleEpoch), "ownerEpoch advance supersedes queued request")
        c.check(core.allConnectionViews().isEmpty, "ownerEpoch advance drops all sessions")
        c.equal(core.receiveAccepted(accepted3, connectionID: second.connectionID), .dropped(.staleEpoch), "receipt from old epoch dropped")
        switch core.dispatchReturnHome(draft3) {
        case .knownProgress(_, let progress):
            c.equal(progress.status, .superseded(.staleEpoch), "old-epoch request now reports superseded known progress")
        default:
            c.check(false, "old-epoch request now reports superseded known progress")
        }
        var staleOwnerDraft = draft3
        staleOwnerDraft.requestID = UUID()
        c.equal(core.dispatchReturnHome(staleOwnerDraft), .rejected(.staleEpoch), "new draft with stale ownerEpoch rejected")

        ui.prepareReconnect()
        guard case .welcome(let third) = core.connect(ui.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "epoch-2 reconnect Welcome")
            return
        }
        c.equal(third.ownerEpoch, 2, "re-handshake sees new ownerEpoch")
        c.check(ui.receiveWelcome(third), "UI accepts epoch-2 Welcome")
        guard let thirdReady = ui.markReady(window: .front, interactive: true) else {
            c.check(false, "epoch-2 Ready")
            return
        }
        c.equal(core.receiveReady(thirdReady, connectionID: third.connectionID), .applied, "epoch-2 Ready applied")
        let requestID4 = UUID()
        let draft4 = CoordReturnDraft(
            requestID: requestID4, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: third.sessionID, ownerEpoch: 2, expectedRouteEpoch: 3,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request4) = core.dispatchReturnHome(draft4) else {
            c.check(false, "epoch-2 request issued")
            return
        }
        guard case .accepted = ui.receiveReturnHome(request4, now: clock.nowMilliseconds()),
              let visible4 = ui.publishHome(requestID: requestID4, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "epoch-2 home")
            return
        }
        c.equal(core.receiveHomeVisible(visible4, connectionID: third.connectionID), .applied, "epoch-2 HomeVisible applied")
        c.equal(core.returnProgress(requestID4)?.status, .returned, "epoch-2 request returned")

        // adoptOwnerEpoch is strict: only newer values are accepted.
        let other = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration, ownerEpoch: 5)
        c.equal(other.adoptOwnerEpoch(5), false, "adopt same epoch is refused")
        c.equal(other.adoptOwnerEpoch(4), false, "adopt older epoch is refused")
        c.equal(other.adoptOwnerEpoch(6), true, "adopt newer epoch accepted")
        c.equal(other.ownerEpoch, 6, "adopted epoch stored")
    }

    // MARK: 9. Multiple UIs and cross-session dispatch

    private static func multipleUIsAndCrossSession(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(90_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let uiA = UIHandshakeState(buildID: "build-1", routeEpoch: 10)
        let uiB = UIHandshakeState(buildID: "build-1", routeEpoch: 20)
        guard let a = connectReadyUI(core, uiA), let b = connectReadyUI(core, uiB) else {
            c.check(false, "two UIs connect")
            return
        }
        let base = CoordReturnDraft(
            requestID: UUID(), taskID: UUID(), targetUI: uiA.uiInstanceID,
            sessionID: a.welcome.sessionID, ownerEpoch: 1, expectedRouteEpoch: 11,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)

        var crossSession = base
        crossSession.requestID = UUID()
        crossSession.sessionID = b.welcome.sessionID
        c.equal(core.dispatchReturnHome(crossSession), .rejected(.targetChanged), "dispatch bound to another UI's session rejected")

        var wrongExpected = base
        wrongExpected.requestID = UUID()
        wrongExpected.expectedRouteEpoch = 12
        c.equal(core.dispatchReturnHome(wrongExpected), .rejected(.targetChanged), "dispatch with wrong expected route rejected")

        var wrongOwner = base
        wrongOwner.requestID = UUID()
        wrongOwner.ownerEpoch = 2
        c.equal(core.dispatchReturnHome(wrongOwner), .rejected(.staleEpoch), "dispatch with wrong ownerEpoch rejected")

        var unknownTarget = base
        unknownTarget.requestID = UUID()
        unknownTarget.targetUI = UUID()
        c.equal(core.dispatchReturnHome(unknownTarget), .rejected(.uiUnavailable), "dispatch to unknown UI rejected")

        guard case .issued(let request) = core.dispatchReturnHome(base) else {
            c.check(false, "dispatch to UI A issued")
            return
        }
        // UI B must reject a request that is not addressed to its session/instance.
        c.equal(uiB.receiveReturnHome(request, now: clock.nowMilliseconds()), .rejected(.staleEpoch), "UI B rejects request bound to UI A session")
        guard case .accepted(let accepted) = uiA.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "UI A accepts its request")
            return
        }
        c.equal(core.receiveAccepted(accepted, connectionID: a.welcome.connectionID), .applied, "UI A Accepted applied")
        guard let visible = uiA.publishHome(requestID: request.requestID, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "UI A publishes home")
            return
        }
        c.equal(core.receiveHomeVisible(visible, connectionID: a.welcome.connectionID), .applied, "UI A HomeVisible applied")
        c.equal(core.returnProgress(request.requestID)?.status, .returned, "UI A returns home")
        c.equal(core.connectionView(for: uiA.uiInstanceID)?.routeEpoch, 11, "only UI A route advanced")
        c.equal(core.connectionView(for: uiB.uiInstanceID)?.routeEpoch, 20, "UI B route untouched")
        c.equal(uiB.acceptedCount, 0, "UI B never accepted anything")
        _ = b
    }

    // MARK: 10. Welcome game state and display gate

    private static func welcomeGameState(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(100_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let gameID = UUID(), owner = UUID()
        core.updateGameState(CoordGameState(gameID: gameID, gameEpoch: 9, phase: .active, ownerUI: owner))

        let uiActive = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard case .welcome(let activeWelcome) = core.connect(uiActive.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "active-game handshake")
            return
        }
        c.equal(activeWelcome.gameState.phase, .active, "Welcome carries active game state")
        c.equal(activeWelcome.gameState.gameEpoch, 9, "Welcome carries gameEpoch")
        c.equal(activeWelcome.gameState.ownerUI, owner, "Welcome carries ownerUI")
        c.equal(activeWelcome.displayAllowed, false, "supervised game forbids automatic foreground display")
        c.check(uiActive.receiveWelcome(activeWelcome), "active UI accepts Welcome")
        c.equal(uiActive.displayAllowed, false, "UI sees displayAllowed=false")

        core.updateGameState(CoordGameState(gameID: gameID, gameEpoch: 9, phase: .detached, ownerUI: owner))
        let uiDetached = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard case .welcome(let detachedWelcome) = core.connect(uiDetached.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "detached-game handshake")
            return
        }
        c.equal(detachedWelcome.displayAllowed, true, "detached generation no longer blocks display")
        c.equal(detachedWelcome.gameState.phase, .detached, "detached phase carried")

        core.updateGameState(.idle)
        let uiIdle = UIHandshakeState(buildID: "build-1", routeEpoch: 1)
        guard case .welcome(let idleWelcome) = core.connect(uiIdle.makeHello(), peer: TestFixtures.peer()) else {
            c.check(false, "idle handshake")
            return
        }
        c.equal(idleWelcome.displayAllowed, true, "idle state allows display")
        c.equal(idleWelcome.gameState, .idle, "idle Welcome state")
    }

    // MARK: 11. UI-side validation of ReturnHome

    private static func uiSideRejections(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(110_000)
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration)
        let ui = UIHandshakeState(buildID: "build-1", routeEpoch: 7)
        guard let connected = connectReadyUI(core, ui) else {
            c.check(false, "UI-side validation handshake")
            return
        }
        let session = connected.welcome.sessionID
        let requestID = UUID()
        let draft = CoordReturnDraft(
            requestID: requestID, taskID: UUID(), targetUI: ui.uiInstanceID,
            sessionID: session, ownerEpoch: 1, expectedRouteEpoch: 8,
            gameEpoch: nil, reason: .taskFinished, budget: .warm)
        guard case .issued(let request) = core.dispatchReturnHome(draft) else {
            c.check(false, "UI-side request issued")
            return
        }
        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: clock.nowMilliseconds()) else {
            c.check(false, "UI accepts valid request")
            return
        }
        c.equal(core.receiveAccepted(accepted, connectionID: connected.welcome.connectionID), .applied, "valid Accepted applied")

        c.equal(ui.receiveReturnHome(request, now: clock.nowMilliseconds()), .duplicateAccepted(accepted), "UI duplicate request returns duplicateAccepted")

        let oldDeadline = request.deadlineMilliseconds
        let variants: [(CoordReturnHome, UIReturnHomeReaction, String)] = [
            (makeReturnHome(requestID: UUID(), taskID: request.taskID, ownerEpoch: 1, sessionID: session,
                            targetUI: ui.uiInstanceID, expectedRouteEpoch: 9, deadlineMilliseconds: oldDeadline + 2_000),
             .rejected(.targetChanged), "UI rejects request with wrong expected route"),
            (makeReturnHome(requestID: UUID(), taskID: request.taskID, ownerEpoch: 1, sessionID: UUID(),
                            targetUI: ui.uiInstanceID, expectedRouteEpoch: 8, deadlineMilliseconds: oldDeadline + 2_000),
             .rejected(.staleEpoch), "UI rejects request with wrong session"),
            (makeReturnHome(requestID: UUID(), taskID: request.taskID, ownerEpoch: 2, sessionID: session,
                            targetUI: ui.uiInstanceID, expectedRouteEpoch: 8, deadlineMilliseconds: oldDeadline + 2_000),
             .rejected(.staleEpoch), "UI rejects request with wrong ownerEpoch"),
            (makeReturnHome(requestID: UUID(), taskID: request.taskID, ownerEpoch: 1, sessionID: session,
                            targetUI: UUID(), expectedRouteEpoch: 8, deadlineMilliseconds: oldDeadline + 2_000),
             .rejected(.targetChanged), "UI rejects request for another target instance"),
            (makeReturnHome(requestID: UUID(), taskID: request.taskID, ownerEpoch: 1, sessionID: session,
                            targetUI: ui.uiInstanceID, expectedRouteEpoch: 8, deadlineMilliseconds: clock.nowMilliseconds()),
             .rejected(.homeTimeout), "UI rejects expired request"),
        ]
        for (variant, expected, name) in variants {
            c.equal(ui.receiveReturnHome(variant, now: clock.nowMilliseconds()), expected, name)
        }
        c.equal(ui.acceptedCount, 1, "rejected variants did not increase accepted count")

        var forged = request
        forged.requestID = UUID()
        forged.taskID = UUID()
        c.equal(ui.receiveReturnHome(forged, now: clock.nowMilliseconds()), .rejected(.requestConflict), "UI rejects a tampered digest")
        c.equal(ui.acceptedCount, 1, "tampered digest did not increase accepted count")

        // The original valid request still publishes the home readback.
        guard let visible = ui.publishHome(requestID: requestID, readback: .verified, now: clock.nowMilliseconds()) else {
            c.check(false, "valid request still publishes home")
            return
        }
        c.equal(visible.routeEpoch, 8, "published home uses the expected route epoch")
        c.equal(ui.routeEpoch, 8, "UI route advanced to the home route")
        c.equal(core.receiveHomeVisible(visible, connectionID: connected.welcome.connectionID), .applied, "published home accepted")
        c.equal(core.returnProgress(requestID)?.status, .returned, "valid request still succeeds after rejected variants")
        _ = session
    }
}
