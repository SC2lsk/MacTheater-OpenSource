// SPDX-License-Identifier: GPL-3.0-or-later

/// Orders user-session standby effects. Owned and serialized by `PowerService`.
/// Display sleep/wake and M02/M13 wiring remain host integration work; QoS is a per-task policy
/// supplied by the background modules, not a process-wide change made from the daemon.
public struct StandbyController: Sendable {
    public enum BackgroundMode: Sendable { case normal, utility }

    public struct Effects: Sendable {
        fileprivate let sleepDisplay: @Sendable () throws -> Void
        fileprivate let wakeDisplay: @Sendable () throws -> Void
        fileprivate let setBackgroundMode: @Sendable (BackgroundMode) throws -> Void

        /// Each effect must be idempotent and, if it throws, leave its previous state intact.
        /// `.normal` restores the client's pre-standby policy rather than raising process-wide QoS.
        public init(sleepDisplay: @escaping @Sendable () throws -> Void,
                    wakeDisplay: @escaping @Sendable () throws -> Void,
                    setBackgroundMode: @escaping @Sendable (BackgroundMode) throws -> Void) {
            self.sleepDisplay = sleepDisplay
            self.wakeDisplay = wakeDisplay
            self.setBackgroundMode = setBackgroundMode
        }
    }

    public struct TransitionError: Error {
        public let operation: any Error
        public let rollback: any Error
    }

    private let effects: Effects
    private var assertionsSuspended = false
    private var displayAsleep = false
    private var backgroundReduced = false
    private(set) var isInStandby = false

    init(effects: Effects) { self.effects = effects }

    /// Returns true only for a newly committed transition. Partial progress is tracked so retries
    /// can reconcile even when compensation itself failed.
    mutating func setStandby(_ on: Bool, assertions: AssertionManager) throws -> Bool {
        let previous = isInStandby
        do {
            try apply(on, assertions: assertions)
        } catch let failure {
            do { try apply(previous, assertions: assertions) }
            catch let rollback { throw TransitionError(operation: failure, rollback: rollback) }
            throw failure
        }
        isInStandby = on
        return on != previous
    }

    private mutating func apply(_ on: Bool, assertions: AssertionManager) throws {
        if on, !assertionsSuspended {
            try assertions.setSuspended(true)
            assertionsSuspended = true
        }
        if on != displayAsleep {
            if on { try effects.sleepDisplay() } else { try effects.wakeDisplay() }
            displayAsleep = on
        }
        if on != backgroundReduced {
            try effects.setBackgroundMode(on ? .utility : .normal)
            backgroundReduced = on
        }
        if !on, assertionsSuspended {
            try assertions.setSuspended(false)
            assertionsSuspended = false
        }
    }
}
