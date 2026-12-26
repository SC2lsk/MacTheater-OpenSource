// SPDX-License-Identifier: GPL-3.0-or-later
//
// RFC 0004 §3: UI registration and return-home protocol v1, in-memory.
//
// `UICoordinationCore` is the coordinator side: it verifies transport-supplied
// peer facts, negotiates the protocol, owns the one live connection per UI
// instance, issues at most one ReturnHome per request ID and archives receipts
// (`Accepted`, `HomeVisible`, `CleanupResult`) separately.
//
// `UIHandshakeState` is the matching UI-side state machine (Hello / Welcome /
// Ready / Accepted / HomeVisible / CleanupResult). It is deliberately
// AppKit-free: a host would feed it window readback values and send its output
// over the real transport.
//
// Nothing here launches a process, touches a window or reads the clock itself.
import Foundation

typealias CoordConnectionID = UInt64

// MARK: - Wire messages

struct CoordHello: Equatable, Sendable {
    var protocolMajor: UInt16
    var protocolMinor: UInt16
    var buildID: String
    var uiInstanceID: UUID
    var capabilities: CoordCapabilities
    var routeEpoch: UInt64
    /// Correlation with a recovery launch intent only. It is never an
    /// authorization and never a success receipt; the transport-verified peer
    /// identity still decides whether the connection is accepted.
    var launchTicket: UUID?
}

struct CoordWelcome: Equatable, Sendable {
    let sessionID: UUID
    let ownerEpoch: UInt64
    let negotiatedProtocol: CoordProtocolVersion
    let grantedCapabilities: CoordCapabilities
    let gameState: CoordGameState
    let displayAllowed: Bool
    let connectionID: CoordConnectionID
    let issuedAtMilliseconds: Int64
}

struct CoordReject: Equatable, Sendable {
    let reason: CoordReason
    let detail: String
}

enum CoordConnectResult: Equatable, Sendable {
    case welcome(CoordWelcome)
    case rejected(CoordReject)
}

struct CoordReady: Equatable, Sendable {
    var sessionID: UUID
    var uiInstanceID: UUID
    var routeEpoch: UInt64
    var windowState: CoordWindowState
    var interactive: Bool
}

struct CoordReturnHome: Equatable, Sendable {
    var requestID: UUID
    var taskID: UUID
    var ownerEpoch: UInt64
    var sessionID: UUID
    var targetUI: UUID
    var expectedRouteEpoch: UInt64
    var gameEpoch: UInt64?
    var reason: CoordReturnReason
    /// Absolute tick on the coordinator's monotonic clock. Retries keep the
    /// original value; they never refresh the total budget.
    var deadlineMilliseconds: Int64
    /// Snapshot for the wire. Recomputed for a resend; never stored back as a
    /// new deadline.
    var remainingMilliseconds: Int64
    var digest: String
}

struct CoordAccepted: Equatable, Sendable {
    var requestID: UUID
    var uiInstanceID: UUID
    var ownerEpoch: UInt64
    /// Route epoch at acceptance: the request's expectedRouteEpoch minus one.
    var routeEpoch: UInt64
    var gameEpoch: UInt64?
    var acceptedAtMilliseconds: Int64
}

struct CoordHomeVisible: Equatable, Sendable {
    var requestID: UUID
    var uiInstanceID: UUID
    var ownerEpoch: UInt64
    var routeEpoch: UInt64
    var gameEpoch: UInt64?
    var homeVisible: Bool
    var interactive: Bool
    var windowIsFront: Bool
    var blockingOverlay: Bool
    var observedAtMilliseconds: Int64

    /// Only a readback that proves the home page is shown, interactive, the
    /// front window and free of a blocking overlay is success.
    var verified: Bool { homeVisible && interactive && windowIsFront && !blockingOverlay }
}

enum CoordCleanupKind: String, Equatable, Sendable {
    case player
    case browser
    case temporaryOverlay
    case audio
    case other
}

enum CoordCleanupItemResult: String, Equatable, Sendable {
    case stopped
    case stillActive
    case timedOut
    case failed
}

struct CoordCleanupItem: Equatable, Sendable {
    var resourceID: UUID
    var kind: CoordCleanupKind
    var result: CoordCleanupItemResult
    var elapsedMilliseconds: Int64
}

struct CoordCleanupReport: Equatable, Sendable {
    var requestID: UUID
    var uiInstanceID: UUID
    var ownerEpoch: UInt64
    var gameEpoch: UInt64?
    var items: [CoordCleanupItem]
    var totalElapsedMilliseconds: Int64
    var observedAtMilliseconds: Int64
}

// MARK: - Coordinator configuration and views

struct CoordConfiguration: Equatable, Sendable {
    var expectedUserID: UInt32 = 501
    var allowedLoginSessionIDs: Set<UInt64> = [7]
    var allowedSigningIdentities: Set<String> = ["dev-adhoc"]
    var allowedExecutableIdentities: Set<String> = ["/dev/MacTheater.app/Contents/MacOS/MacTheater"]
    var allowedChannels: Set<CoordChannel> = [.development, .release]
    var supportedCapabilities: CoordCapabilities = [.homeReadback, .cleanupReport, .windowReadback, .displayControl]
    var protocolMajor: UInt16 = 1
    var protocolMinorRange: ClosedRange<UInt16> = 0...2
    var acceptMilliseconds: Int64 = CoordinationBudget.acceptMilliseconds
    var warmReturnMilliseconds: Int64 = CoordinationBudget.warmReturnMilliseconds
    var coldStartMilliseconds: Int64 = CoordinationBudget.coldStartMilliseconds
    var cleanupItemMilliseconds: Int64 = CoordinationBudget.cleanupItemMilliseconds

    static let development = CoordConfiguration()
}

struct CoordUIConnectionView: Equatable, Sendable {
    let connectionID: CoordConnectionID
    let uiInstanceID: UUID
    let sessionID: UUID
    let buildID: String
    let routeEpoch: UInt64
    let windowState: CoordWindowState
    let interactive: Bool
    let isReady: Bool
    let grantedCapabilities: CoordCapabilities
    let launchTicket: UUID?
    let peer: CoordPeer
    let connectedAtMilliseconds: Int64
    let readyAtMilliseconds: Int64?
}

// MARK: - Drafts, progress and outcomes

struct CoordReturnDraft: Equatable, Sendable {
    var requestID: UUID
    var taskID: UUID
    var targetUI: UUID
    var sessionID: UUID
    var ownerEpoch: UInt64
    var expectedRouteEpoch: UInt64
    var gameEpoch: UInt64?
    var reason: CoordReturnReason
    var budget: CoordReturnBudget

    var digest: String {
        CoordReturnDigest.make(
            taskID: taskID, ownerEpoch: ownerEpoch, sessionID: sessionID, targetUI: targetUI,
            expectedRouteEpoch: expectedRouteEpoch, gameEpoch: gameEpoch, reason: reason)
    }
}

enum CoordReturnStatus: Equatable, Sendable {
    case pending
    case returned
    case timedOut(CoordReason)
    case superseded(CoordReason)
}

struct CoordReturnProgress: Equatable, Sendable {
    let requestID: UUID
    let status: CoordReturnStatus
    let accepted: Bool
    let acceptExpired: Bool
    let cleanupReported: Bool
    let cleanupTimedOut: Bool
    let mediaStillActive: Bool
    let warnings: Set<CoordReason>
    let remainingMilliseconds: Int64
    let duplicateReceiptCount: Int
}

enum CoordDispatchOutcome: Equatable, Sendable {
    /// A new request record was created; this is the message to send now.
    case issued(CoordReturnHome)
    /// Same request ID and same semantic digest: the known progress and the
    /// original request (original deadline) are returned. No new cleanup.
    case knownProgress(CoordReturnHome, CoordReturnProgress)
    /// Same request ID, different summary: refused, original record untouched.
    case conflict(requestID: UUID, existingDigest: String)
    case rejected(CoordReason)
}

enum CoordReceiptDisposition: Equatable, Sendable {
    case applied
    case duplicateIgnored
    case dropped(CoordReason)
}

// MARK: - Stored records

enum CoordAcceptState: Equatable, Sendable {
    case awaiting
    case accepted(CoordAccepted)
    case expired
}

enum CoordHomeState: Equatable, Sendable {
    case pending
    case visible(CoordHomeVisible)
    case timedOut(CoordReason)
    case superseded(CoordReason)

    var terminalReason: CoordReason? {
        switch self {
        case .pending, .visible: return nil
        case .timedOut(let reason), .superseded(let reason): return reason
        }
    }
}

enum CoordCleanupState: Equatable, Sendable {
    case pending
    case reported(CoordCleanupReport)
    case timedOut
    case late(CoordCleanupReport)

    var report: CoordCleanupReport? {
        switch self {
        case .reported(let report), .late(let report): return report
        case .pending, .timedOut: return nil
        }
    }
}

struct CoordDroppedReceipt: Equatable, Sendable {
    enum Kind: String, Sendable {
        case accepted
        case homeVisible
        case cleanupReport
    }

    let kind: Kind
    let requestID: UUID
    let reason: CoordReason
    let atMilliseconds: Int64
    let detail: String
}

struct CoordReturnHomeRecord: Equatable, Sendable {
    let request: CoordReturnHome
    let digest: String
    let issuedAtMilliseconds: Int64
    let acceptDeadlineMilliseconds: Int64
    let homeDeadlineMilliseconds: Int64
    let cleanupDeadlineMilliseconds: Int64
    var acceptState: CoordAcceptState = .awaiting
    var homeState: CoordHomeState = .pending
    var cleanupState: CoordCleanupState = .pending
    var warnings: Set<CoordReason> = []
    var homeEvidence: [CoordHomeVisible] = []
    var duplicateReceiptCount: Int = 0
    var droppedReceipts: [CoordDroppedReceipt] = []

    var status: CoordReturnStatus {
        switch homeState {
        case .pending: return .pending
        case .visible: return .returned
        case .timedOut(let reason): return .timedOut(reason)
        case .superseded(let reason): return .superseded(reason)
        }
    }

    var accepted: Bool {
        if case .accepted = acceptState { return true }
        return false
    }

    var acceptExpired: Bool { acceptState == .expired }

    var cleanupReport: CoordCleanupReport? { cleanupState.report }

    var cleanupTimedOut: Bool {
        switch cleanupState {
        case .timedOut, .late: return true
        case .pending, .reported: return false
        }
    }

    var mediaStillActive: Bool { warnings.contains(.mediaStillActive) }
}

// MARK: - Coordinator core

/// Coordinator-side state machine for RFC 0004 §3. One instance per
/// ownerEpoch; `adoptOwnerEpoch` invalidates sessions and queued requests.
final class UICoordinationCore {
    let configuration: CoordConfiguration
    let clock: any CoordinationClock

    private(set) var ownerEpoch: UInt64
    private(set) var gameState: CoordGameState

    private struct StoredConnection {
        let connectionID: CoordConnectionID
        let uiInstanceID: UUID
        let sessionID: UUID
        let buildID: String
        let peer: CoordPeer
        let grantedCapabilities: CoordCapabilities
        let negotiated: CoordProtocolVersion
        let launchTicket: UUID?
        let connectedAtMilliseconds: Int64
        var routeEpoch: UInt64
        var windowState: CoordWindowState
        var interactive: Bool
        var ready: Bool
        var readyAtMilliseconds: Int64?
    }

    private var connections: [CoordConnectionID: StoredConnection] = [:]
    private var instanceConnection: [UUID: CoordConnectionID] = [:]
    private var nextConnectionID: CoordConnectionID = 1
    private(set) var records: [UUID: CoordReturnHomeRecord] = [:]
    private(set) var recordOrder: [UUID] = []

    init(
        clock: any CoordinationClock,
        configuration: CoordConfiguration = .development,
        ownerEpoch: UInt64 = 1,
        gameState: CoordGameState = .idle
    ) {
        self.clock = clock
        self.configuration = configuration
        self.ownerEpoch = ownerEpoch
        self.gameState = gameState
    }

    // MARK: Connection lifecycle

    /// Verify transport facts first, then protocol, then install the connection.
    /// A still-live connection for the same UI instance is replaced in place;
    /// queued requests bound to its old session become stale.
    func connect(_ hello: CoordHello, peer: CoordPeer) -> CoordConnectResult {
        let process = peer.process
        guard process.userID == configuration.expectedUserID else {
            return .rejected(CoordReject(reason: .peerDenied, detail: "user mismatch"))
        }
        guard configuration.allowedLoginSessionIDs.contains(process.loginSessionID) else {
            return .rejected(CoordReject(reason: .peerDenied, detail: "login session mismatch"))
        }
        guard configuration.allowedSigningIdentities.contains(process.signingIdentity) else {
            return .rejected(CoordReject(reason: .peerDenied, detail: "signing identity not allowed"))
        }
        guard configuration.allowedExecutableIdentities.contains(process.executableIdentity) else {
            return .rejected(CoordReject(reason: .peerDenied, detail: "executable identity not allowed"))
        }
        guard configuration.allowedChannels.contains(peer.channel) else {
            return .rejected(CoordReject(reason: .peerDenied, detail: "channel not allowed"))
        }
        let negotiation = CoordProtocolNegotiator.negotiate(
            helloMajor: hello.protocolMajor, helloMinor: hello.protocolMinor,
            supportedMajor: configuration.protocolMajor, supportedMinor: configuration.protocolMinorRange)
        guard case .accepted(let negotiated) = negotiation else {
            return .rejected(CoordReject(
                reason: .protocolMismatch,
                detail: "major \(hello.protocolMajor).\(hello.protocolMinor) outside supported \(configuration.protocolMajor).\(configuration.protocolMinorRange)"))
        }

        let now = clock.nowMilliseconds()
        if let old = instanceConnection[hello.uiInstanceID] {
            connections.removeValue(forKey: old)
            supersedePendingRequests(targetUI: hello.uiInstanceID, reason: .staleEpoch)
        }
        let id = nextConnectionID
        nextConnectionID += 1
        let sessionID = UUID()
        let granted = configuration.supportedCapabilities.intersection(hello.capabilities)
        let stored = StoredConnection(
            connectionID: id, uiInstanceID: hello.uiInstanceID, sessionID: sessionID,
            buildID: hello.buildID, peer: peer, grantedCapabilities: granted,
            negotiated: negotiated, launchTicket: hello.launchTicket,
            connectedAtMilliseconds: now, routeEpoch: hello.routeEpoch,
            windowState: .absent, interactive: false, ready: false, readyAtMilliseconds: nil)
        connections[id] = stored
        instanceConnection[hello.uiInstanceID] = id
        let welcome = CoordWelcome(
            sessionID: sessionID, ownerEpoch: ownerEpoch, negotiatedProtocol: negotiated,
            grantedCapabilities: granted, gameState: gameState,
            displayAllowed: gameState.displayAllowed, connectionID: id,
            issuedAtMilliseconds: now)
        return .welcome(welcome)
    }

    @discardableResult
    func disconnect(connectionID: CoordConnectionID) -> Bool {
        guard let connection = connections.removeValue(forKey: connectionID) else { return false }
        if instanceConnection[connection.uiInstanceID] == connectionID {
            instanceConnection.removeValue(forKey: connection.uiInstanceID)
        }
        // Queued work is bound to the connection session; it cannot be
        // completed by a future connection that will get a new session.
        supersedePendingRequests(targetUI: connection.uiInstanceID, reason: .staleEpoch)
        return true
    }

    func connectionView(for instanceID: UUID) -> CoordUIConnectionView? {
        guard let id = instanceConnection[instanceID], let connection = connections[id] else { return nil }
        return view(of: connection)
    }

    func connectionView(forConnectionID id: CoordConnectionID) -> CoordUIConnectionView? {
        connections[id].map(view(of:))
    }

    func allConnectionViews() -> [CoordUIConnectionView] {
        connections.values.sorted { $0.connectionID < $1.connectionID }.map(view(of:))
    }

    private func view(of connection: StoredConnection) -> CoordUIConnectionView {
        CoordUIConnectionView(
            connectionID: connection.connectionID, uiInstanceID: connection.uiInstanceID,
            sessionID: connection.sessionID, buildID: connection.buildID,
            routeEpoch: connection.routeEpoch, windowState: connection.windowState,
            interactive: connection.interactive, isReady: connection.ready,
            grantedCapabilities: connection.grantedCapabilities,
            launchTicket: connection.launchTicket, peer: connection.peer,
            connectedAtMilliseconds: connection.connectedAtMilliseconds,
            readyAtMilliseconds: connection.readyAtMilliseconds)
    }

    // MARK: Ready / route observation

    /// Ready is the only point after which foreground actions may be
    /// dispatched. A wrong session, wrong current route or uninitialised
    /// window is dropped; the connection stays unready.
    @discardableResult
    func receiveReady(_ ready: CoordReady, connectionID: CoordConnectionID) -> CoordReceiptDisposition {
        guard var connection = connections[connectionID] else { return .dropped(.staleEpoch) }
        guard ready.uiInstanceID == connection.uiInstanceID, ready.sessionID == connection.sessionID else {
            return .dropped(.staleEpoch)
        }
        guard ready.routeEpoch == connection.routeEpoch else { return .dropped(.targetChanged) }
        guard ready.windowState.isInitialized else { return .dropped(.uiUnavailable) }
        let unchanged = connection.ready && connection.windowState == ready.windowState
            && connection.interactive == ready.interactive
        connection.ready = true
        connection.windowState = ready.windowState
        connection.interactive = ready.interactive
        if connection.readyAtMilliseconds == nil {
            connection.readyAtMilliseconds = clock.nowMilliseconds()
        }
        connections[connectionID] = connection
        return unchanged ? .duplicateIgnored : .applied
    }

    /// Host-observed navigation. A route strictly beyond a pending request's
    /// expected home epoch invalidates that request (the old lease is gone);
    /// learning exactly the expected epoch keeps the request alive until a
    /// HomeVisible readback arrives.
    @discardableResult
    func recordRoute(
        connectionID: CoordConnectionID,
        routeEpoch: UInt64,
        windowState: CoordWindowState,
        interactive: Bool
    ) -> CoordReceiptDisposition {
        guard var connection = connections[connectionID] else { return .dropped(.staleEpoch) }
        guard routeEpoch >= connection.routeEpoch else { return .dropped(.staleEpoch) }
        if routeEpoch == connection.routeEpoch {
            if connection.windowState == windowState && connection.interactive == interactive {
                return .duplicateIgnored
            }
            connection.windowState = windowState
            connection.interactive = interactive
            connections[connectionID] = connection
            return .applied
        }
        connection.routeEpoch = routeEpoch
        connection.windowState = windowState
        connection.interactive = interactive
        connections[connectionID] = connection
        for id in recordOrder {
            guard var record = records[id], record.homeState == .pending,
                  record.request.targetUI == connection.uiInstanceID else { continue }
            if record.request.expectedRouteEpoch != routeEpoch {
                record.homeState = .superseded(.targetChanged)
                records[id] = record
            }
        }
        return .applied
    }

    /// Update the game state pushed in future Welcome messages and used by
    /// `displayAllowed`. A supervised, active generation forbids automatic
    /// foreground display; a detached generation no longer owns the screen.
    func updateGameState(_ state: CoordGameState) {
        gameState = state
    }

    // MARK: Return-home dispatch

    /// Issue a ReturnHome or return known progress for the same request ID.
    /// Same ID + same summary never creates a second cleanup or extends a
    /// deadline; same ID + different summary is a conflict.
    func dispatchReturnHome(_ draft: CoordReturnDraft) -> CoordDispatchOutcome {
        let now = clock.nowMilliseconds()
        let digest = draft.digest
        if let existing = records[draft.requestID] {
            if existing.digest == digest {
                return .knownProgress(existing.request, progress(from: existing, at: now))
            }
            return .conflict(requestID: draft.requestID, existingDigest: existing.digest)
        }
        guard draft.ownerEpoch == ownerEpoch else { return .rejected(.staleEpoch) }
        guard let connection = connectionView(for: draft.targetUI) else { return .rejected(.uiUnavailable) }
        guard connection.isReady else { return .rejected(.uiUnavailable) }
        guard connection.grantedCapabilities.contains(.homeReadback) else { return .rejected(.uiUnavailable) }
        guard connection.sessionID == draft.sessionID else { return .rejected(.targetChanged) }
        guard draft.expectedRouteEpoch == connection.routeEpoch + 1 else { return .rejected(.targetChanged) }
        if gameState.phase == .active, let activeEpoch = gameState.gameEpoch, activeEpoch != draft.gameEpoch {
            return .rejected(.targetChanged)
        }
        let budget = draft.budget == .warm
            ? configuration.warmReturnMilliseconds : configuration.coldStartMilliseconds
        let deadline = now + budget
        let acceptDeadline = now + min(configuration.acceptMilliseconds, budget)
        let cleanupDeadline = now + configuration.cleanupItemMilliseconds
        let request = CoordReturnHome(
            requestID: draft.requestID, taskID: draft.taskID, ownerEpoch: draft.ownerEpoch,
            sessionID: draft.sessionID, targetUI: draft.targetUI,
            expectedRouteEpoch: draft.expectedRouteEpoch, gameEpoch: draft.gameEpoch,
            reason: draft.reason, deadlineMilliseconds: deadline,
            remainingMilliseconds: budget, digest: digest)
        let record = CoordReturnHomeRecord(
            request: request, digest: digest, issuedAtMilliseconds: now,
            acceptDeadlineMilliseconds: acceptDeadline,
            homeDeadlineMilliseconds: deadline,
            cleanupDeadlineMilliseconds: cleanupDeadline)
        records[draft.requestID] = record
        recordOrder.append(draft.requestID)
        return .issued(request)
    }

    func returnRecord(_ requestID: UUID) -> CoordReturnHomeRecord? {
        records[requestID]
    }

    var returnRequestCount: Int { records.count }

    func returnProgress(_ requestID: UUID) -> CoordReturnProgress? {
        guard let record = records[requestID] else { return nil }
        return progress(from: record, at: clock.nowMilliseconds())
    }

    /// Record that a request already issued is being re-sent. Returns the
    /// original message with an updated remaining snapshot only; the deadline
    /// is unchanged. Nil when the request is unknown or already terminal.
    func retryRequest(_ requestID: UUID) -> CoordReturnHome? {
        guard let record = records[requestID], record.homeState == .pending else { return nil }
        let now = clock.nowMilliseconds()
        guard now < record.homeDeadlineMilliseconds else { return nil }
        var request = record.request
        request.remainingMilliseconds = record.homeDeadlineMilliseconds - now
        return request
    }

    private func progress(from record: CoordReturnHomeRecord, at now: Int64) -> CoordReturnProgress {
        CoordReturnProgress(
            requestID: record.request.requestID, status: record.status,
            accepted: record.accepted, acceptExpired: record.acceptExpired,
            cleanupReported: record.cleanupReport != nil,
            cleanupTimedOut: record.cleanupTimedOut,
            mediaStillActive: record.mediaStillActive, warnings: record.warnings,
            remainingMilliseconds: max(0, record.homeDeadlineMilliseconds - now),
            duplicateReceiptCount: record.duplicateReceiptCount)
    }

    // MARK: Receipts

    private enum Lookup {
        case valid(CoordReturnHomeRecord, StoredConnection)
        case invalid(CoordReason, String)
    }

    private func lookup(
        requestID: UUID,
        connectionID: CoordConnectionID,
        uiInstanceID: UUID,
        ownerEpoch: UInt64,
        gameEpoch: UInt64?
    ) -> Lookup {
        guard let record = records[requestID] else { return .invalid(.staleEpoch, "unknown request") }
        guard let connection = connections[connectionID] else {
            return .invalid(.staleEpoch, "connection is not current")
        }
        guard connection.uiInstanceID == uiInstanceID, record.request.targetUI == uiInstanceID else {
            return .invalid(.targetChanged, "receipt instance differs from request target")
        }
        guard connection.sessionID == record.request.sessionID else {
            return .invalid(.staleEpoch, "receipt session is not the request session")
        }
        guard ownerEpoch == self.ownerEpoch, ownerEpoch == record.request.ownerEpoch else {
            return .invalid(.staleEpoch, "owner epoch is stale")
        }
        guard gameEpoch == record.request.gameEpoch else {
            return .invalid(.targetChanged, "receipt game epoch differs from request")
        }
        return .valid(record, connection)
    }

    private func drop(
        _ requestID: UUID, kind: CoordDroppedReceipt.Kind, reason: CoordReason, detail: String
    ) -> CoordReceiptDisposition {
        if var record = records[requestID] {
            record.droppedReceipts.append(CoordDroppedReceipt(
                kind: kind, requestID: requestID, reason: reason,
                atMilliseconds: clock.nowMilliseconds(), detail: detail))
            records[requestID] = record
        }
        return .dropped(reason)
    }

    private func ignoreDuplicate(_ requestID: UUID) -> CoordReceiptDisposition {
        if var record = records[requestID] {
            record.duplicateReceiptCount += 1
            records[requestID] = record
        }
        return .duplicateIgnored
    }

    /// Accepted is acknowledgement only. It may arrive before or after
    /// HomeVisible; it never marks the return as successful. After the accept
    /// budget it is dropped, but a valid HomeVisible within the total budget
    /// can still succeed.
    @discardableResult
    func receiveAccepted(_ accepted: CoordAccepted, connectionID: CoordConnectionID) -> CoordReceiptDisposition {
        let now = clock.nowMilliseconds()
        switch lookup(requestID: accepted.requestID, connectionID: connectionID,
                      uiInstanceID: accepted.uiInstanceID, ownerEpoch: accepted.ownerEpoch,
                      gameEpoch: accepted.gameEpoch) {
        case .invalid(let reason, let detail):
            return drop(accepted.requestID, kind: .accepted, reason: reason, detail: detail)
        case .valid(var record, let connection):
            switch record.homeState {
            case .visible:
                return ignoreDuplicate(accepted.requestID)
            case .timedOut(let reason), .superseded(let reason):
                return drop(accepted.requestID, kind: .accepted, reason: reason, detail: "request is \(reason.rawValue)")
            case .pending:
                break
            }
            if case .accepted = record.acceptState {
                return ignoreDuplicate(accepted.requestID)
            }
            guard accepted.routeEpoch == record.request.expectedRouteEpoch - 1,
                  connection.routeEpoch == record.request.expectedRouteEpoch - 1 else {
                return drop(accepted.requestID, kind: .accepted, reason: .targetChanged,
                            detail: "route epoch is not the request source route")
            }
            guard now < record.acceptDeadlineMilliseconds else {
                return drop(accepted.requestID, kind: .accepted, reason: .acceptTimeout,
                            detail: "accepted arrived after the accept deadline")
            }
            record.acceptState = .accepted(accepted)
            records[accepted.requestID] = record
            return .applied
        }
    }

    /// Only verified readback succeeds. Evidence that does not prove
    /// visibility stays pending (and is kept for diagnosis) until a later
    /// readback or the total deadline. After success, duplicate receipts are
    /// ignored without touching the archived cleanup result.
    @discardableResult
    func receiveHomeVisible(_ visible: CoordHomeVisible, connectionID: CoordConnectionID) -> CoordReceiptDisposition {
        let now = clock.nowMilliseconds()
        switch lookup(requestID: visible.requestID, connectionID: connectionID,
                      uiInstanceID: visible.uiInstanceID, ownerEpoch: visible.ownerEpoch,
                      gameEpoch: visible.gameEpoch) {
        case .invalid(let reason, let detail):
            return drop(visible.requestID, kind: .homeVisible, reason: reason, detail: detail)
        case .valid(var record, var connection):
            switch record.homeState {
            case .visible:
                return ignoreDuplicate(visible.requestID)
            case .timedOut(let reason), .superseded(let reason):
                return drop(visible.requestID, kind: .homeVisible, reason: reason,
                            detail: "request is \(reason.rawValue)")
            case .pending:
                break
            }
            guard visible.routeEpoch == record.request.expectedRouteEpoch else {
                return drop(visible.requestID, kind: .homeVisible, reason: .targetChanged,
                            detail: "readback route is not the expected home route")
            }
            guard connection.routeEpoch == record.request.expectedRouteEpoch - 1
                || connection.routeEpoch == record.request.expectedRouteEpoch else {
                return drop(visible.requestID, kind: .homeVisible, reason: .targetChanged,
                            detail: "connection has moved past the expected route")
            }
            guard now < record.homeDeadlineMilliseconds else {
                return drop(visible.requestID, kind: .homeVisible, reason: .homeTimeout,
                            detail: "readback arrived after the total home deadline")
            }
            record.homeEvidence.append(visible)
            // The readback reports the new route epoch; learn it only for this
            // connection after all identity checks passed.
            connection.routeEpoch = visible.routeEpoch
            connection.interactive = visible.interactive
            connection.windowState = visible.blockingOverlay ? .blocked
                : (visible.windowIsFront ? (visible.interactive ? .key : .front) : .background)
            connections[connectionID] = connection
            if visible.verified {
                record.homeState = .visible(visible)
            }
            records[visible.requestID] = record
            return .applied
        }
    }

    /// CleanupResult is archived independently of HomeVisible. A still-active
    /// player and a cleanup timeout are separate warnings; they never rewrite
    /// a verified home success into "media stopped". A late report is kept as
    /// `.late` with CLEANUP_TIMEOUT, not discarded.
    @discardableResult
    func receiveCleanupReport(_ report: CoordCleanupReport, connectionID: CoordConnectionID) -> CoordReceiptDisposition {
        let now = clock.nowMilliseconds()
        switch lookup(requestID: report.requestID, connectionID: connectionID,
                      uiInstanceID: report.uiInstanceID, ownerEpoch: report.ownerEpoch,
                      gameEpoch: report.gameEpoch) {
        case .invalid(let reason, let detail):
            return drop(report.requestID, kind: .cleanupReport, reason: reason, detail: detail)
        case .valid(var record, _):
            if case .superseded(let reason) = record.homeState {
                return drop(report.requestID, kind: .cleanupReport, reason: reason,
                            detail: "request is \(reason.rawValue)")
            }
            switch record.cleanupState {
            case .reported, .late:
                return ignoreDuplicate(report.requestID)
            case .timedOut:
                record.cleanupState = .late(report)
            case .pending:
                if now >= record.cleanupDeadlineMilliseconds {
                    record.cleanupState = .late(report)
                    record.warnings.insert(.cleanupTimeout)
                } else {
                    record.cleanupState = .reported(report)
                }
            }
            for item in report.items {
                if item.elapsedMilliseconds > configuration.cleanupItemMilliseconds {
                    record.warnings.insert(.cleanupTimeout)
                }
                if item.kind == .player && item.result == .stillActive {
                    record.warnings.insert(.mediaStillActive)
                }
            }
            records[report.requestID] = record
            return .applied
        }
    }

    // MARK: Deadlines

    /// Advance deadline-driven state. Accept expiry, total home timeout and
    /// cleanup timeout are separate; a timed-out request never becomes a
    /// second attempt. Returns the request IDs whose record changed.
    @discardableResult
    func tick() -> [UUID] {
        let now = clock.nowMilliseconds()
        var changed: [UUID] = []
        for id in recordOrder {
            guard var record = records[id] else { continue }
            var didChange = false
            if record.homeState == .pending {
                if record.acceptState == .awaiting && now >= record.acceptDeadlineMilliseconds {
                    record.acceptState = .expired
                    record.warnings.insert(.acceptTimeout)
                    didChange = true
                }
                if now >= record.homeDeadlineMilliseconds {
                    let reason: CoordReason = record.accepted ? .homeTimeout : .acceptTimeout
                    record.homeState = .timedOut(reason)
                    didChange = true
                }
            }
            if record.cleanupState == .pending && now >= record.cleanupDeadlineMilliseconds {
                record.cleanupState = .timedOut
                record.warnings.insert(.cleanupTimeout)
                didChange = true
            }
            if didChange {
                records[id] = record
                changed.append(id)
            }
        }
        return changed
    }

    // MARK: Owner epoch

    /// Ownership moved to another writer: every connection/session and every
    /// queued request bound to the old epoch is stale. Clients must re-handshake.
    @discardableResult
    func advanceOwnerEpoch() -> UInt64 {
        ownerEpoch += 1
        invalidateSessions(reason: .staleEpoch)
        return ownerEpoch
    }

    /// Adopt an externally assigned ownerEpoch from the single-writer layer.
    /// Must be strictly newer; returns false without changing anything otherwise.
    @discardableResult
    func adoptOwnerEpoch(_ epoch: UInt64) -> Bool {
        guard epoch > ownerEpoch else { return false }
        ownerEpoch = epoch
        invalidateSessions(reason: .staleEpoch)
        return true
    }

    private func invalidateSessions(reason: CoordReason) {
        connections.removeAll()
        instanceConnection.removeAll()
        supersedePendingRequests(targetUI: nil, reason: reason)
    }

    private func supersedePendingRequests(targetUI: UUID?, reason: CoordReason) {
        for id in recordOrder {
            guard var record = records[id], record.homeState == .pending else { continue }
            if let targetUI, record.request.targetUI != targetUI { continue }
            record.homeState = .superseded(reason)
            records[id] = record
        }
    }
}

// MARK: - UI-side handshake and return-home state machine

struct UIHomeReadback: Equatable, Sendable {
    var homeVisible: Bool
    var interactive: Bool
    var windowIsFront: Bool
    var blockingOverlay: Bool

    static let verified = UIHomeReadback(
        homeVisible: true, interactive: true, windowIsFront: true, blockingOverlay: false)
    static let blockingOverlay = UIHomeReadback(
        homeVisible: true, interactive: false, windowIsFront: true, blockingOverlay: true)
    static let notFront = UIHomeReadback(
        homeVisible: true, interactive: true, windowIsFront: false, blockingOverlay: false)
    static let notVisible = UIHomeReadback(
        homeVisible: false, interactive: false, windowIsFront: false, blockingOverlay: false)
}

enum UIReturnHomeReaction: Equatable, Sendable {
    case accepted(CoordAccepted)
    /// Same request ID and digest again: answer with the known acceptance and
    /// do not reset or repeat cleanup.
    case duplicateAccepted(CoordAccepted)
    case rejected(CoordReason)
}

/// Reference UI-side state machine. It receives Window readback from the host,
/// never AppKit itself. A cold start creates a new instance ID; a reconnect in
/// the same process reuses the instance ID and re-runs Welcome/Ready.
final class UIHandshakeState {
    let uiInstanceID: UUID
    let buildID: String
    let offeredCapabilities: CoordCapabilities
    private(set) var protocolMajor: UInt16
    private(set) var protocolMinor: UInt16

    private(set) var routeEpoch: UInt64
    private(set) var sessionID: UUID?
    private(set) var ownerEpoch: UInt64?
    private(set) var connectionID: CoordConnectionID?
    private(set) var grantedCapabilities: CoordCapabilities = []
    private(set) var gameState: CoordGameState = .idle
    private(set) var displayAllowed = false
    private(set) var windowState: CoordWindowState = .absent
    private(set) var interactive = false
    private(set) var isReady = false
    private(set) var acceptedCount = 0
    private(set) var duplicateAcceptedCount = 0
    private(set) var cleanupPublicationCount = 0
    private(set) var rejectedRequestCount = 0

    private struct ReturnRequestState {
        let digest: String
        let request: CoordReturnHome
        var homePayload: CoordHomeVisible?
        var cleanupPayload: CoordCleanupReport?
    }

    private var requests: [UUID: ReturnRequestState] = [:]

    init(
        uiInstanceID: UUID = UUID(),
        buildID: String = "dev-build",
        capabilities: CoordCapabilities = [.homeReadback, .cleanupReport, .windowReadback, .displayControl],
        routeEpoch: UInt64 = 1,
        protocolMajor: UInt16 = 1,
        protocolMinor: UInt16 = 0
    ) {
        self.uiInstanceID = uiInstanceID
        self.buildID = buildID
        self.offeredCapabilities = capabilities
        self.routeEpoch = routeEpoch
        self.protocolMajor = protocolMajor
        self.protocolMinor = protocolMinor
    }

    func makeHello(launchTicket: UUID? = nil) -> CoordHello {
        CoordHello(
            protocolMajor: protocolMajor, protocolMinor: protocolMinor, buildID: buildID,
            uiInstanceID: uiInstanceID, capabilities: offeredCapabilities,
            routeEpoch: routeEpoch, launchTicket: launchTicket)
    }

    /// Drop session-bound state before a reconnect in the same process.
    /// Instance ID and route epoch survive; the new Welcome brings a new session.
    func prepareReconnect() {
        sessionID = nil
        connectionID = nil
        grantedCapabilities = []
        windowState = .absent
        interactive = false
        isReady = false
        requests.removeAll()
    }

    /// First sync, then display. `displayAllowed` from Welcome gates any
    /// automatic foreground activation; this machine never activates windows.
    @discardableResult
    func receiveWelcome(_ welcome: CoordWelcome) -> Bool {
        guard welcome.grantedCapabilities.isSubset(of: offeredCapabilities) else { return false }
        guard welcome.negotiatedProtocol.major == protocolMajor,
              welcome.negotiatedProtocol.minor <= protocolMinor else { return false }
        sessionID = welcome.sessionID
        ownerEpoch = welcome.ownerEpoch
        connectionID = welcome.connectionID
        grantedCapabilities = welcome.grantedCapabilities
        gameState = welcome.gameState
        displayAllowed = welcome.displayAllowed
        windowState = .absent
        interactive = false
        isReady = false
        requests.removeAll()
        return true
    }

    /// The host says the target window finished initialising. Ready is only
    /// emitted after a Welcome; the coordinator refuses dispatch until then.
    func markReady(window: CoordWindowState = .front, interactive: Bool = true) -> CoordReady? {
        guard let sessionID, connectionID != nil, window.isInitialized else { return nil }
        windowState = window
        self.interactive = interactive
        isReady = true
        return CoordReady(
            sessionID: sessionID, uiInstanceID: uiInstanceID,
            routeEpoch: routeEpoch, windowState: window, interactive: interactive)
    }

    /// A real navigation. The coordinator has to observe the same route (see
    /// `UICoordinationCore.recordRoute`); this is a host-observation helper,
    /// not an extra wire message in v1.
    func noteRoute(_ newRouteEpoch: UInt64, windowState: CoordWindowState = .front, interactive: Bool = true) {
        guard newRouteEpoch >= routeEpoch else { return }
        routeEpoch = newRouteEpoch
        self.windowState = windowState
        self.interactive = interactive
    }

    private func makeAccepted(_ request: CoordReturnHome, now: Int64) -> CoordAccepted {
        CoordAccepted(
            requestID: request.requestID, uiInstanceID: uiInstanceID,
            ownerEpoch: ownerEpoch ?? request.ownerEpoch,
            routeEpoch: request.expectedRouteEpoch - 1,
            gameEpoch: request.gameEpoch, acceptedAtMilliseconds: now)
    }

    /// Validate and accept a ReturnHome. Same request ID + same digest returns
    /// `duplicateAccepted` without resetting state or repeating cleanup; same
    /// ID + different digest is rejected. A stale route/deadline is rejected.
    @discardableResult
    func receiveReturnHome(_ request: CoordReturnHome, now: Int64) -> UIReturnHomeReaction {
        guard isReady, let sessionID, let ownerEpoch, connectionID != nil else {
            return .rejected(.uiUnavailable)
        }
        guard request.sessionID == sessionID else { return .rejected(.staleEpoch) }
        guard request.targetUI == uiInstanceID else { return .rejected(.targetChanged) }
        guard request.ownerEpoch == ownerEpoch else { return .rejected(.staleEpoch) }
        let digest = CoordReturnDigest.make(
            taskID: request.taskID, ownerEpoch: request.ownerEpoch, sessionID: request.sessionID,
            targetUI: request.targetUI, expectedRouteEpoch: request.expectedRouteEpoch,
            gameEpoch: request.gameEpoch, reason: request.reason)
        guard request.digest == digest else { return .rejected(.requestConflict) }
        if let existing = requests[request.requestID] {
            guard existing.digest == request.digest else {
                rejectedRequestCount += 1
                return .rejected(.requestConflict)
            }
            duplicateAcceptedCount += 1
            return .duplicateAccepted(makeAccepted(request, now: now))
        }
        guard grantedCapabilities.contains(.homeReadback) else { return .rejected(.uiUnavailable) }
        guard request.expectedRouteEpoch == routeEpoch + 1 else { return .rejected(.targetChanged) }
        guard now < request.deadlineMilliseconds else { return .rejected(.homeTimeout) }
        requests[request.requestID] = ReturnRequestState(
            digest: request.digest, request: request, homePayload: nil, cleanupPayload: nil)
        acceptedCount += 1
        return .accepted(makeAccepted(request, now: now))
    }

    /// Publish the readback for a previously accepted request. The first call
    /// sets the home route epoch to exactly `expectedRouteEpoch`; repeated
    /// calls return the same payload without changing state.
    func publishHome(
        requestID: UUID, readback: UIHomeReadback = .verified, now: Int64
    ) -> CoordHomeVisible? {
        guard var state = requests[requestID] else { return nil }
        if let payload = state.homePayload { return payload }
        let request = state.request
        guard now < request.deadlineMilliseconds else { return nil }
        routeEpoch = request.expectedRouteEpoch
        windowState = readback.blockingOverlay ? .blocked
            : (readback.windowIsFront ? (readback.interactive ? .key : .front) : .background)
        interactive = readback.interactive
        let payload = CoordHomeVisible(
            requestID: request.requestID, uiInstanceID: uiInstanceID,
            ownerEpoch: ownerEpoch ?? request.ownerEpoch, routeEpoch: routeEpoch,
            gameEpoch: request.gameEpoch, homeVisible: readback.homeVisible,
            interactive: readback.interactive, windowIsFront: readback.windowIsFront,
            blockingOverlay: readback.blockingOverlay, observedAtMilliseconds: now)
        state.homePayload = payload
        requests[requestID] = state
        return payload
    }

    /// Produce one cleanup report for the old handles. Calling again returns
    /// the same report and does not increase `cleanupPublicationCount`.
    func makeCleanupReport(
        requestID: UUID,
        items: [CoordCleanupItem],
        totalElapsedMilliseconds: Int64,
        now: Int64
    ) -> CoordCleanupReport? {
        guard var state = requests[requestID] else { return nil }
        if let payload = state.cleanupPayload { return payload }
        let request = state.request
        let report = CoordCleanupReport(
            requestID: request.requestID, uiInstanceID: uiInstanceID,
            ownerEpoch: ownerEpoch ?? request.ownerEpoch, gameEpoch: request.gameEpoch,
            items: items, totalElapsedMilliseconds: totalElapsedMilliseconds,
            observedAtMilliseconds: now)
        state.cleanupPayload = report
        requests[requestID] = state
        cleanupPublicationCount += 1
        return report
    }

    func requestDigest(_ requestID: UUID) -> String? {
        requests[requestID]?.digest
    }
}
