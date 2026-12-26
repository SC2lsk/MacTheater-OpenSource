// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IOKit.pwr_mgt
import OSLog

/// App-owned, reversible display assertion. No pmset, timers simulating user input or forced sleep overrides.
@MainActor final class CinemaAwakeSession {
    enum Kind: String { case system, display }
    struct Backend {
        let create: (Kind) -> (IOReturn, IOPMAssertionID)
        let release: (IOPMAssertionID) -> IOReturn
        let activity: (inout IOPMAssertionID) -> IOReturn
        @MainActor static let system = Backend(create: { kind in
            var id: IOPMAssertionID = 0
            let type = kind == .display ? kIOPMAssertionTypePreventUserIdleDisplaySleep : kIOPMAssertionTypePreventUserIdleSystemSleep
            let status = IOPMAssertionCreateWithName(type as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "MacTheater visible projected cinema" as CFString, &id)
            return (status, id)
        }, release: { IOPMAssertionRelease($0) }, activity: { id in
            IOPMAssertionDeclareUserActivity("MacTheater foreground controller interaction" as CFString, kIOPMUserActiveLocal, &id)
        })
    }
    private let backend: Backend
    private let now: () -> TimeInterval
    private let retryDelay: Duration
    private let log = Logger(subsystem: "com.mactheater.app", category: "projected-display")
    private var leases: [Kind: IOPMAssertionID] = [:], activityID: IOPMAssertionID = 0
    private var lastInput: TimeInterval?, foreground = false, home = false, stopped = false, standby = false
    private var playback = Set<UUID>(), currentPlayer: UUID?
    // Home demand shares the projected-foreground lease; it never overrides applicability on an internal screen.
    /// Logical owner count; one pair of physical assertions is shared by all live owners.
    var ownerCount: Int { (stopped || standby) ? 0 : (foreground ? 1 : 0) + (home && foreground ? 1 : 0) + playback.count }
    private var wanted: Bool { ownerCount > 0 }
    private var retry: Task<Void, Never>?
    private var observer: (@MainActor (Bool) -> Void)?
    init(backend: Backend = .system, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, retryDelay: Duration = .seconds(2)) {
        self.backend = backend; self.now = now; self.retryDelay = retryDelay
    }
    var hasUnreleasedAssertion: Bool { !leases.isEmpty || activityID != 0 }
    func observeSuccessfulActions(_ observer: @escaping @MainActor (Bool) -> Void) { self.observer = observer }
    func setForegroundVisible(_ eligible: Bool) {
        guard foreground != eligible else { return }; foreground = eligible; reconcile()
    }
    func setHomeVisible(_ eligible: Bool) {
        guard home != eligible else { return }; home = eligible; reconcile()
    }
    @discardableResult func acquirePlayback() -> UUID? {
        guard !standby, !stopped else { return nil }; let id = UUID(); playback.insert(id); reconcile(); return id
    }
    func releasePlayback(_ id: UUID) {
        if playback.remove(id) != nil { reconcile() }
    }
    /// The built-in player has a single owner; additional players must hold their own explicit token.
    func setPlaybackActive(_ active: Bool) {
        if active, currentPlayer == nil { currentPlayer = acquirePlayback() }
        else if !active, let id = currentPlayer { currentPlayer = nil; releasePlayback(id) }
    }
    /// Called after media suspension, before the host hides the rendering surface. No automatic playback reacquisition.
    func setStandby(_ on: Bool) {
        guard on != standby else { return }; standby = on
        if on { playback.removeAll(); currentPlayer = nil; home = false; foreground = false }
        reconcile()
    }
    func controllerInteraction() {
        guard foreground, wanted, leases[.display] != nil else { return }
        let t = now(); guard lastInput.map({ t - $0 >= 10 }) ?? true else { return }
        lastInput = t
        // Real accepted gamepad interaction only; the OS normally tracks mouse and keyboard itself.
        let status = backend.activity(&activityID)
        if status != kIOReturnSuccess { log.error("Gamepad activity declaration failed: \(status, privacy: .public)") }
    }
    func stop() { stopped = true; playback.removeAll(); currentPlayer = nil; home = false; foreground = false; reconcile() }
    private func reconcile() {
        retry?.cancel(); retry = nil
        if wanted {
            for kind in [Kind.system, .display] where leases[kind] == nil {
                let (status, id) = backend.create(kind)
                if status == kIOReturnSuccess { leases[kind] = id; if kind == .display { observer?(true) } }
                else { log.error("Idle assertion creation failed: \(status, privacy: .public)") }
            }
        } else {
            lastInput = nil
            if activityID != 0, released(activityID) { activityID = 0 }
            for kind in [Kind.display, .system] {
                if let id = leases[kind], released(id) { leases[kind] = nil; if kind == .display { observer?(false) } }
            }
        }
        if wanted ? leases.count != 2 : hasUnreleasedAssertion {
            retry = Task { @MainActor [weak self, retryDelay] in
                do { try await Task.sleep(for: retryDelay) } catch { return }
                self?.reconcile()
            }
        }
    }
    private func released(_ id: IOPMAssertionID) -> Bool {
        let status = backend.release(id)
        // User activity declarations expire by design. An expired id no longer holds any assertion.
        if status == kIOReturnSuccess || status == kIOReturnNotFound { return true }
        log.error("Display assertion release failed: \(status, privacy: .public)"); return false
    }
}
