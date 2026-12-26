// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import IOKit.ps
import OSLog

/// One user-session assertion owned only by the home window, never by playback.
@MainActor
public final class HomeDisplayLease {
    public static let assertionName = "MacTheater Home (AC, foreground)"

    private let assertions: AssertionManager
    private let report: @MainActor (String, any Error) -> Void
    private let retryDelay: Duration
    private var wanted = false
    private var stopped = false
    private var lease: AssertionManager.Lease?
    private var retry: Task<Void, Never>?
    private var foregroundMonitor: Task<Void, Never>?
    private var actionObserver: (@MainActor (Bool) -> Void)?

    /// A result notification (never a request). A private single-consumer manager backs this lease.
    public func observeSuccessfulActions(_ observer: @escaping @MainActor (Bool) -> Void) {
        actionObserver = observer
    }

    /// Remains true after a failed release; do not claim OS teardown as an application success.
    public var hasUnreleasedAssertion: Bool { lease != nil }

    public static func system() -> HomeDisplayLease {
        HomeDisplayLease(backend: .system(named: assertionName), retryDelay: .seconds(1)) { operation, error in
            Logger(subsystem: "com.mactheater.app", category: "home-display")
                .error("Home display assertion \(operation, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    init(backend: AssertionManager.Backend, retryDelay: Duration,
         report: @escaping @MainActor (String, any Error) -> Void) {
        self.assertions = AssertionManager(backend: backend)
        self.retryDelay = retryDelay
        self.report = report
    }

    /// Checks the IOKit power-source snapshot. No shell, daemon, or preferences access.
    public static func systemOnAC() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return nil }
        switch source as String {
        case kIOPSACPowerValue: return true
        case kIOPSBatteryPowerValue: return false
        default: return nil
        }
    }

    /// Call on each AC, application activity, or visibility change; on closing/quit call `stop()`.
    /// Unknown AC is treated as ineligible, even for a previously acquired lease.
    public func update(onAC: Bool?, appActive: Bool, homeVisible: Bool) {
        let eligible = !stopped && onAC == true && appActive && homeVisible
        guard eligible != wanted || retry == nil else { return }
        wanted = eligible
        retry?.cancel()
        retry = nil
        reconcile()
    }

    /// M00 can pass this method directly to the M13 foreground-visible callback.
    /// Sample immediately, then once per second only while the home is foreground-visible.
    public func setForegroundVisible(_ visible: Bool) {
        setForegroundVisible(visible, sampleAC: Self.systemOnAC, interval: .seconds(1))
    }

    func setForegroundVisible(_ visible: Bool, sampleAC: @escaping @MainActor () -> Bool?, interval: Duration) {
        guard !stopped else { return }
        guard visible else {
            foregroundMonitor?.cancel()
            foregroundMonitor = nil
            update(onAC: nil, appActive: false, homeVisible: false)
            return
        }
        guard foregroundMonitor == nil else { return }
        update(onAC: sampleAC(), appActive: true, homeVisible: true)
        foregroundMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.update(onAC: sampleAC(), appActive: true, homeVisible: true)
            }
        }
    }

    /// Terminal for this window; use `setForegroundVisible` for reversible changes.
    public func stop() {
        stopped = true
        foregroundMonitor?.cancel()
        foregroundMonitor = nil
        update(onAC: nil, appActive: false, homeVisible: false)
    }

    private func reconcile() {
        do {
            if wanted, lease == nil {
                lease = try assertions.acquire()
                actionObserver?(true)
            } else if !wanted, let lease {
                try assertions.release(lease)
                self.lease = nil
                actionObserver?(false)
            }
        } catch {
            report(wanted ? "acquire" : "release", error)
            retry = Task { [weak self, retryDelay] in
                do { try await Task.sleep(for: retryDelay) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.retry = nil
                self.reconcile()
            }
        }
    }
}
