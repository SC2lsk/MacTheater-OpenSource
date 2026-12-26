// SPDX-License-Identifier: GPL-3.0-or-later
//
// Shared, dependency-free check runner and fixtures for the Coordination
// standalone test drivers. Nothing here talks to the network or launches a
// real UI/app; the only subprocesses are this test executable contending for
// a scratch-directory lock.
import Foundation

struct CheckRunner {
    let suite: String
    private(set) var passed = 0
    private(set) var failed = 0

    init(_ suite: String) {
        self.suite = suite
    }

    mutating func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        if condition() {
            passed += 1
            print("PASS \(name)")
        } else {
            failed += 1
            print("FAIL \(name)")
        }
    }

    mutating func equal<T: Equatable>(_ actual: T, _ expected: T, _ name: String) {
        if actual == expected {
            passed += 1
            print("PASS \(name)")
        } else {
            failed += 1
            print("FAIL \(name): got \(actual), expected \(expected)")
        }
    }

    mutating func finish() -> Never {
        print("SUMMARY \(suite): \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

enum TestFixtures {
    static let userID: UInt32 = 501
    static let loginSessionID: UInt64 = 7
    static let signer = "dev-adhoc"
    static let executable = "/dev/MacTheater.app/Contents/MacOS/MacTheater"
    static let channel: CoordChannel = .development

    static func identity(
        pid: Int32 = 4_242,
        startedAt: Int64 = 1_700_000_000_000,
        executable: String = executable,
        signing: String = signer,
        loginSession: UInt64 = loginSessionID,
        userID: UInt32 = userID
    ) -> CoordProcessIdentity {
        CoordProcessIdentity(
            pid: pid, startedAtMilliseconds: startedAt,
            executableIdentity: executable, signingIdentity: signing,
            loginSessionID: loginSession, userID: userID)
    }

    static func peer(
        pid: Int32 = 4_242,
        userID: UInt32 = TestFixtures.userID,
        loginSession: UInt64 = TestFixtures.loginSessionID,
        executable: String = TestFixtures.executable,
        signing: String = TestFixtures.signer,
        channel: CoordChannel = TestFixtures.channel
    ) -> CoordPeer {
        CoordPeer(
            process: identity(
                pid: pid, executable: executable, signing: signing,
                loginSession: loginSession, userID: userID),
            channel: channel)
    }

    static var configuration: CoordConfiguration {
        var config = CoordConfiguration.development
        config.expectedUserID = userID
        config.allowedLoginSessionIDs = [loginSessionID]
        config.allowedSigningIdentities = [signer]
        config.allowedExecutableIdentities = [executable]
        config.allowedChannels = [channel]
        return config
    }
}

/// Connect a UI state machine, accept its Welcome and deliver its Ready.
@discardableResult
func connectReadyUI(
    _ coordinator: UICoordinationCore,
    _ ui: UIHandshakeState,
    peer: CoordPeer = TestFixtures.peer(),
    window: CoordWindowState = .front,
    interactive: Bool = true
) -> (welcome: CoordWelcome, ready: CoordReady)? {
    guard case .welcome(let welcome) = coordinator.connect(ui.makeHello(), peer: peer) else { return nil }
    guard ui.receiveWelcome(welcome) else { return nil }
    guard let ready = ui.markReady(window: window, interactive: interactive) else { return nil }
    let disposition = coordinator.receiveReady(ready, connectionID: welcome.connectionID)
    guard disposition == .applied || disposition == .duplicateIgnored else { return nil }
    return (welcome, ready)
}

/// Build a ReturnHome payload (normally used for forged/stale receipt tests).
func makeReturnHome(
    requestID: UUID = UUID(),
    taskID: UUID,
    ownerEpoch: UInt64,
    sessionID: UUID,
    targetUI: UUID,
    expectedRouteEpoch: UInt64,
    gameEpoch: UInt64? = nil,
    reason: CoordReturnReason = .taskFinished,
    deadlineMilliseconds: Int64,
    remainingMilliseconds: Int64? = nil,
    digestOverride: String? = nil
) -> CoordReturnHome {
    let digest = digestOverride ?? CoordReturnDigest.make(
        taskID: taskID, ownerEpoch: ownerEpoch, sessionID: sessionID, targetUI: targetUI,
        expectedRouteEpoch: expectedRouteEpoch, gameEpoch: gameEpoch, reason: reason)
    return CoordReturnHome(
        requestID: requestID, taskID: taskID, ownerEpoch: ownerEpoch, sessionID: sessionID,
        targetUI: targetUI, expectedRouteEpoch: expectedRouteEpoch, gameEpoch: gameEpoch,
        reason: reason, deadlineMilliseconds: deadlineMilliseconds,
        remainingMilliseconds: remainingMilliseconds ?? 2_000, digest: digest)
}

func makeHomeVisible(
    _ request: CoordReturnHome,
    uiInstanceID: UUID? = nil,
    ownerEpoch: UInt64? = nil,
    routeEpoch: UInt64? = nil,
    gameEpoch: UInt64?? = nil,
    homeVisible: Bool = true,
    interactive: Bool = true,
    windowIsFront: Bool = true,
    blockingOverlay: Bool = false,
    observedAtMilliseconds: Int64 = 0
) -> CoordHomeVisible {
    let resolvedGame: UInt64?
    if let gameEpoch { resolvedGame = gameEpoch } else { resolvedGame = request.gameEpoch }
    return CoordHomeVisible(
        requestID: request.requestID,
        uiInstanceID: uiInstanceID ?? request.targetUI,
        ownerEpoch: ownerEpoch ?? request.ownerEpoch,
        routeEpoch: routeEpoch ?? request.expectedRouteEpoch,
        gameEpoch: resolvedGame,
        homeVisible: homeVisible, interactive: interactive,
        windowIsFront: windowIsFront, blockingOverlay: blockingOverlay,
        observedAtMilliseconds: observedAtMilliseconds)
}

func makeCleanupReport(
    _ request: CoordReturnHome,
    uiInstanceID: UUID? = nil,
    ownerEpoch: UInt64? = nil,
    gameEpoch: UInt64?? = nil,
    items: [CoordCleanupItem],
    totalElapsedMilliseconds: Int64 = 0,
    observedAtMilliseconds: Int64 = 0
) -> CoordCleanupReport {
    let resolvedGame: UInt64?
    if let gameEpoch { resolvedGame = gameEpoch } else { resolvedGame = request.gameEpoch }
    return CoordCleanupReport(
        requestID: request.requestID,
        uiInstanceID: uiInstanceID ?? request.targetUI,
        ownerEpoch: ownerEpoch ?? request.ownerEpoch,
        gameEpoch: resolvedGame, items: items,
        totalElapsedMilliseconds: totalElapsedMilliseconds,
        observedAtMilliseconds: observedAtMilliseconds)
}
