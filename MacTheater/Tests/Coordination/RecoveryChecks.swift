// SPDX-License-Identifier: GPL-3.0-or-later
//
// C: RFC 0004 §3 recovery arbitration and §7 T131, on a fake clock, fake
// launcher, injected process-identity facts and the real UICoordinationCore.
//
// Covers: original-instance-only, disconnected != dead, PID reuse, multiple
// UIs + consent, HDMI/login/UI-restart only-noting readiness, UI crash during
// a game, HDMI+exit concurrency, Accepted-is-not-success, launch timeout no
// restart loop, strong return detachment, card-only updates and new epochs.
import Foundation

final class FakeRecoveryLauncher: RecoveryLaunching {
    struct Launch: Equatable {
        let recoveryID: UUID
        let gameEpoch: UInt64
    }

    private(set) var launches: [Launch] = []
    var accepts = true

    func launchUI(recoveryID: UUID, gameEpoch: UInt64) -> Bool {
        launches.append(Launch(recoveryID: recoveryID, gameEpoch: gameEpoch))
        return accepts
    }
}

final class RecoveryScene {
    let clock: ManualCoordinationClock
    let core: UICoordinationCore
    let ledger: RecoveryTicketLedger
    let launcher: FakeRecoveryLauncher
    let arbiter: RecoveryArbiter
    let ownerUI: UIHandshakeState
    let ownerWelcome: CoordWelcome
    let ownerProcess: CoordProcessIdentity
    let gameProcess: CoordProcessIdentity
    let gameID: UUID
    let gameEpoch: UInt64
    let ownerConnectionID: CoordConnectionID

    init(
        clock: ManualCoordinationClock,
        directory: URL,
        ownerRoute: UInt64 = 1,
        gameEpoch: UInt64 = 1,
        gameProcessKnown: Bool = true
    ) {
        self.clock = clock
        let core = UICoordinationCore(clock: clock, configuration: TestFixtures.configuration, ownerEpoch: 1)
        self.core = core
        let ownerUI = UIHandshakeState(uiInstanceID: UUID(), buildID: "ui-original", routeEpoch: ownerRoute)
        self.ownerUI = ownerUI
        let ownerProcess = TestFixtures.identity(pid: 5_001)
        self.ownerProcess = ownerProcess
        let ownerPeer = CoordPeer(process: ownerProcess, channel: .development)
        guard case .welcome(let ownerWelcome) = core.connect(ownerUI.makeHello(), peer: ownerPeer) else {
            fatalError("scene: owner connect failed")
        }
        self.ownerWelcome = ownerWelcome
        self.ownerConnectionID = ownerWelcome.connectionID
        guard ownerUI.receiveWelcome(ownerWelcome), let ready = ownerUI.markReady(window: .front, interactive: true) else {
            fatalError("scene: owner ready failed")
        }
        guard core.receiveReady(ready, connectionID: ownerWelcome.connectionID) == .applied else {
            fatalError("scene: owner ready apply failed")
        }
        let gameProcess = TestFixtures.identity(
            pid: 6_001, startedAt: 1_700_000_000_500,
            executable: "/Applications/TestGame.app/Contents/MacOS/TestGame",
            signing: "test-game-signed")
        self.gameProcess = gameProcess
        let gameID = UUID()
        self.gameID = gameID
        self.gameEpoch = gameEpoch
        let ledger = RecoveryTicketLedger(directory: directory.appendingPathComponent("ledger", isDirectory: true))
        self.ledger = ledger
        let launcher = FakeRecoveryLauncher()
        self.launcher = launcher
        let arbiter = RecoveryArbiter(clock: clock, coordinator: core, ledger: ledger, launcher: launcher)
        self.arbiter = arbiter
        precondition(arbiter.beginGame(
            gameEpoch: gameEpoch, gameID: gameID, ownerUI: ownerUI.uiInstanceID,
            gameProcess: gameProcessKnown ? gameProcess : nil,
            now: clock.nowMilliseconds()), "scene: beginGame failed")
    }

    var bothAlive: RecoveryEnvironment { RecoveryEnvironment(liveProcesses: [ownerProcess, gameProcess]) }
    var ownerOnly: RecoveryEnvironment { RecoveryEnvironment(liveProcesses: [ownerProcess]) }
    var gameOnly: RecoveryEnvironment { RecoveryEnvironment(liveProcesses: [gameProcess]) }
    var nobodyAlive: RecoveryEnvironment { RecoveryEnvironment(liveProcesses: []) }

    /// Connect a (new) UI with a distinct verified process identity.
    func connectUI(
        pid: Int32,
        launchTicket: UUID? = nil,
        routeEpoch: UInt64 = 1,
        markReady: Bool = true
    ) -> (ui: UIHandshakeState, welcome: CoordWelcome)? {
        let ui = UIHandshakeState(uiInstanceID: UUID(), buildID: "ui-\(pid)", routeEpoch: routeEpoch)
        let peer = CoordPeer(
            process: TestFixtures.identity(pid: pid, startedAt: 1_700_100_000_000 + Int64(pid)),
            channel: .development)
        guard case .welcome(let welcome) = core.connect(ui.makeHello(launchTicket: launchTicket), peer: peer) else {
            return nil
        }
        guard ui.receiveWelcome(welcome) else { return nil }
        if markReady {
            guard let ready = ui.markReady(window: .front, interactive: true) else { return nil }
            guard core.receiveReady(ready, connectionID: welcome.connectionID) == .applied else { return nil }
        }
        return (ui, welcome)
    }

    func markReady(_ ui: UIHandshakeState, connectionID: CoordConnectionID) -> Bool {
        guard let ready = ui.markReady(window: .front, interactive: true) else { return false }
        return core.receiveReady(ready, connectionID: connectionID) == .applied
    }

    func peerProcess(of ui: UIHandshakeState) -> CoordProcessIdentity? {
        core.connectionView(for: ui.uiInstanceID)?.peer.process
    }

    @discardableResult
    func accept(_ request: CoordReturnHome, on ui: UIHandshakeState, connectionID: CoordConnectionID, now: Int64) -> CoordAccepted? {
        guard case .accepted(let accepted) = ui.receiveReturnHome(request, now: now) else { return nil }
        guard core.receiveAccepted(accepted, connectionID: connectionID) == .applied else { return nil }
        return accepted
    }

    @discardableResult
    func returnHome(
        _ requestID: UUID, on ui: UIHandshakeState, connectionID: CoordConnectionID,
        readback: UIHomeReadback = .verified, now: Int64
    ) -> CoordHomeVisible? {
        guard let visible = ui.publishHome(requestID: requestID, readback: readback, now: now) else { return nil }
        guard core.receiveHomeVisible(visible, connectionID: connectionID) == .applied else { return nil }
        return visible
    }
}

func dispatchedRequestID(_ events: [RecoveryEvent]) -> UUID? {
    for event in events {
        if case .returnHomeDispatched(_, let requestID, _) = event { return requestID }
    }
    return nil
}

func recoveryIDFromLaunch(_ events: [RecoveryEvent]) -> UUID? {
    for event in events {
        if case .launchIssued(_, let recoveryID) = event { return recoveryID }
    }
    return nil
}

@main struct RecoveryChecks {
    static func main() throws {
        if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--child-register" {
            recoveryChildRegister(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        var c = CheckRunner("recovery")
        happyPathAcceptedIsNotSuccess(&c)
        acceptedTimeoutAndRestartNoRelaunch(&c)
        disconnectedButAliveAndMultipleUIs(&c)
        pidReuseAndIdentityTuple(&c)
        otherUIRequiresConsent(&c)
        hdmiUiCrashAndConcurrentTriggers(&c)
        strongReturnDetachedAndNewGeneration(&c)
        pauseConditions(&c)
        launchTimeoutNoRestartLoop(&c)
        launchFailureNoRetry(&c)
        try ticketLedgerIsOnePerEpoch(&c)
        c.finish()
    }

    // MARK: Subprocess ticket registration race

    /// `--child-register <ledger-dir> <gameEpoch> <tag>`: one independent
    /// process attempts to register the same gameEpoch; exit 0 when this
    /// process inserted the ticket, 42 when another process already did.
    private static func recoveryChildRegister(_ args: [String]) {
        guard args.count >= 3, let epoch = UInt64(args[1]), let tag = Int(args[2]) else { exit(64) }
        let directory = URL(fileURLWithPath: args[0], isDirectory: true)
        let ledger = RecoveryTicketLedger(directory: directory)
        let result = ledger.register(
            gameEpoch: epoch, recoveryID: UUID(), now: 1_000 + Int64(tag),
            deadline: 11_000 + Int64(tag))
        if result.inserted {
            try? Data(result.ticket.recoveryID.uuidString.utf8).write(
                to: directory.appendingPathComponent("race-winner-\(tag)"))
            exit(0)
        }
        exit(42)
    }

    // MARK: 1. Game end -> original UI -> Accepted is not success -> HomeVisible completes

    private static func happyPathAcceptedIsNotSuccess(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(100_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("happy"))
        var e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .supervised, "running game: supervised")
        c.check(s.launcher.launches.isEmpty, "running game: no launch")
        let note = s.arbiter.noteReadiness(.hdmi, now: clock.nowMilliseconds())
        c.equal(note, .readyNoted(source: .hdmi, activated: false), "HDMI readiness note never activates")
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .supervised, "HDMI while game running: still supervised, no focus steal")
        c.equal(s.core.returnRequestCount, 0, "no ReturnHome while game running")

        c.check(s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds()), "game termination accepted")
        e = s.arbiter.evaluate(s.bothAlive)
        guard let requestID = dispatchedRequestID(e.events) else {
            c.check(false, "game end dispatches ReturnHome to original UI")
            return
        }
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "awaiting home after dispatch")
        c.check(s.launcher.launches.isEmpty, "warm return to live original UI needs no launch")
        c.equal(s.core.returnRequestCount, 1, "exactly one ReturnHome issued")
        guard let record = s.core.returnRecord(requestID) else {
            c.check(false, "ReturnHome record exists")
            return
        }
        let request = record.request
        c.equal(request.targetUI, s.ownerUI.uiInstanceID, "ReturnHome targets the original UI instance")
        c.equal(request.sessionID, s.ownerWelcome.sessionID, "ReturnHome bound to the current session")
        c.equal(request.expectedRouteEpoch, 2, "expected route = current + 1")
        c.equal(request.gameEpoch, s.gameEpoch, "ReturnHome carries gameEpoch")
        c.equal(request.reason, .gameEnded, "normal game end reason")
        c.equal(request.remainingMilliseconds, 2_000, "warm return budget is 2 s")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.phase, .homeDispatched, "ledger ticket recorded homeDispatched")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.launchCount, 0, "no launch was consumed for a warm return")

        let accepted = s.accept(request, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds())
        c.check(accepted != nil, "UI accepted the ReturnHome")
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "Accepted alone does not complete recovery")
        c.check(!e.events.contains(.homeVerified(gameEpoch: s.gameEpoch, requestID: requestID)), "no homeVerified event from Accepted alone")
        c.equal(s.arbiter.cardStates[s.gameID], .idle, "normal termination leaves card idle")

        guard s.returnHome(requestID, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds()) != nil else {
            c.check(false, "home readback delivered")
            return
        }
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "verified HomeVisible completes recovery")
        c.check(e.events.contains(.homeVerified(gameEpoch: s.gameEpoch, requestID: requestID)), "homeVerified event emitted")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.phase, .completed, "ledger ticket completed")
        c.equal(s.arbiter.cardStates[s.gameID], .idle, "card remains idle after normal end")
        c.check(s.launcher.launches.isEmpty, "no launch happened in the warm path")

        let again = s.arbiter.evaluate(s.bothAlive)
        c.equal(again.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "completed recovery stays completed")
        c.equal(again.events, [], "completed recovery emits no extra work")
        c.equal(s.core.returnRequestCount, 1, "no duplicate ReturnHome after completion")
        c.equal(s.launcher.launches.count, 0, "no launch after completion")
        _ = record
    }

    // MARK: 2. Accepted + no HomeVisible -> timeout; restart does not relaunch

    private static func acceptedTimeoutAndRestartNoRelaunch(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(200_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("accepted-timeout"))
        s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds())
        var e = s.arbiter.evaluate(s.bothAlive)
        guard let requestID = dispatchedRequestID(e.events), let request = s.core.returnRecord(requestID)?.request else {
            c.check(false, "accepted-timeout request dispatched")
            return
        }
        let accepted = s.accept(request, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds())
        c.check(accepted != nil, "accepted-timeout request accepted")
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "accepted only: awaiting home")

        clock.advance(2_001)
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .timedOut(gameEpoch: s.gameEpoch, reason: .homeTimeout), "no HomeVisible by +2 s: HOME_TIMEOUT")
        c.check(e.events.contains(.recoveryTimedOut(
            gameEpoch: s.gameEpoch,
            recoveryID: s.ledger.ticket(for: s.gameEpoch)?.recoveryID ?? UUID(),
            reason: .homeTimeout)), "recoveryTimedOut event emitted")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.phase, .timedOut, "ledger ticket timedOut")
        c.equal(s.arbiter.cardStates[s.gameID], .idle, "timeout does not change the card")
        c.check(s.launcher.launches.isEmpty, "no launch for warm request timeout")
        c.equal(s.core.returnRequestCount, 1, "no new return request after timeout")

        let quiet = s.arbiter.evaluate(s.bothAlive)
        c.equal(quiet.status, .timedOut(gameEpoch: s.gameEpoch, reason: .homeTimeout), "timeout stays terminal")
        c.equal(quiet.events, [], "no work on later evaluations after timeout")
        c.equal(s.core.returnRequestCount, 1, "timeout does not issue another ReturnHome")

        // A fresh arbiter sharing the ledger sees the terminal ticket and does
        // not launch or dispatch again (no restart loop).
        let launcher2 = FakeRecoveryLauncher()
        let arbiter2 = RecoveryArbiter(clock: clock, coordinator: s.core, ledger: s.ledger, launcher: launcher2)
        c.check(arbiter2.beginGame(
            gameEpoch: s.gameEpoch, gameID: s.gameID, ownerUI: s.ownerUI.uiInstanceID,
            ownerProcess: s.ownerProcess, gameProcess: s.gameProcess,
            now: clock.nowMilliseconds()), "restart rebinds the generation")
        c.check(arbiter2.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds()), "restart sees termination")
        let restartEval = arbiter2.evaluate(s.ownerOnly)
        c.equal(restartEval.status, .timedOut(gameEpoch: s.gameEpoch, reason: .homeTimeout), "restart keeps terminal ticket status")
        c.check(launcher2.launches.isEmpty, "restart after timeout launches nothing")
        c.equal(s.core.returnRequestCount, 1, "restart after timeout issues no new ReturnHome")
        c.equal(s.ledger.allTickets.count, 1, "one ticket per gameEpoch across restart")
    }

    // MARK: 3. Disconnected but alive -> wait; multiple UIs -> original only; reconnect -> dispatch

    private static func disconnectedButAliveAndMultipleUIs(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(300_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("disconnected"))
        guard let other = s.connectUI(pid: 5_003), let otherProcess = s.peerProcess(of: other.ui) else {
            c.check(false, "second UI connects")
            return
        }
        s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds())
        c.check(s.core.disconnect(connectionID: s.ownerConnectionID), "original connection dropped")
        var env = RecoveryEnvironment(liveProcesses: [s.ownerProcess, s.gameProcess, otherProcess])
        var e = s.arbiter.evaluate(env)
        c.equal(e.status, .waiting(.originalUnresponsive(s.ownerUI.uiInstanceID)), "disconnected but alive original: wait, do not start a second window")
        c.check(s.launcher.launches.isEmpty, "disconnected-but-alive: no launch")
        c.equal(s.ledger.allTickets.count, 0, "no recovery ticket while original process is alive")
        c.equal(s.core.returnRequestCount, 0, "no ReturnHome while original process is alive")
        c.equal(other.ui.acceptedCount, 0, "other manual UI is not asked to return home")

        clock.advance(10_000)
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .waiting(.originalUnresponsive(s.ownerUI.uiInstanceID)), "long unresponsive wait does not turn into a launch")
        c.check(s.launcher.launches.isEmpty, "still no launch after waiting")
        c.check(s.arbiter.pendingOriginalUnresponsiveSince != nil, "pending recovery is recorded")
        c.equal(other.ui.acceptedCount, 0, "other UI still untouched")

        // The original UI reconnects in the same process: same instance, same verified identity.
        s.ownerUI.prepareReconnect()
        guard case .welcome(let welcome2) = s.core.connect(
            s.ownerUI.makeHello(), peer: CoordPeer(process: s.ownerProcess, channel: .development)) else {
            c.check(false, "original UI reconnects")
            return
        }
        c.check(s.ownerUI.receiveWelcome(welcome2), "original UI accepts reconnect Welcome")
        c.check(s.markReady(s.ownerUI, connectionID: welcome2.connectionID), "original UI Ready after reconnect")
        env = RecoveryEnvironment(liveProcesses: [s.ownerProcess, s.gameProcess, otherProcess])
        e = s.arbiter.evaluate(env)
        guard let requestID = dispatchedRequestID(e.events) else {
            c.check(false, "reconnected original UI receives the ReturnHome")
            return
        }
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "dispatch to reconnected original UI")
        guard let request = s.core.returnRecord(requestID)?.request else { return }
        c.equal(request.targetUI, s.ownerUI.uiInstanceID, "ReturnHome goes to original instance, not the other UI")
        c.equal(request.sessionID, welcome2.sessionID, "ReturnHome bound to the new session")
        c.equal(other.ui.acceptedCount, 0, "other UI still untouched after reconnect")
        c.equal(s.launcher.launches.count, 0, "reconnect path needed no launch")

        let accepted = s.accept(request, on: s.ownerUI, connectionID: welcome2.connectionID, now: clock.nowMilliseconds())
        c.check(accepted != nil, "reconnected original UI accepts")
        guard s.returnHome(requestID, on: s.ownerUI, connectionID: welcome2.connectionID, now: clock.nowMilliseconds()) != nil else {
            c.check(false, "reconnected original UI returns home")
            return
        }
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "reconnected original UI completes recovery")
        c.equal(other.ui.acceptedCount, 0, "other UI never accepted a request")
        _ = other.welcome
    }

    // MARK: 4. PID reuse / identity tuple

    private static func pidReuseAndIdentityTuple(_ c: inout CheckRunner) {
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1])
        let clock = ManualCoordinationClock(400_000)

        // (a) Same PID, new launch time: not the original process -> launch once.
        let reuseStart = RecoveryScene(clock: clock, directory: scratch.appendingPathComponent("reuse-start"))
        let recycledStart = CoordProcessIdentity(
            pid: reuseStart.ownerProcess.pid,
            startedAtMilliseconds: reuseStart.ownerProcess.startedAtMilliseconds + 1_000,
            executableIdentity: reuseStart.ownerProcess.executableIdentity,
            signingIdentity: reuseStart.ownerProcess.signingIdentity,
            loginSessionID: reuseStart.ownerProcess.loginSessionID,
            userID: reuseStart.ownerProcess.userID)
        let eStart = reuseStart.arbiter.evaluate(RecoveryEnvironment(liveProcesses: [recycledStart]))
        c.check(eStart.events.contains(.gameEndedDetected(gameEpoch: reuseStart.gameEpoch)), "missing game process is detected as termination")
        guard case .awaitingReady(let startedEpoch, let startedRecoveryID) = eStart.status else {
            c.check(false, "PID reused with new launch time is treated as dead -> launch")
            return
        }
        c.equal(startedEpoch, reuseStart.gameEpoch, "launch belongs to the game generation")
        c.equal(reuseStart.launcher.launches.map(\.recoveryID), [startedRecoveryID], "one launch for reused PID")
        c.equal(reuseStart.launcher.launches.count, 1, "one launch on PID reuse")
        c.equal(reuseStart.core.returnRequestCount, 0, "no ReturnHome before a new UI is Ready")

        // (b) Same PID and start time, different executable identity: also dead.
        let reuseExec = RecoveryScene(clock: clock, directory: scratch.appendingPathComponent("reuse-exec"))
        let recycledExec = CoordProcessIdentity(
            pid: reuseExec.ownerProcess.pid,
            startedAtMilliseconds: reuseExec.ownerProcess.startedAtMilliseconds,
            executableIdentity: "/tmp/impostor/MacTheater",
            signingIdentity: reuseExec.ownerProcess.signingIdentity,
            loginSessionID: reuseExec.ownerProcess.loginSessionID,
            userID: reuseExec.ownerProcess.userID)
        let eExec = reuseExec.arbiter.evaluate(RecoveryEnvironment(liveProcesses: [recycledExec]))
        guard case .awaitingReady = eExec.status else {
            c.check(false, "same PID/start but different executable is treated as dead -> launch")
            return
        }
        c.equal(reuseExec.launcher.launches.count, 1, "one launch on executable identity mismatch")

        // (c) Same PID/start, different login session: also not the original.
        let reuseSession = RecoveryScene(clock: clock, directory: scratch.appendingPathComponent("reuse-session"))
        let recycledSession = CoordProcessIdentity(
            pid: reuseSession.ownerProcess.pid,
            startedAtMilliseconds: reuseSession.ownerProcess.startedAtMilliseconds,
            executableIdentity: reuseSession.ownerProcess.executableIdentity,
            signingIdentity: reuseSession.ownerProcess.signingIdentity,
            loginSessionID: reuseSession.ownerProcess.loginSessionID + 1,
            userID: reuseSession.ownerProcess.userID)
        let eSession = reuseSession.arbiter.evaluate(RecoveryEnvironment(liveProcesses: [recycledSession]))
        guard case .awaitingReady = eSession.status else {
            c.check(false, "same PID/start but different login session is treated as dead -> launch")
            return
        }
        c.equal(reuseSession.launcher.launches.count, 1, "one launch on login session mismatch")

        // (d) Exact identity tuple is alive: do not launch, dispatch to original.
        let exact = RecoveryScene(clock: clock, directory: scratch.appendingPathComponent("exact-identity"))
        let eExact = exact.arbiter.evaluate(exact.ownerOnly)
        guard let requestID = dispatchedRequestID(eExact.events) else {
            c.check(false, "exact identity tuple is alive -> warm dispatch, no launch")
            return
        }
        c.equal(eExact.status, .awaitingHome(gameEpoch: exact.gameEpoch, requestID: requestID), "exact identity routes to original UI")
        c.equal(exact.launcher.launches.count, 0, "no launch when the whole identity tuple matches")
        c.check(eExact.events.contains(.gameEndedDetected(gameEpoch: exact.gameEpoch)), "exact-identity case auto-detected game end")

        // (e) Unknown game identity: no termination evidence, no launch.
        let unknown = RecoveryScene(
            clock: clock, directory: scratch.appendingPathComponent("unknown-game"),
            gameProcessKnown: false)
        let eUnknown = unknown.arbiter.evaluate(unknown.ownerOnly)
        c.equal(eUnknown.status, .supervised, "unknown game identity: cannot prove termination, stays supervised")
        c.equal(unknown.launcher.launches.count, 0, "identity unknown never launches")
        c.equal(unknown.core.returnRequestCount, 0, "identity unknown never dispatches")
    }

    // MARK: 5. Original dead + other UI -> consent required; authorised substitute rebinds

    private static func otherUIRequiresConsent(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(500_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("consent"))
        guard let other = s.connectUI(pid: 5_004), let otherProcess = s.peerProcess(of: other.ui) else {
            c.check(false, "other UI connects")
            return
        }
        s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds())
        var env = RecoveryEnvironment(liveProcesses: [otherProcess, s.gameProcess])
        var e = s.arbiter.evaluate(env)
        c.equal(e.status, .waiting(.waitingForConsent), "original dead + other UI: wait for explicit consent")
        c.check(s.launcher.launches.isEmpty, "no launch while consent is missing")
        c.equal(s.core.returnRequestCount, 0, "no ReturnHome to an unauthorised substitute")
        c.equal(other.ui.acceptedCount, 0, "other UI receives nothing without consent")
        c.equal(s.ledger.allTickets.count, 0, "consent wait registers no ticket")

        var wrongConsent = env
        wrongConsent.authorizedSubstituteUI = UUID()
        e = s.arbiter.evaluate(wrongConsent)
        c.equal(e.status, .waiting(.waitingForConsent), "consent naming a non-live UI is ignored")
        c.equal(other.ui.acceptedCount, 0, "still no dispatch after bad consent")

        env.authorizedSubstituteUI = other.ui.uiInstanceID
        e = s.arbiter.evaluate(env)
        guard let requestID = dispatchedRequestID(e.events) else {
            c.check(false, "authorised substitute gets ReturnHome")
            return
        }
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "authorised substitute rebind")
        guard let request = s.core.returnRecord(requestID)?.request else { return }
        c.equal(request.targetUI, other.ui.uiInstanceID, "ReturnHome targets the authorised substitute")
        c.equal(request.sessionID, other.welcome.sessionID, "ReturnHome bound to substitute session")
        c.equal(request.expectedRouteEpoch, 2, "ReturnHome uses substitute's current route + 1")
        c.equal(s.launcher.launches.count, 0, "substitute consent path launches no UI")
        c.equal(s.arbiter.cardStates[s.gameID], .idle, "card idle after normal termination")

        let accepted = s.accept(request, on: other.ui, connectionID: other.welcome.connectionID, now: clock.nowMilliseconds())
        c.check(accepted != nil, "substitute accepts ReturnHome")
        guard s.returnHome(requestID, on: other.ui, connectionID: other.welcome.connectionID, now: clock.nowMilliseconds()) != nil else {
            c.check(false, "substitute publishes home")
            return
        }
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "substitute home completes recovery")
    }

    // MARK: 6. UI crash during game; HDMI/login only note readiness; HDMI + exit concurrency

    private static func hdmiUiCrashAndConcurrentTriggers(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(600_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("concurrent"))
        for source in [RecoveryReadinessSource.hdmi, .loginItem, .uiRestart, .manualOpen] {
            let note = s.arbiter.noteReadiness(source, now: clock.nowMilliseconds())
            c.equal(note, .readyNoted(source: source, activated: false), "\(source.rawValue) readiness never activates")
        }
        var e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .supervised, "game still running after readiness notes")
        c.equal(s.launcher.launches.count, 0, "no launch while game still running")
        c.equal(s.core.returnRequestCount, 0, "no ReturnHome while game still running")

        // A manual UI opened while the game is still supervised sees
        // displayAllowed=false and is never asked to activate.
        guard let manual = s.connectUI(pid: 5_005) else {
            c.check(false, "manual UI connects while game active")
            return
        }
        c.equal(manual.welcome.displayAllowed, false, "Welcome forbids display while game is supervised")
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .supervised, "manual UI while game active does not trigger a return")
        c.equal(manual.ui.acceptedCount, 0, "manual UI receives no ReturnHome while game active")
        c.check(s.core.disconnect(connectionID: manual.welcome.connectionID), "manual UI closes again")

        // The original UI process crashes while the game is still running.
        c.check(s.core.disconnect(connectionID: s.ownerConnectionID), "original UI connection lost during game")
        let env = RecoveryEnvironment(liveProcesses: [s.gameProcess])
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .supervised, "UI crash while game still running: no launch, no focus steal")
        c.equal(s.launcher.launches.count, 0, "no launch for UI crash while game runs")
        c.equal(s.core.returnRequestCount, 0, "no ReturnHome for UI crash while game runs")
        _ = s.arbiter.noteReadiness(.hdmi, now: clock.nowMilliseconds())
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .supervised, "HDMI after UI crash still only notes readiness while game runs")
        c.equal(s.launcher.launches.count, 0, "no launch after HDMI while game runs")

        // Game exits concurrently with HDMI + UI-restart triggers: one ticket, one launch.
        c.check(s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds()), "game termination after UI crash")
        _ = s.arbiter.noteReadiness(.hdmi, now: clock.nowMilliseconds())
        _ = s.arbiter.noteReadiness(.uiRestart, now: clock.nowMilliseconds())
        e = s.arbiter.evaluate(env)
        guard let recoveryID = recoveryIDFromLaunch(e.events) else {
            c.check(false, "concurrent HDMI + exit triggers one launch")
            return
        }
        c.equal(e.status, .awaitingReady(gameEpoch: s.gameEpoch, recoveryID: recoveryID), "awaiting fresh UI handshake")
        c.equal(s.launcher.launches.count, 1, "HDMI + exit concurrency launches once")
        c.equal(s.ledger.allTickets.count, 1, "one atomic registration for concurrent triggers")
        c.check(s.arbiter.eventLog.contains(.recoveryRegistered(
            gameEpoch: s.gameEpoch, recoveryID: recoveryID, deadlineMilliseconds: clock.nowMilliseconds() + 10_000)), "registration records a deadline")

        // More triggers do not produce a second registration or launch.
        _ = s.arbiter.noteReadiness(.hdmi, now: clock.nowMilliseconds())
        let again = s.arbiter.evaluate(env)
        c.equal(again.status, .awaitingReady(gameEpoch: s.gameEpoch, recoveryID: recoveryID), "still awaiting the same recovery")
        c.equal(s.launcher.launches.count, 1, "duplicate triggers do not launch twice")
        c.equal(s.ledger.allTickets.count, 1, "duplicate triggers keep one ticket")
        c.equal(again.events, [], "duplicate triggers emit no new launch work")

        // New UI handshakes with the launch ticket, but Ready has not happened yet.
        guard let fresh = s.connectUI(pid: 5_006, launchTicket: recoveryID, markReady: false) else {
            c.check(false, "fresh UI handshakes with launch ticket")
            return
        }
        c.equal(fresh.welcome.gameState.phase, .idle, "after game end Welcome says idle")
        let beforeReady = s.arbiter.evaluate(env)
        c.equal(beforeReady.status, .awaitingReady(gameEpoch: s.gameEpoch, recoveryID: recoveryID), "handshake without Ready: still awaitingReady")
        c.equal(s.core.returnRequestCount, 0, "no ReturnHome before the new UI is Ready")
        c.equal(beforeReady.events, [], "no dispatch before Ready")

        c.check(s.markReady(fresh.ui, connectionID: fresh.welcome.connectionID), "fresh UI becomes Ready")
        e = s.arbiter.evaluate(env)
        guard let requestID = dispatchedRequestID(e.events) else {
            c.check(false, "ReturnHome dispatched only after Ready")
            return
        }
        c.equal(s.core.returnRecord(requestID)?.request.targetUI, fresh.ui.uiInstanceID, "ReturnHome targets the fresh instance")
        c.equal(s.core.returnRecord(requestID)?.request.expectedRouteEpoch, 2, "ReturnHome uses fresh UI's route + 1")
        c.check((s.core.returnRecord(requestID)?.request.reason ?? .gameEnded) == .gameEnded, "reason carried into recovery dispatch")

        // Accepted only: still not success. HomeVisible completes.
        let request = s.core.returnRecord(requestID)!.request
        let accepted = s.accept(request, on: fresh.ui, connectionID: fresh.welcome.connectionID, now: clock.nowMilliseconds())
        c.check(accepted != nil, "fresh UI accepts ReturnHome")
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "recovery waits for HomeVisible, not Accepted")
        c.check(s.returnHome(requestID, on: fresh.ui, connectionID: fresh.welcome.connectionID, now: clock.nowMilliseconds()) != nil, "fresh UI publishes home readback")
        e = s.arbiter.evaluate(env)
        c.equal(e.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "fresh UI HomeVisible completes recovery")
        c.equal(s.launcher.launches.count, 1, "still exactly one launch")
        c.equal(s.ledger.allTickets.first?.launchCount, 1, "ticket records exactly one launch")
    }

    // MARK: 7. Strong return: detached, card-only termination, new generation

    private static func strongReturnDetachedAndNewGeneration(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(700_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("strong"))
        c.check(s.arbiter.requestReturn(gameEpoch: s.gameEpoch, reason: .strongReturn, now: clock.nowMilliseconds()), "strong return accepted while game runs")
        c.equal(s.arbiter.cardStates[s.gameID], .returnedRunning, "strong return card = returnedWhileRunning")
        c.equal(s.core.gameState.phase, .detached, "strong return marks the generation detached")
        c.equal(s.core.gameState.gameEpoch, s.gameEpoch, "detached generation keeps its epoch")
        c.equal(s.core.gameState.displayAllowed, true, "detached generation no longer blocks display")

        var e = s.arbiter.evaluate(s.bothAlive)
        guard let requestID = dispatchedRequestID(e.events) else {
            c.check(false, "strong return dispatches ReturnHome to original UI")
            return
        }
        c.equal(e.status, .awaitingHome(gameEpoch: s.gameEpoch, requestID: requestID), "strong return awaiting home")
        let request = s.core.returnRecord(requestID)!.request
        c.equal(request.reason, .strongReturn, "strong return reason carried")
        c.equal(request.gameEpoch, s.gameEpoch, "strong return carries gameEpoch")
        c.equal(s.launcher.launches.count, 0, "strong return uses the live UI, no launch")
        c.check(s.accept(request, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds()) != nil, "strong return accepted by UI")
        c.check(s.returnHome(requestID, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds()) != nil, "strong return home readback")
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "strong return completed by HomeVisible")
        c.equal(s.arbiter.cardStates[s.gameID], .returnedRunning, "game still running: card still returnedRunning")
        c.equal(s.core.returnRequestCount, 1, "one strong-return request")

        // User starts a new page while the detached game is still running.
        s.ownerUI.noteRoute(3, windowState: .key, interactive: true)
        c.equal(s.core.recordRoute(connectionID: s.ownerConnectionID, routeEpoch: 3, windowState: .key, interactive: true), .applied, "new page route observed")

        // The detached game later terminates: only the card changes.
        c.check(s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds()), "detached game termination accepted")
        c.equal(s.arbiter.cardStates[s.gameID], .canContinue, "detached termination sets card canContinue")
        c.equal(s.core.gameState.phase, .idle, "terminated detached generation leaves supervised state")
        c.check(s.arbiter.eventLog.contains(.cardUpdated(gameID: s.gameID, state: .canContinue)), "card update event recorded")
        let afterTerm = s.arbiter.evaluate(s.bothAlive)
        c.equal(afterTerm.status, .completed(gameEpoch: s.gameEpoch, requestID: requestID), "termination after strong return does not re-enter recovery")
        c.equal(afterTerm.events, [], "termination after strong return emits no new work")
        c.equal(s.core.returnRequestCount, 1, "termination after strong return issues no second ReturnHome")
        c.equal(s.ownerUI.acceptedCount, 1, "UI not asked again")
        c.equal(s.core.connectionView(for: s.ownerUI.uiInstanceID)?.routeEpoch, 3, "new playback route untouched")

        // "Continue game" creates a new generation; old generation is superseded.
        c.check(s.arbiter.beginGame(
            gameEpoch: 2, gameID: s.gameID, ownerUI: s.ownerUI.uiInstanceID,
            gameProcess: s.gameProcess, now: clock.nowMilliseconds()), "continue game creates a new generation")
        c.equal(s.arbiter.cardStates[s.gameID], .playing, "new generation card playing")
        c.equal(s.core.gameState.phase, .active, "new generation supervised active")
        c.equal(s.core.gameState.gameEpoch, 2, "new generation epoch is 2")
        c.check(!s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds()), "old generation termination is ignored after supersede")
        c.check(s.arbiter.eventLog.contains(.ignoredStaleGeneration(s.gameEpoch)), "stale generation termination logged")
        c.equal(s.arbiter.cardStates[s.gameID], .playing, "stale termination does not touch new card")
        c.equal(s.core.returnRequestCount, 1, "stale termination issues no ReturnHome")

        // New generation ends: a new recovery (new ticket, new request) is allowed.
        c.check(s.arbiter.noteGameTerminated(gameEpoch: 2, now: clock.nowMilliseconds()), "new generation termination accepted")
        e = s.arbiter.evaluate(s.bothAlive)
        guard let requestID2 = dispatchedRequestID(e.events) else {
            c.check(false, "new generation termination dispatches a new ReturnHome")
            return
        }
        c.check(requestID2 != requestID, "new generation uses a new request ID")
        c.equal(s.core.returnRequestCount, 2, "new generation gets its own ReturnHome")
        c.equal(s.core.returnRecord(requestID2)?.request.gameEpoch, 2, "new request carries gameEpoch 2")
        c.equal(s.core.returnRecord(requestID2)?.request.expectedRouteEpoch, 4, "new request expects route 4 from route 3")
        let request2 = s.core.returnRecord(requestID2)!.request
        c.check(s.accept(request2, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds()) != nil, "new generation request accepted")
        c.check(s.returnHome(requestID2, on: s.ownerUI, connectionID: s.ownerConnectionID, now: clock.nowMilliseconds()) != nil, "new generation home readback")
        e = s.arbiter.evaluate(s.bothAlive)
        c.equal(e.status, .completed(gameEpoch: 2, requestID: requestID2), "new generation recovery completes")
        c.equal(s.ledger.allTickets.count, 2, "one ticket per generation")
    }

    // MARK: 8. Locked / no display / maintenance / user quit pause auto-launch

    private static func pauseConditions(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(800_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("pauses"))
        c.check(s.core.disconnect(connectionID: s.ownerConnectionID), "owner connection dropped for pause scenario")
        s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds())
        let baseProcesses = [s.gameProcess]
        let blocked: [(RecoveryEnvironment, RecoveryWait, String)] = [
            (RecoveryEnvironment(liveProcesses: baseProcesses, desktop: .locked), .desktop(.locked), "locked screen pauses auto-launch"),
            (RecoveryEnvironment(liveProcesses: baseProcesses, desktop: .noDisplay), .desktop(.noDisplay), "no display pauses auto-launch"),
            (RecoveryEnvironment(liveProcesses: baseProcesses, desktop: .loggedOut), .desktop(.loggedOut), "logged out pauses auto-launch"),
            (RecoveryEnvironment(liveProcesses: baseProcesses, desktop: .unknown), .desktop(.unknown), "unknown display state pauses auto-launch"),
            (RecoveryEnvironment(liveProcesses: baseProcesses, maintenance: true), .maintenance, "maintenance pauses auto-launch"),
            (RecoveryEnvironment(liveProcesses: baseProcesses, userQuit: true), .userQuit, "explicit user quit pauses auto-launch"),
        ]
        for (env, expectedWait, name) in blocked {
            let e = s.arbiter.evaluate(env)
            c.equal(e.status, .waiting(expectedWait), name)
            c.equal(s.launcher.launches.count, 0, "\(name): no launch")
            c.equal(s.ledger.allTickets.count, 0, "\(name): no ticket burned")
        }
        c.equal(s.core.returnRequestCount, 0, "paused conditions never dispatch ReturnHome")

        // Pausing does not consume the launch budget: once cleared, launch once.
        let cleared = s.arbiter.evaluate(s.nobodyAlive)
        guard case .awaitingReady(let epoch, let recoveryID) = cleared.status else {
            c.check(false, "clearing pauses allows exactly one launch")
            return
        }
        c.equal(epoch, s.gameEpoch, "launch after unpause belongs to the generation")
        c.equal(s.launcher.launches.count, 1, "one launch after all pauses clear")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.recoveryID, recoveryID, "ticket matches launch")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.launchCount, 1, "launch count is one")
    }

    // MARK: 9. Launch timeout reconciles then stops (no restart loop)

    private static func launchTimeoutNoRestartLoop(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(900_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("launch-timeout"))
        c.check(s.core.disconnect(connectionID: s.ownerConnectionID), "owner connection dropped for launch timeout")
        s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds())
        var e = s.arbiter.evaluate(s.gameOnly)
        guard case .awaitingReady(let epoch, let recoveryID) = e.status else {
            c.check(false, "launch issued before timeout")
            return
        }
        c.equal(epoch, s.gameEpoch, "launch epoch")
        c.equal(s.launcher.launches.count, 1, "one launch")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.deadlineMilliseconds, clock.nowMilliseconds() + 10_000, "cold start deadline is +10 s")

        clock.advance(9_999)
        e = s.arbiter.evaluate(s.gameOnly)
        c.equal(e.status, .awaitingReady(gameEpoch: s.gameEpoch, recoveryID: recoveryID), "still awaiting ready at +9999 ms")
        c.equal(s.launcher.launches.count, 1, "no second launch before timeout")

        clock.advance(1)
        e = s.arbiter.evaluate(s.gameOnly)
        c.equal(e.status, .timedOut(gameEpoch: s.gameEpoch, reason: .uiUnavailable), "launch timeout reconciles then stops")
        c.check(e.events.contains(.recoveryTimedOut(gameEpoch: s.gameEpoch, recoveryID: recoveryID, reason: .uiUnavailable)), "timeout event emitted")
        c.equal(s.ledger.ticket(for: s.gameEpoch)?.phase, .timedOut, "ticket timedOut")
        c.equal(s.launcher.launches.count, 1, "timeout never relaunches")
        c.equal(s.core.returnRequestCount, 0, "no UI was Ready so no ReturnHome was issued")

        let later = s.arbiter.evaluate(s.gameOnly)
        c.equal(later.status, .timedOut(gameEpoch: s.gameEpoch, reason: .uiUnavailable), "timeout stays terminal")
        c.equal(later.events, [], "no work after timeout")
        c.equal(s.launcher.launches.count, 1, "still one launch long after timeout")

        // Restart: the persisted ticket remains terminal; a new arbiter does not launch.
        let launcher2 = FakeRecoveryLauncher()
        let arbiter2 = RecoveryArbiter(clock: clock, coordinator: s.core, ledger: s.ledger, launcher: launcher2)
        c.check(arbiter2.beginGame(
            gameEpoch: s.gameEpoch, gameID: s.gameID, ownerUI: s.ownerUI.uiInstanceID,
            ownerProcess: s.ownerProcess, gameProcess: s.gameProcess,
            now: clock.nowMilliseconds()), "restart after launch timeout rebinds")
        c.check(arbiter2.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds()), "restart termination")
        let restart = arbiter2.evaluate(s.gameOnly)
        c.equal(restart.status, .timedOut(gameEpoch: s.gameEpoch, reason: .uiUnavailable), "restart sees terminal ticket")
        c.equal(launcher2.launches.count, 0, "restart after launch timeout launches nothing")

        // A late UI with the old launch ticket never gets a ReturnHome.
        guard let late = s.connectUI(pid: 5_007, launchTicket: recoveryID) else {
            c.check(false, "late UI with old launch ticket connects")
            return
        }
        guard let lateProcess = s.peerProcess(of: late.ui) else {
            c.check(false, "late UI process identity available")
            return
        }
        let lateEval = arbiter2.evaluate(RecoveryEnvironment(liveProcesses: [lateProcess, s.gameProcess]))
        c.equal(lateEval.status, .timedOut(gameEpoch: s.gameEpoch, reason: .uiUnavailable), "late Ready does not revive a timed-out recovery")
        c.equal(s.core.returnRequestCount, 0, "late UI receives no ReturnHome after timeout")
        c.equal(late.ui.acceptedCount, 0, "late UI never accepts a request")
    }

    // MARK: 10. Launch failure is terminal (no retry loop)

    private static func launchFailureNoRetry(_ c: inout CheckRunner) {
        let clock = ManualCoordinationClock(1_000_000)
        let s = RecoveryScene(clock: clock, directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("launch-failure"))
        c.check(s.core.disconnect(connectionID: s.ownerConnectionID), "owner connection dropped for launch failure")
        s.arbiter.noteGameTerminated(gameEpoch: s.gameEpoch, now: clock.nowMilliseconds())
        s.launcher.accepts = false
        var e = s.arbiter.evaluate(s.gameOnly)
        c.equal(e.status, .timedOut(gameEpoch: s.gameEpoch, reason: .uiUnavailable), "launcher refusal is terminal")
        c.check(e.events.contains(.launchFailed(gameEpoch: s.gameEpoch, recoveryID: s.ledger.ticket(for: s.gameEpoch)?.recoveryID ?? UUID(), reason: .uiUnavailable)), "launchFailed event")
        c.equal(s.launcher.launches.count, 1, "one launch attempt")
        e = s.arbiter.evaluate(s.gameOnly)
        c.equal(e.status, .timedOut(gameEpoch: s.gameEpoch, reason: .uiUnavailable), "launch failure stays terminal")
        c.equal(s.launcher.launches.count, 1, "launch failure is not retried")
    }

    // MARK: 11. Ticket ledger: one registration per gameEpoch

    private static func ticketLedgerIsOnePerEpoch(_ c: inout CheckRunner) throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("ledger-register")
        let first = RecoveryTicketLedger(directory: dir)
        let id1 = UUID(), id2 = UUID()
        let r1 = first.register(gameEpoch: 3, recoveryID: id1, now: 100, deadline: 10_100)
        c.check(r1.inserted, "first registration inserts a ticket")
        c.equal(r1.ticket.recoveryID, id1, "first ticket keeps its recoveryID")
        c.equal(r1.ticket.deadlineMilliseconds, 10_100, "first ticket keeps its deadline")
        let r2 = first.register(gameEpoch: 3, recoveryID: id2, now: 200, deadline: 10_200)
        c.check(!r2.inserted, "second registration for the same epoch is not inserted")
        c.equal(r2.ticket.recoveryID, id1, "second registration returns the existing ticket")
        c.equal(r2.ticket.deadlineMilliseconds, 10_100, "second registration does not refresh the deadline")
        let other = RecoveryTicketLedger(directory: dir)
        let r3 = other.register(gameEpoch: 3, recoveryID: UUID(), now: 300, deadline: 10_300)
        c.check(!r3.inserted, "another ledger instance sees the persisted registration")
        c.equal(other.ticket(for: 3)?.recoveryID, id1, "another ledger instance returns the same recovery")
        var updated = r1.ticket
        updated.phase = .awaitingReady
        updated.launchCount = 1
        other.update(updated)
        c.equal(first.ticket(for: 3)?.phase, .awaitingReady, "ledger update is visible to other instances")
        c.equal(first.ticket(for: 3)?.launchCount, 1, "ledger launchCount persisted")
        let r4 = first.register(gameEpoch: 4, recoveryID: UUID(), now: 400, deadline: 10_400)
        c.check(r4.inserted, "a different epoch registers independently")
        c.equal(first.allTickets.count, 2, "ledger holds one ticket per epoch")

        // Eight independent processes race to register the same gameEpoch:
        // exactly one inserts, seven observe the existing ticket. No barrier
        // is needed: a late process still sees the persisted winner.
        let raceDir = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("ledger-race")
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        var processes: [Process] = []
        for tag in 0..<8 {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["--child-register", raceDir.path, "77", "\(tag)"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            processes.append(process)
        }
        for process in processes { process.waitUntilExit() }
        let statuses = processes.map(\.terminationStatus)
        c.equal(statuses.filter { $0 == 0 }.count, 1, "exactly one of eight processes inserted the recovery ticket")
        c.equal(statuses.filter { $0 == 42 }.count, 7, "seven processes saw the already-registered ticket")
        let raceLedger = RecoveryTicketLedger(directory: raceDir)
        c.equal(raceLedger.allTickets.count, 1, "multi-process race leaves one ticket for the epoch")
        let winnerFiles = (try? FileManager.default.contentsOfDirectory(atPath: raceDir.path))?
            .filter { $0.hasPrefix("race-winner-") } ?? []
        c.equal(winnerFiles.count, 1, "exactly one process recorded a winner file")
        if let winner = winnerFiles.first,
           let winnerID = try? String(contentsOf: raceDir.appendingPathComponent(winner), encoding: .utf8) {
            c.equal(raceLedger.ticket(for: 77)?.recoveryID.uuidString, winnerID, "winner's recoveryID is the persisted ticket's recoveryID")
            c.equal(raceLedger.ticket(for: 77)?.deadlineMilliseconds, 11_000 + Int64(winner.dropFirst("race-winner-".count))!, "winner's deadline is the persisted deadline")
        } else {
            c.check(false, "winner file readable")
        }
    }
}
