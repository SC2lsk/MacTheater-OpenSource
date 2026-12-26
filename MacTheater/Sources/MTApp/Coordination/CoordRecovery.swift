// SPDX-License-Identifier: GPL-3.0-or-later
//
// RFC 0004 §3 "恢复仲裁" and §7 T131.
//
// The arbiter decides whether a game-ending / strong-return recovery may:
//   - talk to the original UI instance only (while its verified process lives),
//   - wait for consent when another UI exists but the original is gone,
//   - pause for locked / display-less / maintenance / explicit-user-quit,
//   - atomically register (gameEpoch, recoveryID, deadline), launch once,
//     wait for a fresh UI handshake + Ready, then issue ReturnHome,
//   - complete only when the coordinator has verified HomeVisible.
//
// Process identity is injected (`RecoveryEnvironment.liveProcesses`); a dropped
// connection is never treated as process death and a PID is never sufficient.
// There is no process launch here: `RecoveryLaunching` is the only side effect.
import Foundation
import Darwin

enum RecoveryReadinessSource: String, Equatable, Sendable {
    case hdmi
    case loginItem
    case uiRestart
    case manualOpen
}

enum DesktopAvailability: Equatable, Sendable {
    case available
    case locked
    case noDisplay
    case loggedOut
    case unknown
}

/// Injected probes for one evaluation tick. `liveProcesses` is the verified
/// OS identity list: membership of the *whole* identity tuple is liveness.
/// An empty list means the arbiter can verify neither UI nor game process as
/// alive, so it treats a recorded identity as gone (identity unknown never
/// causes a launch by itself; a recorded and missing identity does).
struct RecoveryEnvironment: Equatable, Sendable {
    var liveProcesses: [CoordProcessIdentity]
    var desktop: DesktopAvailability
    var maintenance: Bool
    var userQuit: Bool
    /// Explicit consent to rebind to one already-running substitute UI.
    var authorizedSubstituteUI: UUID?

    init(
        liveProcesses: [CoordProcessIdentity] = [],
        desktop: DesktopAvailability = .available,
        maintenance: Bool = false,
        userQuit: Bool = false,
        authorizedSubstituteUI: UUID? = nil
    ) {
        self.liveProcesses = liveProcesses
        self.desktop = desktop
        self.maintenance = maintenance
        self.userQuit = userQuit
        self.authorizedSubstituteUI = authorizedSubstituteUI
    }
}

enum GameCardState: String, Codable, Equatable, Sendable {
    case idle
    case playing
    /// Strong return succeeded while the game is still running.
    case returnedRunning
    /// The detached game later terminated: the card offers "continue game".
    case canContinue
}

struct RecoveryGameRecord: Equatable, Sendable {
    let gameID: UUID
    let gameEpoch: UInt64
    let ownerUI: UUID
    let ownerProcess: CoordProcessIdentity
    var gameProcess: CoordProcessIdentity?
    var phase: CoordGamePhase
    var terminated: Bool
    var terminatedAtMilliseconds: Int64?
    var returnRequested: Bool
    var returnReason: CoordReturnReason?
    var homeVerified: Bool
}

struct RecoveryEvaluation: Equatable, Sendable {
    let events: [RecoveryEvent]
    let status: RecoveryStatus
}

enum RecoveryStatus: Equatable, Sendable {
    case idle
    case supervised
    case waiting(RecoveryWait)
    case awaitingReady(gameEpoch: UInt64, recoveryID: UUID)
    case awaitingHome(gameEpoch: UInt64, requestID: UUID)
    case completed(gameEpoch: UInt64, requestID: UUID)
    case timedOut(gameEpoch: UInt64, reason: CoordReason)
}

enum RecoveryWait: Equatable, Sendable {
    /// Original UI process is verified alive but no connection is present.
    case originalUnresponsive(UUID)
    /// Original UI process is alive, connection present, but not Ready.
    case originalNotReady(UUID)
    /// Original UI is gone and another UI exists without explicit consent.
    case waitingForConsent
    /// Consent names a substitute UI that exists but is not Ready.
    case substituteNotReady(UUID)
    case desktop(DesktopAvailability)
    case maintenance
    case userQuit
    case launchAwaitingReady(recoveryID: UUID)
    case awaitingHome(requestID: UUID)
    case terminal(CoordReason)
}

enum RecoveryEvent: Equatable, Sendable {
    case readyNoted(source: RecoveryReadinessSource, activated: Bool)
    case gameEndedDetected(gameEpoch: UInt64)
    case cardUpdated(gameID: UUID, state: GameCardState)
    case recoveryRegistered(gameEpoch: UInt64, recoveryID: UUID, deadlineMilliseconds: Int64)
    case launchIssued(gameEpoch: UInt64, recoveryID: UUID)
    case launchFailed(gameEpoch: UInt64, recoveryID: UUID, reason: CoordReason)
    case returnHomeDispatched(gameEpoch: UInt64, requestID: UUID, targetUI: UUID)
    case homeVerified(gameEpoch: UInt64, requestID: UUID)
    case recoveryTimedOut(gameEpoch: UInt64, recoveryID: UUID, reason: CoordReason)
    case ignoredStaleGeneration(UInt64)
}

protocol RecoveryLaunching: AnyObject {
    /// Start a new UI process. The receiver must treat the boolean as "launch
    /// request accepted", never as a handshake, Ready or home receipt.
    func launchUI(recoveryID: UUID, gameEpoch: UInt64) -> Bool
}

// MARK: - Recovery ticket ledger

enum RecoveryTicketPhase: String, Codable, Equatable, Sendable {
    /// Registered, launch not yet issued (crash window between register/launch).
    case registered
    /// Launch issued; waiting for a fresh instance with this launch ticket to
    /// handshake and become Ready, up to the deadline.
    case awaitingReady
    /// ReturnHome issued; waiting for the coordinator to verify HomeVisible.
    case homeDispatched
    case completed
    case timedOut
}

/// Persisted `(gameEpoch, recoveryID, deadline)` registration. One ticket per
/// gameEpoch, ever. Registration and updates are serialised by a sidecar
/// `flock`, so two independent arbiters/processes cannot both register a
/// launch for one generation. A timed-out ticket is terminal: no restart loop.
struct RecoveryTicket: Codable, Equatable, Sendable {
    let gameEpoch: UInt64
    let recoveryID: UUID
    let registeredAtMilliseconds: Int64
    var deadlineMilliseconds: Int64
    var phase: RecoveryTicketPhase
    var launchCount: Int
    var targetUI: UUID?
    var homeRequestID: UUID?
    var timeoutReason: CoordReason?
}

final class RecoveryTicketLedger {
    let directory: URL
    private let ticketsURL: URL
    private let mutexURL: URL

    init(directory: URL) {
        self.directory = directory
        self.ticketsURL = directory.appendingPathComponent("recovery-tickets.json")
        self.mutexURL = directory.appendingPathComponent("recovery-tickets.lock")
    }

    func ticket(for gameEpoch: UInt64) -> RecoveryTicket? {
        loadUnlocked().first { $0.gameEpoch == gameEpoch }
    }

    var allTickets: [RecoveryTicket] { loadUnlocked() }

    /// Atomically register. If this gameEpoch already has a ticket (any phase),
    /// the existing ticket is returned and `inserted` is false.
    @discardableResult
    func register(
        gameEpoch: UInt64, recoveryID: UUID, now: Int64, deadline: Int64
    ) -> (ticket: RecoveryTicket, inserted: Bool) {
        withMutex {
            var all = loadUnlocked()
            if let existing = all.first(where: { $0.gameEpoch == gameEpoch }) {
                return (existing, false)
            }
            let ticket = RecoveryTicket(
                gameEpoch: gameEpoch, recoveryID: recoveryID,
                registeredAtMilliseconds: now, deadlineMilliseconds: deadline,
                phase: .registered, launchCount: 0, targetUI: nil,
                homeRequestID: nil, timeoutReason: nil)
            all.append(ticket)
            all.sort { $0.gameEpoch < $1.gameEpoch }
            persistUnlocked(all)
            return (ticket, true)
        }
    }

    func update(_ ticket: RecoveryTicket) {
        withMutex {
            var all = loadUnlocked()
            if let index = all.firstIndex(where: { $0.gameEpoch == ticket.gameEpoch }) {
                all[index] = ticket
            } else {
                all.append(ticket)
            }
            all.sort { $0.gameEpoch < $1.gameEpoch }
            persistUnlocked(all)
        }
    }

    private func withMutex<T>(_ body: () -> T) -> T {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = open(mutexURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return body() }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        var attempts = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno != EWOULDBLOCK && errno != EAGAIN { break }
            attempts += 1
            if attempts > 2_000 { break }
            usleep(1_000)
        }
        return body()
    }

    private func loadUnlocked() -> [RecoveryTicket] {
        guard let data = try? Data(contentsOf: ticketsURL) else { return [] }
        return (try? JSONDecoder().decode([RecoveryTicket].self, from: data)) ?? []
    }

    private func persistUnlocked(_ tickets: [RecoveryTicket]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(tickets) else { return }
        let temporary = directory.appendingPathComponent(
            ".recovery-tickets.\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: [.atomic])
            _ = chmod(temporary.path, 0o600)
            if rename(temporary.path, ticketsURL.path) != 0 {
                try? FileManager.default.removeItem(at: temporary)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
        }
    }
}

// MARK: - Arbiter

final class RecoveryArbiter {
    struct Configuration: Equatable, Sendable {
        /// Total budget from registration to a new UI being Ready. Also used
        /// as the deadline for dispatching to an already-live original UI.
        var launchDeadlineMilliseconds: Int64 = CoordinationBudget.coldStartMilliseconds
    }

    let clock: any CoordinationClock
    let coordinator: UICoordinationCore
    let ledger: RecoveryTicketLedger
    let launcher: any RecoveryLaunching
    let configuration: Configuration

    private(set) var currentGame: RecoveryGameRecord?
    private(set) var cardStates: [UUID: GameCardState] = [:]
    private(set) var readinessNotes: [(source: RecoveryReadinessSource, atMilliseconds: Int64)] = []
    private(set) var eventLog: [RecoveryEvent] = []
    private(set) var lastStatus: RecoveryStatus = .idle
    private(set) var pendingOriginalUnresponsiveSince: Int64?
    private(set) var supersededEpochs: Set<UInt64> = []

    init(
        clock: any CoordinationClock,
        coordinator: UICoordinationCore,
        ledger: RecoveryTicketLedger,
        launcher: any RecoveryLaunching,
        configuration: Configuration = Configuration()
    ) {
        self.clock = clock
        self.coordinator = coordinator
        self.ledger = ledger
        self.launcher = launcher
        self.configuration = configuration
    }

    // MARK: Host facts

    /// Start supervising one game generation. The original UI owner and its
    /// verified process identity come from the coordinator's live connection.
    @discardableResult
    func beginGame(
        gameEpoch: UInt64,
        gameID: UUID,
        ownerUI: UUID,
        ownerProcess: CoordProcessIdentity? = nil,
        gameProcess: CoordProcessIdentity?,
        now: Int64
    ) -> Bool {
        // A live connection is the preferred source of the verified owner
        // identity. After a coordinator/arbiter restart the connection may be
        // gone; the persisted owner identity is then supplied explicitly.
        let resolvedOwner: CoordProcessIdentity
        if let connection = coordinator.connectionView(for: ownerUI) {
            resolvedOwner = connection.peer.process
        } else if let ownerProcess {
            resolvedOwner = ownerProcess
        } else {
            return false
        }
        if let existing = currentGame {
            if existing.gameEpoch == gameEpoch { return false }
            // A still-owned active generation must finish first; a detached or
            // ended one may be superseded by "continue game" (new generation).
            if existing.phase == .active && !existing.terminated { return false }
            supersededEpochs.insert(existing.gameEpoch)
        }
        currentGame = RecoveryGameRecord(
            gameID: gameID, gameEpoch: gameEpoch, ownerUI: ownerUI,
            ownerProcess: resolvedOwner, gameProcess: gameProcess,
            phase: .active, terminated: false, terminatedAtMilliseconds: nil,
            returnRequested: false, returnReason: nil, homeVerified: false)
        cardStates[gameID] = .playing
        pendingOriginalUnresponsiveSince = nil
        coordinator.updateGameState(CoordGameState(
            gameID: gameID, gameEpoch: gameEpoch, phase: .active, ownerUI: ownerUI))
        return true
    }

    /// Termination notification for a generation. A strong-returned (detached)
    /// generation only updates its card; it never triggers a second return.
    /// Stale or superseded epochs are ignored.
    @discardableResult
    func noteGameTerminated(gameEpoch: UInt64, now: Int64) -> Bool {
        if supersededEpochs.contains(gameEpoch) {
            eventLog.append(.ignoredStaleGeneration(gameEpoch))
            return false
        }
        guard var game = currentGame, game.gameEpoch == gameEpoch, !game.terminated else { return false }
        game.terminated = true
        game.terminatedAtMilliseconds = now
        currentGame = game
        var events: [RecoveryEvent] = []
        applyTermination(game: game, events: &events)
        eventLog.append(contentsOf: events)
        return true
    }

    /// Explicit return (strong return / emergency / user-requested). While the
    /// game is still running this generation is marked detached first; later
    /// termination only updates the card.
    @discardableResult
    func requestReturn(gameEpoch: UInt64, reason: CoordReturnReason, now: Int64) -> Bool {
        guard var game = currentGame, game.gameEpoch == gameEpoch else { return false }
        let newlyRequested = !game.returnRequested
        game.returnRequested = true
        if game.returnReason == nil { game.returnReason = reason }
        if !game.terminated && game.phase == .active {
            game.phase = .detached
            if cardStates[game.gameID] == .playing || cardStates[game.gameID] == nil {
                cardStates[game.gameID] = .returnedRunning
                eventLog.append(.cardUpdated(gameID: game.gameID, state: .returnedRunning))
            }
            coordinator.updateGameState(CoordGameState(
                gameID: game.gameID, gameEpoch: game.gameEpoch,
                phase: .detached, ownerUI: game.ownerUI))
        }
        currentGame = game
        return newlyRequested
    }

    /// HDMI reconnect, login item, UI restart or manual open. Always a
    /// readiness note only: no activation, no focus change, no launch by itself.
    @discardableResult
    func noteReadiness(_ source: RecoveryReadinessSource, now: Int64) -> RecoveryEvent {
        readinessNotes.append((source: source, atMilliseconds: now))
        let event = RecoveryEvent.readyNoted(source: source, activated: false)
        eventLog.append(event)
        return event
    }

    // MARK: Evaluation

    /// One deterministic evaluation tick over injected facts. All side effects
    /// are: ledger register/update, launcher once, coordinator dispatch.
    @discardableResult
    func evaluate(_ env: RecoveryEnvironment) -> RecoveryEvaluation {
        var out: [RecoveryEvent] = []
        coordinator.tick()
        let now = clock.nowMilliseconds()

        // A verified game process that is no longer in the live identity set
        // is treated as terminated (termination notice + identity recheck).
        if var game = currentGame, !game.terminated,
           let process = game.gameProcess, !env.liveProcesses.contains(process) {
            game.terminated = true
            game.terminatedAtMilliseconds = now
            currentGame = game
            out.append(.gameEndedDetected(gameEpoch: game.gameEpoch))
            applyTermination(game: game, events: &out)
        }
        guard let game = currentGame else {
            lastStatus = .idle
            return finish(out)
        }

        if let ticket = ledger.ticket(for: game.gameEpoch) {
            switch ticket.phase {
            case .completed:
                lastStatus = .completed(gameEpoch: game.gameEpoch, requestID: ticket.homeRequestID ?? UUID())
            case .timedOut:
                lastStatus = .timedOut(gameEpoch: game.gameEpoch, reason: ticket.timeoutReason ?? .homeTimeout)
            case .registered:
                lastStatus = handleRegistered(ticket, game: game, env: env, now: now, events: &out)
            case .awaitingReady:
                lastStatus = handleAwaitingReady(ticket, game: game, now: now, events: &out)
            case .homeDispatched:
                lastStatus = handleHomeDispatched(ticket, game: game, now: now, events: &out)
            }
            return finish(out)
        }

        if !game.terminated && !game.returnRequested {
            // Game still running, no return requested: only a supervised idle
            // state. HDMI/login/UI-restart notes do not activate anything.
            lastStatus = .supervised
            return finish(out)
        }

        lastStatus = handleNoTicket(game: game, env: env, now: now, events: &out)
        return finish(out)
    }

    private func finish(_ events: [RecoveryEvent]) -> RecoveryEvaluation {
        eventLog.append(contentsOf: events)
        return RecoveryEvaluation(events: events, status: lastStatus)
    }

    // MARK: Termination side effects

    private func applyTermination(game: RecoveryGameRecord, events: inout [RecoveryEvent]) {
        let card: GameCardState = game.phase == .detached ? .canContinue : .idle
        if cardStates[game.gameID] != card {
            cardStates[game.gameID] = card
            events.append(.cardUpdated(gameID: game.gameID, state: card))
        }
        // No supervised generation is running any more. A strong-returned
        // generation's card is "continue"; no second return is issued here.
        coordinator.updateGameState(.idle)
    }

    // MARK: No-ticket path

    private func handleNoTicket(
        game: RecoveryGameRecord, env: RecoveryEnvironment, now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        let all = coordinator.allConnectionViews().filter { env.liveProcesses.contains($0.peer.process) }
        let original = all.first {
            $0.uiInstanceID == game.ownerUI && $0.peer.process == game.ownerProcess
        }
        let others = all.filter { $0.connectionID != original?.connectionID }
        let ownerAlive = env.liveProcesses.contains(game.ownerProcess)

        if ownerAlive {
            if let original, original.isReady, original.grantedCapabilities.contains(.homeReadback) {
                return startHomeOnExisting(game: game, target: original, now: now, events: &events)
            }
            if pendingOriginalUnresponsiveSince == nil { pendingOriginalUnresponsiveSince = now }
            return .waiting(original == nil ? .originalUnresponsive(game.ownerUI) : .originalNotReady(game.ownerUI))
        }

        // The verified original UI process is gone (PID reuse shows up as a
        // different identity tuple, never as equality).
        if !others.isEmpty {
            guard let authorized = env.authorizedSubstituteUI,
                  let target = others.first(where: { $0.uiInstanceID == authorized }) else {
                return .waiting(.waitingForConsent)
            }
            guard target.isReady, target.grantedCapabilities.contains(.homeReadback) else {
                return .waiting(.substituteNotReady(authorized))
            }
            return startHomeOnExisting(game: game, target: target, now: now, events: &events)
        }

        // No usable UI at all: respect every explicit pause before launching.
        if env.desktop != .available { return .waiting(.desktop(env.desktop)) }
        if env.maintenance { return .waiting(.maintenance) }
        if env.userQuit { return .waiting(.userQuit) }

        let registered = ledger.register(
            gameEpoch: game.gameEpoch, recoveryID: UUID(), now: now,
            deadline: now + configuration.launchDeadlineMilliseconds)
        if registered.inserted {
            events.append(.recoveryRegistered(
                gameEpoch: game.gameEpoch, recoveryID: registered.ticket.recoveryID,
                deadlineMilliseconds: registered.ticket.deadlineMilliseconds))
        }
        let ticket = registered.ticket
        guard ticket.launchCount == 0, ticket.phase == .registered else {
            // An existing ticket is resumed by the ticket-driven path on the
            // next evaluation; do not launch a second time here.
            return .waiting(.launchAwaitingReady(recoveryID: ticket.recoveryID))
        }
        return launchOnce(ticket, game: game, now: now, events: &events)
    }

    /// Dispatch to an already-live UI (original or explicitly authorised
    /// substitute). Registers the ticket first so concurrent triggers collapse
    /// into one recovery for this generation.
    private func startHomeOnExisting(
        game: RecoveryGameRecord, target: CoordUIConnectionView, now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        let registered = ledger.register(
            gameEpoch: game.gameEpoch, recoveryID: UUID(), now: now,
            deadline: now + configuration.launchDeadlineMilliseconds)
        if registered.inserted {
            events.append(.recoveryRegistered(
                gameEpoch: game.gameEpoch, recoveryID: registered.ticket.recoveryID,
                deadlineMilliseconds: registered.ticket.deadlineMilliseconds))
        }
        return dispatch(ticket: registered.ticket, game: game, target: target, now: now, events: &events)
    }

    // MARK: Ticket path

    private func handleRegistered(
        _ ticket: RecoveryTicket, game: RecoveryGameRecord, env: RecoveryEnvironment,
        now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        if now >= ticket.deadlineMilliseconds {
            return timeOut(ticket, game: game, reason: .uiUnavailable, events: &events)
        }
        // Crash window between register and launch: if a suitable live UI
        // appeared meanwhile, use it; otherwise launch exactly once.
        let live = coordinator.allConnectionViews().filter { env.liveProcesses.contains($0.peer.process) }
        if let original = live.first(where: {
            $0.uiInstanceID == game.ownerUI && $0.peer.process == game.ownerProcess
                && $0.isReady && $0.grantedCapabilities.contains(.homeReadback)
        }) {
            return dispatch(ticket: ticket, game: game, target: original, now: now, events: &events)
        }
        if env.liveProcesses.contains(game.ownerProcess) { return .waiting(.originalUnresponsive(game.ownerUI)) }
        let others = live.filter { $0.uiInstanceID != game.ownerUI }
        if !others.isEmpty {
            guard let authorized = env.authorizedSubstituteUI,
                  let target = others.first(where: { $0.uiInstanceID == authorized }),
                  target.isReady, target.grantedCapabilities.contains(.homeReadback) else {
                return .waiting(.waitingForConsent)
            }
            return dispatch(ticket: ticket, game: game, target: target, now: now, events: &events)
        }
        if env.desktop != .available { return .waiting(.desktop(env.desktop)) }
        if env.maintenance { return .waiting(.maintenance) }
        if env.userQuit { return .waiting(.userQuit) }
        guard ticket.launchCount == 0 else {
            return .waiting(.launchAwaitingReady(recoveryID: ticket.recoveryID))
        }
        return launchOnce(ticket, game: game, now: now, events: &events)
    }

    private func handleAwaitingReady(
        _ ticket: RecoveryTicket, game: RecoveryGameRecord, now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        // A new instance identifies itself with Hello.launchTicket, but the
        // launch ticket is only correlation. The connection must also be
        // Ready, transport-verified in the same login session, and granted
        // homeReadback before ReturnHome is issued.
        if let candidate = coordinator.allConnectionViews().first(where: { view in
            view.isReady && view.launchTicket == ticket.recoveryID
                && view.grantedCapabilities.contains(.homeReadback)
                && view.peer.process.userID == game.ownerProcess.userID
                && view.peer.process.loginSessionID == game.ownerProcess.loginSessionID
        }) {
            return dispatch(ticket: ticket, game: game, target: candidate, now: now, events: &events)
        }
        if now >= ticket.deadlineMilliseconds {
            // "Launch timeout first reconcile": a full re-scan of live Ready
            // connections just happened above; nothing is ready, so time out.
            // No automatic second launch, ever, for this generation.
            return timeOut(ticket, game: game, reason: .uiUnavailable, events: &events)
        }
        return .awaitingReady(gameEpoch: game.gameEpoch, recoveryID: ticket.recoveryID)
    }

    private func handleHomeDispatched(
        _ ticket: RecoveryTicket, game: RecoveryGameRecord, now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        guard let requestID = ticket.homeRequestID, let record = coordinator.returnRecord(requestID) else {
            if now >= ticket.deadlineMilliseconds {
                return timeOut(ticket, game: game, reason: .homeTimeout, events: &events)
            }
            return .waiting(.awaitingHome(requestID: ticket.homeRequestID ?? ticket.recoveryID))
        }
        switch record.status {
        case .returned:
            var updated = ticket
            updated.phase = .completed
            ledger.update(updated)
            if var g = currentGame, g.gameEpoch == game.gameEpoch, !g.homeVerified {
                g.homeVerified = true
                currentGame = g
            }
            events.append(.homeVerified(gameEpoch: game.gameEpoch, requestID: requestID))
            return .completed(gameEpoch: game.gameEpoch, requestID: requestID)
        case .timedOut(let reason):
            return timeOut(ticket, game: game, reason: reason, events: &events)
        case .superseded:
            // Connection/session replaced (e.g. the UI reconnected): reuse the
            // same ticket but a new request ID, only for a Ready connection.
            let target = coordinator.allConnectionViews().first {
                $0.isReady && $0.grantedCapabilities.contains(.homeReadback)
                    && ($0.launchTicket == ticket.recoveryID || $0.uiInstanceID == ticket.targetUI)
            }
            if let target {
                return dispatch(ticket: ticket, game: game, target: target, now: now, events: &events)
            }
            if now >= ticket.deadlineMilliseconds {
                return timeOut(ticket, game: game, reason: .homeTimeout, events: &events)
            }
            return .waiting(.awaitingHome(requestID: requestID))
        case .pending:
            if now >= ticket.deadlineMilliseconds {
                return timeOut(ticket, game: game, reason: .homeTimeout, events: &events)
            }
            return .awaitingHome(gameEpoch: game.gameEpoch, requestID: requestID)
        }
    }

    private func launchOnce(
        _ ticket: RecoveryTicket, game: RecoveryGameRecord, now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        var updated = ticket
        updated.launchCount = 1
        let accepted = launcher.launchUI(recoveryID: ticket.recoveryID, gameEpoch: game.gameEpoch)
        if accepted {
            updated.phase = .awaitingReady
            ledger.update(updated)
            events.append(.launchIssued(gameEpoch: game.gameEpoch, recoveryID: ticket.recoveryID))
            return .awaitingReady(gameEpoch: game.gameEpoch, recoveryID: ticket.recoveryID)
        }
        updated.phase = .timedOut
        updated.timeoutReason = .uiUnavailable
        ledger.update(updated)
        events.append(.launchFailed(gameEpoch: game.gameEpoch, recoveryID: ticket.recoveryID, reason: .uiUnavailable))
        events.append(.recoveryTimedOut(gameEpoch: game.gameEpoch, recoveryID: ticket.recoveryID, reason: .uiUnavailable))
        return .timedOut(gameEpoch: game.gameEpoch, reason: .uiUnavailable)
    }

    private func dispatch(
        ticket: RecoveryTicket, game: RecoveryGameRecord, target: CoordUIConnectionView,
        now: Int64, events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        let draft = CoordReturnDraft(
            requestID: UUID(), taskID: game.gameID, targetUI: target.uiInstanceID,
            sessionID: target.sessionID, ownerEpoch: coordinator.ownerEpoch,
            expectedRouteEpoch: target.routeEpoch + 1, gameEpoch: game.gameEpoch,
            reason: game.returnReason ?? .gameEnded, budget: .warm)
        switch coordinator.dispatchReturnHome(draft) {
        case .issued(let request), .knownProgress(let request, _):
            var updated = ticket
            updated.phase = .homeDispatched
            updated.homeRequestID = request.requestID
            updated.targetUI = target.uiInstanceID
            updated.deadlineMilliseconds = request.deadlineMilliseconds
            ledger.update(updated)
            events.append(.returnHomeDispatched(
                gameEpoch: game.gameEpoch, requestID: request.requestID,
                targetUI: target.uiInstanceID))
            return .awaitingHome(gameEpoch: game.gameEpoch, requestID: request.requestID)
        case .conflict:
            return timeOut(ticket, game: game, reason: .requestConflict, events: &events)
        case .rejected(let reason):
            return timeOut(ticket, game: game, reason: reason, events: &events)
        }
    }

    private func timeOut(
        _ ticket: RecoveryTicket, game: RecoveryGameRecord, reason: CoordReason,
        events: inout [RecoveryEvent]
    ) -> RecoveryStatus {
        var updated = ticket
        updated.phase = .timedOut
        updated.timeoutReason = reason
        ledger.update(updated)
        events.append(.recoveryTimedOut(
            gameEpoch: game.gameEpoch, recoveryID: ticket.recoveryID, reason: reason))
        return .timedOut(gameEpoch: game.gameEpoch, reason: reason)
    }
}
