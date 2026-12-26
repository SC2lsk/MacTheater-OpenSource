// SPDX-License-Identifier: GPL-3.0-or-later
//
// RFC 0004 coordination primitives. Pure Foundation logic: no AppKit, no
// process launch, no file-system touch outside the injected directory, no
// network. Time is a caller-injected monotonic millisecond clock; deadlines are
// absolute ticks on that clock, never wall-clock `Date`.
import Foundation

/// Default budgets from RFC 0004 §3 (internal proposed values, not a
/// performance promise). Tests may override them through `CoordConfiguration`.
enum CoordinationBudget {
    static let acceptMilliseconds: Int64 = 500
    static let warmReturnMilliseconds: Int64 = 2_000
    static let coldStartMilliseconds: Int64 = 10_000
    static let cleanupItemMilliseconds: Int64 = 5_000
}

/// Monotonic millisecond source. Production would wrap `ContinuousClock` /
/// `mach_continuous_time`; tests use `ManualCoordinationClock` and advance it
/// explicitly so deadline assertions are deterministic.
protocol CoordinationClock: AnyObject {
    func nowMilliseconds() -> Int64
}

final class ManualCoordinationClock: CoordinationClock {
    private var now: Int64

    init(_ start: Int64 = 10_000) {
        now = start
    }

    func nowMilliseconds() -> Int64 { now }

    func advance(_ delta: Int64) {
        precondition(delta >= 0, "monotonic clock never moves backwards")
        now += delta
    }

    func set(_ value: Int64) {
        precondition(value >= now, "monotonic clock never moves backwards")
        now = value
    }
}

/// RFC 0004 §6 stable internal reason codes. Raw values are what a log or a
/// report should show; they are deliberately not frozen `MTErrorCode` cases.
enum CoordReason: String, Codable, Equatable, Hashable, Sendable {
    case peerDenied = "PEER_DENIED"
    case protocolMismatch = "PROTOCOL_MISMATCH"
    case ownerBusy = "OWNER_BUSY"
    case staleEpoch = "STALE_EPOCH"
    case requestConflict = "REQUEST_CONFLICT"
    case targetChanged = "TARGET_CHANGED"
    case approvalInvalid = "APPROVAL_INVALID"
    case permissionRevoked = "PERMISSION_REVOKED"
    case journalUnavailable = "JOURNAL_UNAVAILABLE"
    case outcomeUnknown = "OUTCOME_UNKNOWN"
    case uiAmbiguous = "UI_AMBIGUOUS"
    case uiUnavailable = "UI_UNAVAILABLE"
    case acceptTimeout = "ACCEPT_TIMEOUT"
    case homeTimeout = "HOME_TIMEOUT"
    case cleanupTimeout = "CLEANUP_TIMEOUT"
    case mediaStillActive = "MEDIA_STILL_ACTIVE"
}

/// Install channel carried by the transport-verified peer, never by Hello.
enum CoordChannel: String, Codable, Equatable, Sendable {
    case development
    case release
}

/// Verified OS process identity supplied by the transport/probe. It is not a
/// field of Hello: a peer may not claim its own PID, launch time or signature.
/// PID reuse is detected by comparing the whole tuple, not `pid` alone.
struct CoordProcessIdentity: Codable, Equatable, Hashable, Sendable {
    let pid: Int32
    /// Wall-clock launch time in milliseconds, as reported by the OS.
    let startedAtMilliseconds: Int64
    /// Canonical executable path plus signing identity of the installed image.
    let executableIdentity: String
    let signingIdentity: String
    let loginSessionID: UInt64
    let userID: UInt32
}

/// Peer facts established by the connection handshake before any message is
/// accepted. `hello` never supplies these and is never trusted for them.
struct CoordPeer: Equatable, Sendable {
    let process: CoordProcessIdentity
    let channel: CoordChannel
}

struct CoordCapabilities: OptionSet, Hashable, Sendable {
    let rawValue: UInt32

    static let homeReadback = CoordCapabilities(rawValue: 1 << 0)
    static let cleanupReport = CoordCapabilities(rawValue: 1 << 1)
    static let windowReadback = CoordCapabilities(rawValue: 1 << 2)
    static let displayControl = CoordCapabilities(rawValue: 1 << 3)
    static let coldStart = CoordCapabilities(rawValue: 1 << 4)

    static let all: CoordCapabilities = [.homeReadback, .cleanupReport, .windowReadback, .displayControl, .coldStart]
}

struct CoordProtocolVersion: Equatable, Sendable {
    let major: UInt16
    let minor: UInt16
}

/// Result of the RFC 0004 §3 version rule: major must match exactly, minor is
/// the highest version both sides know (intersection of the supported range
/// and what the UI announced).
enum CoordProtocolNegotiation: Equatable, Sendable {
    case accepted(CoordProtocolVersion)
    case rejected(CoordReason)
}

enum CoordProtocolNegotiator {
    static func negotiate(
        helloMajor: UInt16,
        helloMinor: UInt16,
        supportedMajor: UInt16,
        supportedMinor: ClosedRange<UInt16>
    ) -> CoordProtocolNegotiation {
        guard helloMajor == supportedMajor else { return .rejected(.protocolMismatch) }
        guard helloMinor >= supportedMinor.lowerBound else { return .rejected(.protocolMismatch) }
        let minor = min(helloMinor, supportedMinor.upperBound)
        return .accepted(CoordProtocolVersion(major: supportedMajor, minor: minor))
    }
}

enum CoordGamePhase: String, Codable, Equatable, Sendable {
    /// No supervised game generation is active.
    case idle
    /// A game generation is supervised; no automatic foreground display.
    case active
    /// A strong return marked this generation detached; the game may still run.
    case detached
}

/// State the coordinator pushes in Welcome so the UI can sync before display.
/// `displayAllowed` is derived: while a game generation is still supervised the
/// coordinator refuses automatic foreground activation, even after a UI restart.
struct CoordGameState: Codable, Equatable, Sendable {
    var gameID: UUID?
    var gameEpoch: UInt64?
    var phase: CoordGamePhase
    var ownerUI: UUID?

    static let idle = CoordGameState(gameID: nil, gameEpoch: nil, phase: .idle, ownerUI: nil)

    var displayAllowed: Bool { phase != .active }
}

enum CoordWindowState: String, Codable, Equatable, Sendable {
    case absent
    case hidden
    case background
    case front
    case key
    case blocked

    /// Whether the target window has finished initialising enough that Ready
    /// may be sent. `blocked` is initialised but covered; it is not interactive.
    var isInitialized: Bool { self != .absent && self != .hidden }
}

enum CoordReturnReason: String, Codable, Equatable, Sendable {
    case taskFinished
    case taskFailed
    case taskCancelled
    case taskTimedOut
    case approvalDenied
    case gameEnded
    case strongReturn
    case emergencyReturn
    case recovery
}

enum CoordReturnBudget: String, Codable, Equatable, Sendable {
    /// Fully initialised UI: accept 500 ms, home readback 2 s.
    case warm
    /// UI expected to be cold when the request is issued: home readback 10 s.
    case cold

    var homeMilliseconds: Int64 {
        switch self {
        case .warm: return CoordinationBudget.warmReturnMilliseconds
        case .cold: return CoordinationBudget.coldStartMilliseconds
        }
    }
}

/// The sum over stable request semantics only. The request ID is the
/// idempotency key; deadline and remaining time are deliberately excluded so
/// a retry at a later tick still compares equal.
enum CoordReturnDigest {
    static func make(
        taskID: UUID,
        ownerEpoch: UInt64,
        sessionID: UUID,
        targetUI: UUID,
        expectedRouteEpoch: UInt64,
        gameEpoch: UInt64?,
        reason: CoordReturnReason
    ) -> String {
        let game = gameEpoch.map(String.init) ?? "-"
        return [
            taskID.uuidString,
            String(ownerEpoch),
            sessionID.uuidString,
            targetUI.uuidString,
            String(expectedRouteEpoch),
            game,
            reason.rawValue,
        ].joined(separator: "|")
    }
}

