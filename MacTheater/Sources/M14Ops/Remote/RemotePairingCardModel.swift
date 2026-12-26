// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import Foundation

/// Shared presentation model for the two phone-remote cards (Settings → 手机遥控 and the management
/// window's 手机遥控 page). It wraps the real `CinemaRemoteService`, reference-counts card visibility,
/// starts the service when a card appears, and keeps a fresh single-use pairing code available
/// (lifetime: `CinemaRemoteService.pairingNonceLifetimeSeconds`, 10 minutes): expired codes and
/// codes consumed by a pairing are replaced automatically on the next tick, while an unexpired
/// code is kept unchanged so the 0.5-second poll never rotates it early.
///
/// The model never creates its own service or store; callers inject a `CinemaRemoteService` built
/// with an isolated store/port in tests, so the real 47808 listener and `~/Library` store are never
/// touched. Polling runs only while at least one card is active.
@MainActor
public final class RemotePairingCardModel: ObservableObject {
    public let service: CinemaRemoteService

    @Published public private(set) var isRunning = false
    @Published public private(set) var statusText = ""
    @Published public private(set) var pairingCode: String?
    @Published public private(set) var pairingURL: URL?
    @Published public private(set) var remainingSeconds = 0
    @Published public private(set) var deviceCount = 0
    @Published public private(set) var devices: [CinemaRemoteDevice] = []
    @Published public private(set) var macMuted = false
    @Published public private(set) var lastError: String?

    private var activeCount = 0
    private var pollTask: Task<Void, Never>?
    private var startInFlight: Task<Bool, Never>?
    private var serviceSubscription: AnyCancellable?

    public init(service: CinemaRemoteService) {
        self.service = service
        refresh(now: Date())
        // Keep the card's published snapshot in step with service changes (devices added/removed,
        // Mac mute, start/stop from another surface) even while no poll is running.
        serviceSubscription = service.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh(now: Date()) }
        }
    }

    deinit {
        // `serviceSubscription` is an `AnyCancellable`: releasing it cancels automatically.
        pollTask?.cancel()
    }

    /// True while at least one card is on screen.
    public var isActive: Bool { activeCount > 0 }

    // MARK: - Card lifecycle

    /// A card appeared: count it, start the service if it is not running, make sure a pairing code
    /// exists and begin the 0.5-second refresh loop. Safe to call for both cards at once.
    public func activate() async {
        activeCount += 1
        startPollingIfNeeded()
        refresh(now: Date())
        await ensureStarted()
        if service.isRunning {
            _ = service.ensurePairingCode(now: Date())
        }
        refresh(now: Date())
    }

    /// A card disappeared: release its reference. The last release stops polling but leaves the
    /// service running, so leaving the page never disconnects an already-paired phone.
    public func deactivate() {
        activeCount = max(0, activeCount - 1)
        if activeCount == 0 { stopPolling() }
        refresh(now: Date())
    }

    /// One polling step: republish state and, while a card is active, keep the pairing code fresh.
    /// Exposed so tests can advance time deterministically (`tick(now:)`) without a real timer.
    public func tick(now: Date = Date()) {
        refresh(now: now)
        guard activeCount > 0 else { return }
        // `ensurePairingCode` keeps an unexpired code as-is and only issues a replacement after
        // the full 10-minute lifetime has elapsed (or after a successful pairing consumed it).
        _ = service.ensurePairingCode(now: now)
        refresh(now: now)
    }

    /// Republish every field from the service. `now` drives the countdown so tests can inject time.
    public func refresh(now: Date = Date()) {
        isRunning = service.isRunning
        statusText = service.statusText
        pairingCode = service.pairingCode
        pairingURL = service.pairingURL
        remainingSeconds = CinemaRemoteService.pairingRemainingSeconds(until: service.pairingExpiresAt, now: now)
        deviceCount = service.devices.count
        devices = service.devices
        macMuted = service.macMuted
        lastError = service.lastError
    }

    // MARK: - User actions

    /// Starts the service (if stopped) and ensures a valid pairing code. Used by the settings
    /// "开启手机遥控服务" row and by retry buttons; unlike `activate()` it does not change the
    /// reference count, so a retry never leaks an activation.
    public func startService() async {
        await ensureStarted()
        if service.isRunning {
            _ = service.ensurePairingCode(now: Date())
        }
        refresh(now: Date())
    }

    /// Stops the service from a card or settings row. Paired devices stay paired; the current
    /// pairing code is cleared by the service. A visible card does not auto-restart on tick.
    public func stopService() {
        if service.isRunning { service.stop() }
        refresh(now: Date())
    }

    /// Toggles the service from the card's start/stop button.
    public func toggleService() async {
        if service.isRunning { stopService() } else { await startService() }
    }

    /// Replaces the current pairing code with a fresh single-use one (same 10-minute lifetime).
    /// Returns nil while stopped.
    @discardableResult
    public func refreshCode() -> String? {
        guard service.isRunning else {
            refresh(now: Date())
            return nil
        }
        let code = service.createPairingNonce()
        refresh(now: Date())
        return code
    }

    /// Confirms the new Mac mute state through the service's audio backend contract.
    @discardableResult
    public func setMacMuted(_ muted: Bool) async -> Bool {
        let ok = await service.setMacMuted(muted)
        refresh(now: Date())
        return ok
    }

    /// Removes one paired phone. The service closes its WS with 4401 and invalidates its cookie.
    @discardableResult
    public func removeDevice(_ id: UUID) -> Bool {
        let ok = service.removeDevice(id)
        refresh(now: Date())
        return ok
    }

    // MARK: - Private

    /// Starts the service at most once even when both cards activate at the same moment.
    private func ensureStarted() async {
        if service.isRunning { return }
        if let startInFlight {
            _ = await startInFlight.value
            return
        }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            // HTTPS is the default: reuse/generate the app-private self-signed certificate
            // before start. An explicit management-page opt-out starts plaintext HTTP with
            // no certificate (phone voice is unavailable there because browsers require a
            // secure context for microphone capture).
            if !self.service.isSecure && self.service.requiresTLS {
                do {
                    _ = try self.service.configureSelfSignedTLS()
                } catch {
                    self.lastError = error.localizedDescription
                    return false
                }
            }
            do {
                try await self.service.start()
                return true
            } catch {
                if !self.service.isRunning { self.lastError = error.localizedDescription }
                return false
            }
        }
        startInFlight = task
        _ = await task.value
        startInFlight = nil
        if service.lastError != nil, service.isRunning { lastError = nil }
    }

    private func startPollingIfNeeded() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { break }
                guard let self, !Task.isCancelled else { break }
                self.tick(now: Date())
            }
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }
}
