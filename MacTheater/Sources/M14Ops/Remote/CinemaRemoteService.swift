// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Combine
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Network

/// Admission decision for `POST /api/ai/voice`. Extracted so the game-mode rule can be tested
/// directly and so the route checks it before any authorization, rate limit or transcription.
enum RemoteVoiceAdmission: Equatable, Sendable {
    case allowed
    case gameMode
    case unauthorized
}

/// LAN-only phone remote. All public mutation and all UI command delivery happen on MainActor.
/// The listener deliberately lives in M14Ops instead of CoreKit's loopback-only HTTPServer.
@MainActor
public final class CinemaRemoteService: ObservableObject {
    // MARK: - Pairing nonce lifetime

    /// Lifetime of the single-use phone-pairing nonce, in seconds (10 minutes).
    ///
    /// The original 60-second lifetime could expire while the phone was still loading the HTTPS
    /// page or the user was accepting the self-signed certificate, so a scanned QR code failed as
    /// "配对失败或配对码已过期" before it could auto-pair. Ten minutes leaves enough headroom
    /// while staying single-use: a successful redeem, stop(), or expiry still clears the nonce,
    /// and the attempt limits and random nonce generation are unchanged.
    public static let pairingNonceLifetimeSeconds: Int = 600
    /// The same lifetime as a `TimeInterval`, for expiry arithmetic.
    public static var pairingNonceLifetime: TimeInterval { TimeInterval(pairingNonceLifetimeSeconds) }
    /// User-facing lifetime label shared by every pairing card, help copy and test.
    public static var pairingNonceLifetimeLabel: String { "\(pairingNonceLifetimeSeconds / 60) 分钟" }
    /// Whole seconds until `expiry` (0 when none/expired), capped at the centralized lifetime.
    /// `now` is injectable so both cards can render a deterministic countdown.
    public static func pairingRemainingSeconds(until expiry: Date?, now: Date = Date()) -> Int {
        guard let expiry else { return 0 }
        return min(pairingNonceLifetimeSeconds, max(0, Int(expiry.timeIntervalSince(now).rounded(.up))))
    }

    @Published public private(set) var isRunning = false
    @Published public private(set) var isEnabled = false
    @Published public private(set) var devices: [CinemaRemoteDevice] = []
    @Published public private(set) var url: URL?
    @Published public private(set) var port: UInt16
    @Published public private(set) var macMuted = false
    @Published public private(set) var pairingCode: String?
    @Published public private(set) var captureStatus = "未配置影院窗口"
    @Published public private(set) var lastError: String?

    /// Receives validated semantic commands after authentication and service-level mute updates.
    public var commandHandler: (@MainActor @Sendable (CinemaRemoteCommand) async -> Bool)?
    /// Returns one JSON object. Invalid output is replaced with a minimal status object.
    public var stateProvider: (@MainActor @Sendable () -> String)?
    /// Optional async JPEG provider used only when no live capture frame is cached (`currentJPEG()`).
    /// It is kept as a safe compatibility hook: an app that has an independent snapshot source may
    /// wire it, and the cache is never fed from it. Capture frames use `ingestCaptureFrame` directly.
    public var snapshotHandler: (@MainActor @Sendable () async -> Data?)?
    /// The only path allowed to change actual audio. Success, including unmuting, returns true.
    public var macMuteHandler: (@MainActor @Sendable (Bool) async throws -> Bool)?
    /// Called once per launch when capture cannot start because screen recording is off.
    /// The app opens System Settings; the service itself does not present UI.
    public var onScreenRecordingNeeded: (@MainActor () -> Void)?
    /// Local speech-to-text for the phone AI page (`POST /api/ai/voice`). Nil disables that
    /// endpoint; the app wires the bundled whisper.cpp actor here. Audio never leaves this Mac.
    public var voiceTranscriber: (any VoiceTranscribing)?
    /// `POST /api/ai/voice` refusal while a game session has suspended local voice.
    nonisolated public static let gameModeVoiceDisabledMessage = "游戏模式中已关闭语音模型"
    /// Browser microphone APIs require a secure context; plaintext HTTP never qualifies.
    nonisolated public static let voiceHTTPSRequiredMessage =
        "手机语音需要 HTTPS 安全连接：请在 Mac 管理页「手机遥控」勾选「使用 HTTPS 证书」并重新配对后再试"

    public var statusText: String {
        if let lastError { return lastError }
        if isRunning { return (url?.absoluteString ?? "监听中") + " · " + captureStatus }
        return isEnabled ? "已启用，等待启动" : "未启用"
    }

    public let store: CinemaRemoteStore
    private var listener: NWListener?
    private var startWaiter: CheckedContinuation<Void, any Error>?
    private var startTimeout: Task<Void, Never>?
    private var peers: [UUID: RemotePeer] = [:]
    private var nonceDigest: String?
    private var nonceExpiresAt: Date?
    private var pairingAttempts: [String: [Date]] = [:]
    private var globalPairingAttempts: [Date] = []
    private var deviceActions: [UUID: [Date]] = [:]
    private var devicePointers: [UUID: [Date]] = [:]
    private var snapshotRequests: [UUID: [Date]] = [:]
    private var voiceRequests: [UUID: [Date]] = [:]
    /// Phones currently capturing a voice command via `POST /api/ai/listening`. The deadline
    /// refreshes on every start; a crashed/closed phone therefore cannot leave the Mac muted.
    private var voiceListeningDeadlines: [UUID: Date] = [:]
    private var voiceListeningMutedByUs = false
    private var voiceListeningMuteInFlight = false
    /// Longest continuous capture is 20 s of silence wait + 12 s of speech (~32 s wall time
    /// after the mute starts). Keep the lease above that so a late-first-word utterance does
    /// not get silently unmuted mid-speech; an abandoned phone still restores after 45 s.
    private static let voiceListeningLease: TimeInterval = 45
    /// Latest JPEG ingested while the service was running. Cleared on stop so a restart never
    /// serves a frame from the previous service generation (R2-NET-04).
    private var cachedJPEG: Data?
    private var captureTask: Task<Void, Never>?
    private let screenCapture = RemoteScreenCapture(window: nil)
    private weak var window: NSWindow?
    private var playbackActive = false
    /// 全屏视频即将或正在显示。手机据此进入串流；没有手机时不抓帧、不编码。
    private var streamingDesired = false
    /// True from `setGameMode(true)` until `setGameMode(false)`. Read-only for callers (the phone
    /// AI page can query `/api/state`, which exposes the same flag as `gameMode`). While active,
    /// capture is stopped and `POST /api/ai/voice` is refused without starting whisper.
    @Published public private(set) var gameMode = false
    public var requestGameReturn: (@MainActor () async -> Bool)?
    private var pendingReturn: UUID?
    func returnFromGame(generation: UUID, device: UUID) async -> Bool {
        guard gameMode, generation == captureGeneration, pendingReturn == nil,
              isRunning, phoneChannelReady, devices.contains(where: { $0.id == device && phoneDeviceMatchesChannel($0) }),
              let requestGameReturn else { return false }
        pendingReturn = generation
        defer { if pendingReturn == generation { pendingReturn = nil } }
        return await requestGameReturn()
    }
    private var captureGeneration = UUID()

    /// Suspend capture, normal input and local voice without stopping the paired control service.
    /// Entering game mode also terminates an in-flight whisper-cli transcription immediately.
    public func setGameMode(_ active: Bool) {
        guard active != gameMode else { return }
        gameMode = active
        captureGeneration = UUID()
        pendingReturn = nil
        cachedJPEG = nil
        streamArm?.cancel(); streamArm = nil
        if active {
            streamingDesired = false
            screenCapture.setWantsStream(false)
            screenCapture.stop()
            // Do not leave whisper-cli consuming CPU/RSS while the game runs. The waiting
            // `/api/ai/voice` request then fails with 409 and the game-mode message.
            if let transcriber = voiceTranscriber {
                Task { await transcriber.cancelCurrent() }
            }
            // A game is taking over. Do not carry a temporary voice-listening mute into it.
            endVoiceListeningLease()
        } else { refreshCaptureDemand(armFreshRecording: false) }
        refreshCaptureStatus()
        Task { await broadcastState() }
    }
    private var streamArm: Task<Void, Never>?

    private var secureEndpoint: SecureRemoteEndpoint?
    private var requireTLS: Bool
    public var isSecure: Bool { secureEndpoint != nil }
    public var secureHost: String? { secureEndpoint?.origin.host }
    /// True when the management page asked for HTTPS. Unchecked, the LAN remote stays plaintext HTTP.
    public var requiresTLS: Bool { requireTLS }
    /// HTTPS is ready, or the user left the certificate option off and plaintext LAN is allowed.
    public var phoneChannelReady: Bool { isSecure || !requireTLS }
    public func phoneAllowsAI(_ device: CinemaRemoteDevice) -> Bool {
        guard device.enabled, phoneChannelReady else { return false }
        if isSecure { return device.allowsAI && device.secureAuthority == secureEndpoint?.origin.authority }
        return !requireTLS
    }
    private func phoneDeviceMatchesChannel(_ device: CinemaRemoteDevice) -> Bool {
        guard device.enabled else { return false }
        if let secureEndpoint { return device.secureAuthority == secureEndpoint.origin.authority }
        return !requireTLS && device.secureAuthority == nil
    }
    /// App-private directory for the one-click self-signed identity. It sits beside the remote
    /// store, so a service built with an isolated temporary store never touches the real app data.
    public var selfSignedIdentityDirectory: URL {
        store.fileURL.deletingLastPathComponent().appendingPathComponent("tls-selfsigned", isDirectory: true)
    }
    public var onAccessRevoked: ((UUID) -> Void)?
    public let aiHub = RemoteAIHub()
    fileprivate func revokeAI(_ id: UUID) {
        aiHub.revoke(id); onAccessRevoked?(id)
        for peer in Array(peers.values) where peer.aiSocket && peer.deviceID == id { peer.requestClose(code: 4403) }
    }

    public func configureTLS(host: String, identity: RemoteIdentity) throws {
        guard !isRunning, listener == nil, startWaiter == nil else { throw CinemaRemoteError.invalidRequest }
        let origin = try RemoteOrigin(host: host, port: port)
        let endpoint = SecureRemoteEndpoint(origin: origin, identity: identity)
        _ = try endpoint.parameters()
        try applySecureAuthority(origin.authority)
        secureEndpoint = endpoint
        lastError = nil
    }

    /// One-click self-signed HTTPS/WSS setup: ensure an app-private certificate for `host` (or
    /// the local hostname when nil) and configure the secure endpoint. Does not start listening;
    /// callers then call `start()` (the pairing card model does this automatically).
    ///
    /// - Reuses the stored identity when the host matches and >30 days remain.
    /// - Regenerates for a changed hostname/expired/near-expiry/corrupt state (old files cleaned).
    /// - Never touches the login Keychain, the system trust store, or any network service.
    ///
    /// Returns the normalized host that the endpoint is now bound to. On failure `lastError`
    /// carries a readable message and the error is rethrown.
    @discardableResult
    public func configureSelfSignedTLS(host: String? = nil, now: Date = Date()) throws -> String {
        guard !isRunning, listener == nil, startWaiter == nil else { throw CinemaRemoteError.invalidRequest }
        let identityStore = SelfSignedIdentityStore(directory: selfSignedIdentityDirectory)
        do {
            let requested: String
            if let host {
                requested = host
            } else if let suggested = SelfSignedIdentityStore.suggestedHostname() {
                requested = suggested
            } else if let stored = try identityStore.existing(now: now) {
                // No usable local hostname available: keep a still-valid stored identity usable.
                requested = stored.host
            } else {
                throw SelfSignedIdentityError.hostnameUnavailable
            }
            let target = try SelfSignedIdentityStore.normalizeHost(requested)
            let identity = try identityStore.ensure(host: target, now: now)
            try configureTLS(host: target, identity: identity)
            lastError = nil
            return secureHost ?? target
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Startup helper: when a still-valid app-private self-signed identity exists, configure TLS
    /// from it without renewing, touching the network, or changing the store's pairing authority
    /// (the stored host is used, so existing pairings stay valid).
    ///
    /// An older identity that lived in a keychain file is the exception. Opening it makes macOS
    /// ask for a password the user was never shown. It is replaced once, for the same hostname,
    /// with a certificate file that is loaded only into this process. The phone will see a new
    /// self-signed certificate and must trust it again.
    /// Returns the configured host, or nil when there is no usable stored identity. App launch can
    /// call this before the existing `isEnabled && isSecure` auto-start check.
    @discardableResult
    public func loadStoredSelfSignedTLS(now: Date = Date()) throws -> String? {
        if let secureHost { return secureHost }
        guard requireTLS, !isRunning, listener == nil, startWaiter == nil else { return nil }
        let identityStore = SelfSignedIdentityStore(directory: selfSignedIdentityDirectory)
        if let legacy = identityStore.legacyHost() {
            return try configureSelfSignedTLS(host: legacy, now: now)
        }
        guard let stored = try identityStore.existing(now: now) else { return nil }
        try configureTLS(host: stored.host, identity: stored.identity)
        return secureHost ?? stored.host
    }

    /// Applies the authority every remaining pairing must be bound to. Devices paired for a
    /// different authority are removed from the store *and* their live AI state is revoked in the
    /// same step: in-flight turns are cancelled, pending approvals are revoked through
    /// `onAccessRevoked`, and any socket still attached to the removed device is closed. Called
    /// only by `configureTLS`, after it has validated the certificate endpoint.
    func applySecureAuthority(_ authority: String) throws {
        let removed = store.value.devices.filter { $0.secureAuthority != authority }.map(\.id)
        try store.update { data in
            data.devices.removeAll { $0.secureAuthority != authority }
        }
        devices = store.value.devices
        for id in removed {
            for peer in Array(peers.values) where peer.deviceID == id { peer.requestClose(code: 4401) }
            revokeAI(id)
        }
    }

    /// Persist the management-page HTTPS checkbox. The listener must be stopped first.
    /// Turning the option off drops the in-memory TLS endpoint so the next start is plaintext HTTP.
    /// Turning it off is a deliberate choice and prevents the compatibility migration from
    /// re-enabling HTTPS; phone voice needs a secure context and stays unavailable in this mode.
    public func setRequiresTLS(_ required: Bool) throws {
        guard !isRunning, listener == nil, startWaiter == nil else { throw CinemaRemoteError.invalidRequest }
        requireTLS = required
        if !required { secureEndpoint = nil }
        try store.update {
            $0.settings.tlsRequired = required
            $0.settings.tlsChoiceMade = true
        }
        lastError = nil
    }

    public func authorizeAI(_ id: UUID, ai: Bool, approve: Bool) throws {
        guard let i = store.value.devices.firstIndex(where: { $0.id == id && $0.enabled }),
              phoneAllowsAI(store.value.devices[i]) || (!ai && phoneDeviceMatchesChannel(store.value.devices[i])) else {
            throw CinemaRemoteError.unauthorized
        }
        if isSecure {
            guard store.value.devices[i].secureAuthority == secureEndpoint?.origin.authority else {
                throw CinemaRemoteError.unauthorized
            }
        } else if requireTLS {
            throw CinemaRemoteError.unauthorized
        }
        try store.update { data in
            data.devices[i].aiAllowed = ai
            data.devices[i].approvalAllowed = ai && approve
        }
        devices = store.value.devices
        if !ai || !approve { revokeAI(id) }
        Task { await broadcastState() }
    }

    public init(store injectedStore: CinemaRemoteStore? = nil, port: UInt16? = nil, requireTLS: Bool = false) throws {
        self.requireTLS = requireTLS
        let store = try injectedStore ?? CinemaRemoteStore()
        self.store = store
        self.port = port ?? store.value.settings.port
        self.isEnabled = store.value.settings.enabled
        // Mac mute is session-owned. MTApp's separate audio snapshot owns crash recovery; a
        // persisted boolean alone cannot prove the current hardware state after restart.
        self.macMuted = false
        self.devices = store.value.devices
        // 1.5.0.14：配对即全权限；旧版手动关闭/未授权的安全配对在载入时升级为全部权限。
        // 旧 HTTP 配对（secureAuthority == nil）永远不获 AI/审批权限，不在此范围。
        if self.devices.contains(where: {
            $0.secureAuthority != nil && ($0.aiAllowed != true || $0.approvalAllowed != true)
        }) {
            var upgraded = self.devices
            for index in upgraded.indices { upgraded[index].grantAllSecurePermissions() }
            self.devices = upgraded
            try? store.update { data in
                for index in data.devices.indices { data.devices[index].grantAllSecurePermissions() }
            }
        }
        aiHub.deliver = { [weak self] id, event in
            guard let self, self.phoneChannelReady, self.isRunning,
                  self.devices.contains(where: { $0.id == id && self.phoneAllowsAI($0) }),
                  let data = try? JSONEncoder().encode(event) else { return }
            for peer in Array(self.peers.values) where peer.aiSocket && peer.deviceID == id { peer.sendAI(data) }
        }
        guard self.port > 0 else { throw CinemaRemoteError.invalidRequest }
    }

    public func start() async throws {
        do { try await startListener() }
        catch {
            if error is CancellationError { throw error }
            lastError = error.localizedDescription
            throw error
        }
    }

    private func startListener() async throws {
        if isRunning { return }
        guard startWaiter == nil else { throw CinemaRemoteError.listenFailed }
        lastError = nil
        guard !requireTLS || secureEndpoint != nil else { throw CinemaRemoteError.certificateRequired }
        let parameters = try secureEndpoint?.parameters() ?? .tcp
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
        self.listener = listener
        startWaiter = nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            startWaiter = continuation
            startTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, self.startWaiter != nil else { return }
                self.listener?.stateUpdateHandler = nil; self.listener?.cancel(); self.listener = nil
                self.isRunning = false; self.isEnabled = false; self.cachedJPEG = nil
                self.lastError = CinemaRemoteError.listenFailed.localizedDescription
                self.finishStart(throwing: CinemaRemoteError.listenFailed)
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self, weak listener] in
                    guard let self, let listener, self.listener === listener else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.lastError = nil
                        self.port = listener.port?.rawValue ?? self.port
                        self.isRunning = true
                        self.isEnabled = true
                        self.url = self.makeURL()
                        do { try self.store.update { $0.settings.enabled = true; $0.settings.port = self.port } }
                        catch {
                            self.listener?.stateUpdateHandler = nil; self.listener?.cancel(); self.listener = nil
                            self.isRunning = false; self.isEnabled = false; self.url = nil; self.cachedJPEG = nil
                            self.lastError = CinemaRemoteError.storageUnavailable.localizedDescription
                            self.finishStart(throwing: CinemaRemoteError.storageUnavailable)
                            return
                        }
                        self.refreshCaptureStatus()
                        self.startCaptureLoopIfNeeded()
                        self.startScreenCaptureIfNeeded()
                        self.finishStart()
                    case .failed:
                        self.listener = nil; listener.cancel()
                        self.isRunning = false; self.isEnabled = false; self.cachedJPEG = nil
                        self.lastError = CinemaRemoteError.listenFailed.localizedDescription
                        self.finishStart(throwing: CinemaRemoteError.listenFailed)
                    case .cancelled:
                        self.isRunning = false; self.isEnabled = false; self.cachedJPEG = nil
                        self.finishStart(throwing: CancellationError())
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    private func finishStart(throwing error: (any Error)? = nil) {
        startTimeout?.cancel(); startTimeout = nil
        let waiter = startWaiter; startWaiter = nil
        if let error { waiter?.resume(throwing: error) } else { waiter?.resume() }
    }

    /// Stops listening without revoking any pairing. `persistEnabled` only controls whether the
    /// user's "service enabled" preference is written as false (management "stop service" does;
    /// process exit does not). Devices/cookies stay valid across a stop/start cycle.
    ///
    /// Every peer receives close 1001 (going away) regardless of `persistEnabled`: a stopped
    /// service is not a revoked pairing, so the phone must keep its authorization and reconnect
    /// automatically. Only `removeDevice` / a disabled device sends 4401 (R2-NET-01).
    public func stop(persistEnabled: Bool = true) {
        let wasStarting = startWaiter != nil
        finishStart(throwing: CancellationError())
        guard isRunning || listener != nil || wasStarting else { return }
        isRunning = false; isEnabled = false; url = nil
        if persistEnabled { lastError = nil }
        listener?.stateUpdateHandler = nil; listener?.newConnectionHandler = nil
        listener?.cancel(); listener = nil
        for peer in Array(peers.values) { peer.requestClose(code: 1001) }
        for device in devices { revokeAI(device.id) }
        captureTask?.cancel(); captureTask = nil
        // captureTask is the expiry driver for temporary voice-listening mutes. If the user
        // stops the service while a phone is listening, release that mute here instead of
        // leaving the Mac silent with no timer left to restore it.
        endVoiceListeningLease()
        screenCapture.stop()
        cachedJPEG = nil
        nonceDigest = nil; nonceExpiresAt = nil; pairingCode = nil
        if persistEnabled { try? store.update { $0.settings.enabled = false } }
        refreshCaptureStatus()
    }

    public func toggle() async throws {
        if isRunning { stop() } else { try await start() }
    }

    /// A fresh, single-use pairing nonce valid for `pairingNonceLifetimeSeconds` (10 minutes).
    /// The plaintext is shown only in management.
    @discardableResult
    public func createPairingNonce() -> String { createPairingNonce(now: Date()) }

    private func createPairingNonce(now: Date) -> String {
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<10).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        let code = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        nonceDigest = CinemaRemoteStoreData.tokenDigest(code)
        nonceExpiresAt = now.addingTimeInterval(Self.pairingNonceLifetime)
        pairingCode = code
        return code
    }

    /// Expiry of the current pairing nonce, or nil when no code is active.
    public var pairingExpiresAt: Date? { nonceExpiresAt }

    /// Whole seconds until the current pairing code expires (0 when none/expired), capped at the
    /// centralized `pairingNonceLifetimeSeconds`.
    public var pairingRemainingSeconds: Int {
        Self.pairingRemainingSeconds(until: nonceExpiresAt)
    }

    /// Pairing page URL with the current one-time nonce appended (`<service url>?nonce=<code>`),
    /// ready for QR generation. Nil while the service has no LAN URL or no active pairing code.
    public var pairingURL: URL? {
        guard let url, let code = pairingCode,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: "nonce", value: code)]
        return components.url
    }

    /// Returns the current unexpired pairing code, creating a fresh single-use one when the service
    /// is running and no code exists or the previous one expired (cards poll this so a consumed or
    /// expired code is replaced automatically; an unexpired code is kept until its full
    /// `pairingNonceLifetimeSeconds` has elapsed). Returns nil while the service is not running
    /// and never creates a nonce for a stopped service.
    @discardableResult
    public func ensurePairingCode(now: Date = Date()) -> String? {
        guard isRunning else { return nil }
        if let code = pairingCode, let expiry = nonceExpiresAt, expiry > now { return code }
        return createPairingNonce(now: now)
    }

    /// Starts the listener only when it is not already running; used by cards when they appear.
    public func startIfNeeded() async throws {
        if isRunning { return }
        try await start()
    }

    @discardableResult
    public func removeDevice(_ id: UUID) -> Bool {
        do {
            try store.update { $0.devices.removeAll { $0.id == id } }
            devices = store.value.devices
            deviceActions[id] = nil; devicePointers[id] = nil; snapshotRequests[id] = nil
            for peer in Array(peers.values) where peer.deviceID == id { peer.requestClose(code: 4401) }
            revokeAI(id)
            return true
        } catch {
            captureStatus = "无法保存设备撤销"
            return false
        }
    }

    @discardableResult
    public func setDeviceMuted(_ muted: Bool, id: UUID) -> Bool {
        do {
            try store.update { data in
                guard let index = data.devices.firstIndex(where: { $0.id == id }) else { return }
                data.devices[index].muted = muted
            }
            devices = store.value.devices
            return devices.contains { $0.id == id && $0.muted == muted }
        } catch { return false }
    }

    /// Returns true only after the injected audio backend confirms the new mute state.
    @discardableResult
    public func setMacMuted(_ muted: Bool) async -> Bool {
        // Any public mute/unmute (remote page, management card, AI audio tool) takes ownership
        // away from the temporary voice-listening lease. Otherwise ending listening could undo
        // the user's deliberate choice.
        voiceListeningMutedByUs = false
        return await applyMacMuted(muted)
    }

    /// Internal hardware mute path used by the voice-listening lease. Public callers must go
    /// through `setMacMuted` so they clear temporary-mute ownership.
    private func applyMacMuted(_ muted: Bool) async -> Bool {
        guard let handler = macMuteHandler, (try? await handler(muted)) == true else { return false }
        do {
            // Session state is authoritative; never persist a bare true that could masquerade as
            // recovered hardware state after a restart.
            try store.update { $0.settings.macMuted = false }
            macMuted = muted
            await broadcastState()
            return true
        } catch {
            let rolledBack = (try? await handler(macMuted)) == true
            captureStatus = rolledBack ? "静音状态保存失败，已恢复原音量" : "静音状态保存失败，音量回滚也未确认"
            await broadcastState()
            return false
        }
    }

    /// configureWindow may precede start. The window is never retained by the service.
    public func configureWindow(_ window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        cachedJPEG = nil
        screenCapture.configureWindow(window)
        if isRunning && (screenCapture.state == .running || screenCapture.state == .starting) {
            screenCapture.stop()
        }
        refreshCaptureStatus()
        startCaptureLoopIfNeeded()
        refreshCaptureDemand(armFreshRecording: streamingDesired)
    }

    /// 浏览器打开时，抓屏只取网页矩形。不传或返回 nil 时抓整窗。
    public func setPageCropProvider(_ provider: (@MainActor (NSWindow) -> CGRect?)?) {
        screenCapture.pageCropProvider = provider
    }

    public func setPlaybackActive(_ active: Bool) {
        playbackActive = active
        screenCapture.setPlaybackActive(active)
        refreshCaptureStatus()
    }

    /// 播放器已摆上画面，或网页全屏正在进入。先通知手机进入静音串流，再晚一拍重开编码器。
    public func setRemoteStreaming(_ active: Bool) {
        guard !gameMode, streamingDesired != active else { return }
        streamingDesired = active
        if active { muteConnectedPhones() }
        refreshCaptureDemand(armFreshRecording: active)
        Task { await broadcastState() }
    }

    private var hasPhone: Bool {
        peers.values.contains { $0.webSocket && !$0.aiSocket && !$0.closed && $0.deviceID != nil }
    }

    private func muteConnectedPhones() {
        for peer in peers.values {
            guard peer.webSocket, !peer.aiSocket, !peer.closed, let id = peer.deviceID else { continue }
            _ = setDeviceMuted(true, id: id)
        }
    }

    /// 新的手机 WebSocket。若已经在串流，这台手机默认静音，并重开一段能解的关键帧。
    fileprivate func notePhoneSocket(_ deviceID: UUID) {
        if streamingDesired { _ = setDeviceMuted(true, id: deviceID) }
        refreshCaptureDemand(armFreshRecording: streamingDesired)
        Task { await broadcastState() }
    }

    /// 没手机就停掉抓屏。有手机且未进全屏视频时只留 1fps 预览。进入串流后才编码。
    private func refreshCaptureDemand(armFreshRecording: Bool) {
        guard isRunning else { return }
        guard !gameMode, hasPhone, window != nil else {
            streamArm?.cancel(); streamArm = nil
            screenCapture.setWantsStream(false)
            if screenCapture.state == .running || screenCapture.state == .starting {
                screenCapture.stop()
            }
            return
        }
        screenCapture.setWantsStream(streamingDesired)
        startScreenCaptureIfNeeded()
        guard streamingDesired, armFreshRecording else {
            if !streamingDesired { streamArm?.cancel(); streamArm = nil }
            return
        }
        streamArm?.cancel()
        streamArm = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, self.streamingDesired, self.hasPhone else { return }
            self.screenCapture.armFreshRecording()
        }
    }

    public func broadcastState() async {
        for peer in Array(peers.values) { await peer.sendState() }
    }

    /// JPEG capture callbacks carry raw JPEG bytes; WS/snapshot storage carries a kind prefix.
    public static func jpegPayload(_ data: Data) -> Data { Data([1]) + data }

    /// Normalizes the two capture callback contracts for transport and protocol tests.
    public static func capturePayload(kind: UInt8, data: Data) -> Data? {
        if kind == 1 { return jpegPayload(data) }
        guard kind == 2 || kind == 3, data.first == kind else { return nil }
        return data
    }

    /// Single ingestion point for capture callbacks and integration tests.
    public func ingestCaptureFrame(_ kind: UInt8, _ data: Data) {
        guard !gameMode, let payload = Self.capturePayload(kind: kind, data: data) else { return }
        broadcastEncodedFrame(payload)
    }

    /// Initialization segment a newly upgraded WS client may replay. It always comes from the
    /// capture side's current recording (`RemoteScreenCapture.currentInitializationSegment`) and
    /// is only deliverable while playback is active; the service keeps no replay cache of its own,
    /// so paused/non-playing sessions and stale recordings are never replayed (R-P0-03/R2-NET-05).
    public func currentInitializationSegment() -> (id: UUID, sequence: Int, data: Data)? {
        guard !gameMode, (playbackActive || streamingDesired), isRunning else { return nil }
        return screenCapture.currentInitializationSegment
    }

    fileprivate func initializationPayload() -> Data? {
        guard playbackActive || streamingDesired else { return nil }
        return currentInitializationSegment().map(encodedInitialization)
    }

    private func broadcastEncodedFrame(_ payload: Data) {
        guard isRunning, let kind = payload.first, [1, 2, 3].contains(kind),
              kind == 1 || playbackActive || streamingDesired, payload.count <= 8 * 1024 * 1024 else { return }
        // Cache only a frame that passed the running/kind/size checks above, so frames arriving
        // while stopped or oversized payloads never become the snapshot source (R2-NET-04).
        if kind == 1 { cachedJPEG = Data(payload.dropFirst()) }
        let frame = RemoteWebSocketCodec.serverFrame(payload: payload, opcode: .binary)
        for peer in Array(peers.values) { peer.sendFrame(frame) }
    }

    private func encodedInitialization(_ segment: (id: UUID, sequence: Int, data: Data)) -> Data {
        var payload = Data([2])
        withUnsafeBytes(of: segment.id.uuid) { payload.append(contentsOf: $0) }
        let sequence = UInt32(clamping: segment.sequence)
        for shift in stride(from: 24, through: 0, by: -8) { payload.append(UInt8((sequence >> shift) & 0xff)) }
        payload.append(segment.data)
        return payload
    }

    // MARK: - Network

    private func accept(_ connection: NWConnection) {
        guard isRunning, peers.count < 64 else { connection.cancel(); return }
        guard peers.values.filter({ $0.deviceID == nil }).count < 16 else { connection.cancel(); return }
        let peer = RemotePeer(connection: connection, service: self)
        peers[peer.id] = peer
        peer.start()
    }

    fileprivate func remove(_ peer: RemotePeer) {
        let wasPhone = peer.webSocket && peer.deviceID != nil
        peers.removeValue(forKey: peer.id)
        if wasPhone { refreshCaptureDemand(armFreshRecording: false) }
    }

    fileprivate func redeem(_ nonce: String, name: String, source: String) throws -> (token: String, device: CinemaRemoteDevice) {
        let now = Date()
        globalPairingAttempts.removeAll { now.timeIntervalSince($0) >= 60 }
        pairingAttempts = pairingAttempts.filter { $0.value.contains { now.timeIntervalSince($0) < 60 } }
        var attempts = pairingAttempts[source, default: []]
        attempts.removeAll { now.timeIntervalSince($0) >= 60 }
        guard attempts.count < 10, globalPairingAttempts.count < 100 else { throw CinemaRemoteError.rateLimited }
        attempts.append(now); pairingAttempts[source] = attempts; globalPairingAttempts.append(now)
        guard let digest = nonceDigest, let expiry = nonceExpiresAt, expiry > now,
              digest == CinemaRemoteStoreData.tokenDigest(nonce) else { throw CinemaRemoteError.invalidRequest }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, cleanName.count <= 60,
              !cleanName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw CinemaRemoteError.invalidRequest
        }
        guard devices.count < 32 else { throw CinemaRemoteError.rateLimited }
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        let token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var device = CinemaRemoteDevice(name: cleanName, tokenSHA256: CinemaRemoteStoreData.tokenDigest(token))
        device.secureAuthority = secureEndpoint?.origin.authority
        if isSecure {
            device.grantAllSecurePermissions()
        } else if !requireTLS {
            device.aiAllowed = true
            device.approvalAllowed = true
        }
        try store.update { $0.devices.append(device) }
        devices = store.value.devices
        // Consume only after every validation and the durable write succeed.
        nonceDigest = nil; nonceExpiresAt = nil; pairingCode = nil
        return (token, device)
    }

    fileprivate func authenticate(_ cookie: String?) -> CinemaRemoteDevice? {
        guard let cookie else { return nil }
        for item in cookie.split(separator: ";") {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            if pair[0].trimmingCharacters(in: .whitespaces) != (isSecure ? "__Host-mt_remote" : "mt_remote") { continue }
            let digest = CinemaRemoteStoreData.tokenDigest(String(pair[1]))
            return devices.first { $0.tokenSHA256 == digest && phoneDeviceMatchesChannel($0) }
        }
        return nil
    }

    fileprivate func touch(_ deviceID: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == deviceID }),
              Date().timeIntervalSince(devices[index].lastSeenAt) > 30 else { return }
        do {
            try store.update { data in
                if let index = data.devices.firstIndex(where: { $0.id == deviceID }) {
                    data.devices[index].lastSeenAt = Date()
                }
            }
            devices = store.value.devices
        } catch { /* Authentication and revocation remain authoritative. */ }
    }

    public func allowedHost(_ host: String) -> Bool {
        if let secureEndpoint { return host.lowercased() == secureEndpoint.origin.authority }
        return !requireTLS && Self.isAllowedLANHost(host, port: port)
    }

    fileprivate func pairingCookie(_ token: String) -> String {
        secureEndpoint?.origin.cookie(token) ?? "mt_remote=\(token); Path=/; HttpOnly; SameSite=Lax; Max-Age=31536000"
    }

    /// Strips a port and RFC 3986 IPv6 brackets, canonicalizes IPv6 literals (`0:0:…:1` -> `::1`)
    /// and rejects Host values that carry a path, userinfo, query, or fragment.
    /// Exposed for protocol/host matrix tests.
    public static func normalizedHost(_ host: String) -> String? { hostComponents(host)?.name }

    public static func normalizedHost(_ host: String, port: UInt16) -> String? {
        guard let components = hostComponents(host), components.port == (port == 80 ? 80 : Int(port)) else { return nil }
        return components.name
    }

    /// Canonicalizes an IPv6 literal via inet_pton/inet_ntop and preserves an optional zone
    /// suffix (`%en0`). Returns nil for anything inet_pton does not accept.
    private static func canonicalIPv6(_ name: String) -> String? {
        let pieces = name.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard let literal = pieces.first, !literal.isEmpty else { return nil }
        var storage = in6_addr()
        guard inet_pton(AF_INET6, String(literal), &storage) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &storage, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        let canonical = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard pieces.count == 2 else { return canonical }
        let zone = String(pieces[1])
        return zone.isEmpty ? canonical : canonical + "%" + zone
    }

    /// Parses a Host header authority. Only `host[:port]` or `[ipv6][:port]` are accepted;
    /// a trailing path (`127.0.0.1:47912/`), userinfo, query or fragment is rejected (R2-NET-07).
    private static func hostComponents(_ host: String) -> (name: String, port: Int)? {
        let value = host.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("[") {
            guard let end = value.firstIndex(of: "]") else { return nil }
            let rawName = String(value[value.index(after: value.startIndex)..<end])
            guard let name = canonicalIPv6(rawName) else { return nil }
            let suffix = String(value[value.index(after: end)...])
            let port: Int
            if suffix.isEmpty { port = 80 }
            else if suffix.hasPrefix(":"), let parsed = Int(suffix.dropFirst()), (1...65_535).contains(parsed) { port = parsed }
            else { return nil }
            return (name, port)
        }
        if value.filter({ $0 == ":" }).count > 1 {
            guard let name = canonicalIPv6(value) else { return nil }
            return (name, 80)
        }
        guard let parts = URLComponents(string: "http://" + value), let name = parts.host, !name.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty else { return nil }
        return (name.lowercased(), parts.port ?? 80)
    }

    /// Local host names (`<hostname>.local` and the bare hostname) accepted as Host aliases so a
    /// phone that opens the pair page via Bonjour can talk to the service. Foreign `.local` names
    /// remain rejected; pair URLs never generate `.local` (R2-NET-07).
    private static let localHostNames: Set<String> = {
        var names: Set<String> = []
        func add(_ raw: String) {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while value.hasSuffix(".") { value.removeLast() }
            guard !value.isEmpty, value != "localhost" else { return }
            names.insert(value)
            if value.hasSuffix(".local") {
                let short = String(value.dropLast(6))
                if !short.isEmpty { names.insert(short) }
            } else if !value.contains(".") {
                names.insert(value + ".local")
            }
        }
        add(ProcessInfo.processInfo.hostName)
        if let host = Host.current().name { add(host) }
        return names
    }()

    public static func isAllowedLANHost(_ host: String, port: UInt16) -> Bool {
        guard let components = hostComponents(host), components.port == (port == 80 ? 80 : Int(port)) else { return false }
        let name = components.name
        if name == "localhost" || name == "127.0.0.1" || name == "::1" { return true }
        if localHostNames.contains(name) { return true }
        return localIPv4Addresses().contains(name) || localIPv6Addresses().contains(name)
    }

    /// Builds a pair URL only when its Host header passes this machine's allow-list.
    public static func validatedPairURL(address: String, port: UInt16) -> URL? {
        let bare = normalizedHost(address) ?? address
        let header = bare.contains(":") ? "[\(bare)]:\(port)" : "\(bare):\(port)"
        guard isAllowedLANHost(header, port: port) else { return nil }
        return URL(string: "http://\(header)/pair")
    }

    fileprivate func validOrigin(_ origin: String?, host: String) -> Bool {
        if let secureEndpoint { return secureEndpoint.origin.accepts(host: host, origin: origin) }
        guard let origin, let parts = URLComponents(string: origin), let scheme = parts.scheme,
              ["http", "https"].contains(scheme), parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/", parts.query == nil, parts.fragment == nil,
              let originHost = parts.host else { return false }
        let originPort = parts.port ?? (scheme == "https" ? 443 : 80)
        guard let request = URLComponents(string: "http://" + host) else { return false }
        let requestPort = request.port ?? 80
        guard let requestHost = request.host else { return false }
        return originPort == requestPort && Self.normalizedHost(originHost) == Self.normalizedHost(requestHost)
    }

    private static func localIPv4Addresses() -> [String] {
        var rows: [(name: String, address: String)] = []
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let addresses else { return ["127.0.0.1"] }
        defer { freeifaddrs(addresses) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = addresses
        while let current = cursor {
            let interface = current.pointee
            cursor = interface.ifa_next
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  let namePointer = interface.ifa_name else { continue }
            let name = String(decoding: UnsafeRawBufferPointer(start: namePointer, count: strlen(namePointer)), as: UTF8.self)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = host.map { UInt8(bitPattern: $0) }.prefix { $0 != 0 }
                rows.append((name, String(decoding: value, as: UTF8.self)))
            }
        }
        func privateAddress(_ value: String) -> Bool {
            let parts = value.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4 else { return false }
            return parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
        }
        let sorted = rows.sorted {
            let leftEn = $0.name.hasPrefix("en"), rightEn = $1.name.hasPrefix("en")
            if leftEn != rightEn { return leftEn }
            let leftPrivate = privateAddress($0.address), rightPrivate = privateAddress($1.address)
            if leftPrivate != rightPrivate { return leftPrivate }
            return $0.name < $1.name
        }
        return ["127.0.0.1"] + sorted.map(\.address)
    }

    private static func localIPv6Addresses() -> [String] {
        var rows: [(name: String, address: String)] = []
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let addresses else { return [] }
        defer { freeifaddrs(addresses) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = addresses
        while let current = cursor {
            let interface = current.pointee
            cursor = interface.ifa_next
            guard let address = interface.ifa_addr, address.pointee.sa_family == UInt8(AF_INET6),
                  let namePointer = interface.ifa_name else { continue }
            let name = String(decoding: UnsafeRawBufferPointer(start: namePointer, count: strlen(namePointer)), as: UTF8.self)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            if getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let value = host.map { UInt8(bitPattern: $0) }.prefix { $0 != 0 }
                let address = String(decoding: value, as: UTF8.self).split(separator: "%").first.map(String.init) ?? ""
                if !address.hasPrefix("fe80:") { rows.append((name, address)) }
            }
        }
        return rows.sorted { $0.name.hasPrefix("en") && !$1.name.hasPrefix("en") }.map(\.address)
    }

    private func makeURL() -> URL? {
        if let secureEndpoint { return secureEndpoint.origin.pairURL }
        if let address = Self.localIPv4Addresses().first(where: { $0 != "127.0.0.1" }) {
            return Self.validatedPairURL(address: address, port: port)
        }
        guard let address = Self.localIPv6Addresses().first else { return nil }
        return Self.validatedPairURL(address: address, port: port)
    }

    fileprivate func jsonState(for device: CinemaRemoteDevice?) -> Data {
        if gameMode {
            let status: [String: Any] = ["route": "game", "gameMode": true, "inputAvailable": false,
                "online": isRunning, "playing": false, "streaming": false, "hasAudioTrack": false,
                "captureStatus": "游戏中 · 已暂停投屏", "gameSession": captureGeneration.uuidString,
                "canReturn": phoneChannelReady && requestGameReturn != nil]
            return (try? JSONSerialization.data(withJSONObject: status)) ?? Data("{}".utf8)
        }
        if let stateProvider {
            let raw = stateProvider()
            if let data = raw.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                var merged = object
                merged["aiAllowed"] = device.map { phoneAllowsAI($0) } == true
                merged["macMuted"] = macMuted
                merged["phoneMuted"] = device?.muted ?? false
                merged["online"] = isRunning
                merged["playing"] = playbackActive
                merged["streaming"] = streamingDesired
                merged["hasAudioTrack"] = screenCapture.snapshot.hasAudioTrack
                merged["captureStatus"] = captureStatus
                merged["windowVisible"] = window?.isVisible ?? false
                return (try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys])) ?? Data("{}".utf8)
            }
        }
        var object: [String: Any] = ["macMuted": macMuted, "phoneMuted": device?.muted ?? false,
                                     "online": isRunning, "playing": playbackActive,
                                     "streaming": streamingDesired,
                                     "hasAudioTrack": screenCapture.snapshot.hasAudioTrack,
                                     "inputAvailable": commandHandler != nil,
                                     "captureStatus": captureStatus, "windowVisible": window?.isVisible ?? false,
                                     "devices": devices.count]
        if let device { object["deviceID"] = device.id.uuidString; object["deviceName"] = device.name }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    @discardableResult
    fileprivate func handle(_ command: CinemaRemoteCommand, device: CinemaRemoteDevice, peer: RemotePeer) async -> Bool {
        // Removal/stop may have happened after this task was queued.
        guard !gameMode else { return false }
        guard isRunning, let current = devices.first(where: { $0.id == device.id && $0.enabled }) else { return false }
        var delivered = true
        switch command {
        case .setPhoneMuted(let muted):
            guard setDeviceMuted(muted, id: current.id) else { return false }
            delivered = await commandHandler?(command) ?? true
        case .setMacMuted(let muted):
            guard await setMacMuted(muted) else { return false }
            delivered = await commandHandler?(command) ?? true
        default:
            delivered = await commandHandler?(command) ?? true
        }
        await peer.sendState()
        return delivered
    }

    /// 命令限流档位：continuous=3600 次/分钟（pointer moved / scroll / cursorMove），否则 240 次/分钟。
    /// 1.3.6 起分类由 `CinemaRemoteCommand.isContinuous` 单点定义；HTTP 与 WS 命令路径都经这里。
    /// 内部可见仅为让契约测试直接断言同一函数（不新增公开 API、不改限流行为）。
    static func continuous(_ command: CinemaRemoteCommand) -> Bool {
        command.isContinuous
    }

    fileprivate func allowAction(_ deviceID: UUID, continuous: Bool = false) -> Bool {
        let now = Date()
        if continuous {
            var times = devicePointers[deviceID, default: []]
            times.removeAll { now.timeIntervalSince($0) >= 60 }
            guard times.count < 3_600 else { return false }
            times.append(now); devicePointers[deviceID] = times
        } else {
            var times = deviceActions[deviceID, default: []]
            times.removeAll { now.timeIntervalSince($0) >= 60 }
            guard times.count < 240 else { return false }
            times.append(now); deviceActions[deviceID] = times
        }
        return true
    }

    fileprivate func allowSnapshot(_ deviceID: UUID) -> Bool {
        // 1.3.7：滑动/点击后页面用 snapshotSoon 尽快刷新画面（约 140ms 后请求一次，最小间隔 250ms，
        // 8 次/秒），上限由 120 次/分钟提高到 480 次/分钟；抓图仍取缓存 JPEG，不额外抓屏/编码。
        let now = Date()
        var times = snapshotRequests[deviceID, default: []]
        times.removeAll { now.timeIntervalSince($0) >= 60 }
        guard times.count < 480 else { return false }
        times.append(now); snapshotRequests[deviceID] = times
        return true
    }

    /// Voice transcription loads a local model and is intentionally much rarer than remote
    /// commands. Bound it per device so a paired phone cannot queue unbounded model runs.
    fileprivate func allowVoiceAttempt(_ deviceID: UUID) -> Bool {
        let now = Date()
        var times = voiceRequests[deviceID, default: []]
        times.removeAll { now.timeIntervalSince($0) >= 60 }
        // Continuous voice sends one short local clip per utterance. 30/min keeps that usable
        // while still bounding local whisper runs (the transcriber itself is one-at-a-time).
        guard times.count < 30 else { return false }
        times.append(now); voiceRequests[deviceID] = times
        return true
    }

    /// Temporarily mute Mac while a paired phone is capturing voice. Browser echo cancellation
    /// cannot subtract sound from external Mac speakers, so the phone asks for this best-effort
    /// guard before opening its microphone. Restore only the unmuted state we changed; if the
    /// user had already muted (or a remote muted meanwhile), leave it alone.
    @discardableResult
    func setVoiceListening(_ active: Bool, device: UUID) async -> Bool {
        guard !gameMode else { return false }
        if active {
            voiceListeningDeadlines[device] = Date().addingTimeInterval(Self.voiceListeningLease)
            if macMuted || voiceListeningMutedByUs || voiceListeningMuteInFlight { return true }
            voiceListeningMuteInFlight = true
            let ok = await applyMacMuted(true)
            voiceListeningMuteInFlight = false
            guard ok else { return true }
            // Game mode or an all-phone stop may have arrived while the mute was in flight.
            // Nothing is left that could expire the lease, so complete the cleanup here.
            if gameMode || voiceListeningDeadlines.isEmpty {
                if macMuted { _ = await applyMacMuted(false) }
                return true
            }
            voiceListeningMutedByUs = true
            return true
        }
        voiceListeningDeadlines[device] = nil
        if voiceListeningDeadlines.isEmpty, !voiceListeningMuteInFlight, voiceListeningMutedByUs {
            voiceListeningMutedByUs = false
            if macMuted { _ = await applyMacMuted(false) }
        }
        return true
    }

    /// Called once per second by the capture loop. Expired listening leases auto-restore audio.
    /// `now` is injectable so the expiry rule can be tested without waiting 45 seconds.
    func expireVoiceListeningIfNeeded(now: Date = Date()) async {
        voiceListeningDeadlines = voiceListeningDeadlines.filter { $0.value > now }
        if voiceListeningDeadlines.isEmpty, !voiceListeningMuteInFlight, voiceListeningMutedByUs {
            voiceListeningMutedByUs = false
            if macMuted { _ = await applyMacMuted(false) }
        }
    }

    /// Drop every listening lease when the service stops or a game begins. A mute that is still
    /// in flight clears itself in `setVoiceListening` after the await; a completed lease restore
    /// runs asynchronously because both callers are synchronous.
    private func endVoiceListeningLease() {
        voiceListeningDeadlines.removeAll()
        guard voiceListeningMutedByUs else { return }
        voiceListeningMutedByUs = false
        if macMuted {
            Task { @MainActor [weak self] in _ = await self?.applyMacMuted(false) }
        }
    }

    /// Pure admission rule for the local voice endpoint. Game mode is checked first: while a
    /// game is active the phone must get an immediate refusal before rate limiting or any
    /// whisper work. The other gates mirror the `/ai` page + WS authorization checks.
    nonisolated static func voiceAdmission(gameMode: Bool, secure: Bool, allowsAI: Bool,
                                           aiAvailable: Bool, hasTranscriber: Bool) -> RemoteVoiceAdmission {
        if gameMode { return .gameMode }
        return secure && allowsAI && aiAvailable && hasTranscriber ? .allowed : .unauthorized
    }

    /// Instance form used by the HTTP route; tests use it to prove game-mode entry/exit.
    func voiceAdmission(for device: CinemaRemoteDevice) -> RemoteVoiceAdmission {
        // Microphone access exists only in a secure browser context. Do not treat the
        // explicitly-optional plaintext channel as secure here: a browser never exposes
        // getUserMedia on that origin, so accepting the upload would only mislead the page.
        Self.voiceAdmission(gameMode: gameMode, secure: isSecure, allowsAI: phoneAllowsAI(device),
                            aiAvailable: aiHub.handler != nil, hasTranscriber: voiceTranscriber != nil)
    }

    private func pruneLimits() {
        let now = Date()
        deviceActions = deviceActions.filter { $0.value.contains { now.timeIntervalSince($0) < 60 } }
        devicePointers = devicePointers.filter { $0.value.contains { now.timeIntervalSince($0) < 60 } }
        snapshotRequests = snapshotRequests.filter { $0.value.contains { now.timeIntervalSince($0) < 60 } }
        voiceRequests = voiceRequests.filter { $0.value.contains { now.timeIntervalSince($0) < 60 } }
        pairingAttempts = pairingAttempts.filter { $0.value.contains { now.timeIntervalSince($0) < 60 } }
        globalPairingAttempts.removeAll { now.timeIntervalSince($0) >= 60 }
    }

    // MARK: - Window snapshots

    private func startCaptureLoopIfNeeded() {
        guard isRunning, window != nil, captureTask == nil else { return }
        captureTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.pruneLimits()
                if let self { await self.expireVoiceListeningIfNeeded() }
                self?.refreshCaptureStatus()
                if let self, let expiry = self.nonceExpiresAt, expiry <= Date() {
                    self.nonceDigest = nil; self.nonceExpiresAt = nil; self.pairingCode = nil
                }
                if self?.captureRetryReady == true, self?.hasPhone == true { self?.startScreenCaptureIfNeeded() }
                if let self, self.isRunning { await self.broadcastState() }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }

    private var captureRetryReady: Bool {
        if screenCapture.state == .idle || screenCapture.state == .stopped { return true }
        guard screenCapture.state == .failed else { return false }
        return screenCapture.nextRetryAt.map { Date() >= $0 } ?? true
    }

    private func startScreenCaptureIfNeeded() {
        guard !gameMode, isRunning, window != nil, hasPhone, captureRetryReady else { return }
        let generation = captureGeneration
        screenCapture.setWantsStream(streamingDesired)
        screenCapture.setPlaybackActive(playbackActive)
        Task { @MainActor [weak self] in
            do {
                guard self?.captureGeneration == generation else { return }
                try await self?.screenCapture.start(
                    frameHandler: { [weak self] kind, data in
                        Task { @MainActor [weak self] in
                            guard self?.captureGeneration == generation else { return }
                            self?.ingestCaptureFrame(kind, data)
                        }
                    },
                    onStatus: { [weak self] text in
                        Task { @MainActor [weak self] in self?.captureStatus = "抓屏 · " + text }
                    },
                    onError: { [weak self] message in
                        Task { @MainActor [weak self] in self?.captureStatus = message }
                    },
                    onSnapshot: { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.refreshCaptureStatus()
                            Task { await self.broadcastState() }
                        }
                    })
            } catch {
                self?.captureStatus = error.localizedDescription
                if let denied = error as? RemoteScreenCaptureError, denied == .screenRecordingPermissionDenied {
                    self?.noteScreenRecordingNeeded()
                }
            }
        }
    }

    private var didRequestScreenRecordingGuide = false
    /// One prompt per launch. The capture loop ticks every second; opening Settings each tick
    /// would stack windows. Opening the phone card can call the handler again on its own.
    private func noteScreenRecordingNeeded() {
        guard !didRequestScreenRecordingGuide else { return }
        didRequestScreenRecordingGuide = true
        onScreenRecordingNeeded?()
    }

    private func refreshCaptureStatus() {
        guard !gameMode else { captureStatus = "游戏中 · 已暂停投屏"; return }
        guard isRunning else { captureStatus = "远程服务未运行"; return }
        guard window != nil else { captureStatus = "未配置影院窗口"; return }
        let snapshot = screenCapture.snapshot
        if let error = snapshot.lastErrorDescription { captureStatus = error; return }
        switch snapshot.state {
        case .running: captureStatus = snapshot.recordingActive ? "抓屏中 · 视频流" : "抓屏中 · 预览"
        case .starting: captureStatus = "抓屏启动中"
        case .stopping: captureStatus = "抓屏停止中"
        case .failed: captureStatus = "抓屏失败"
        default:
            if CGPreflightScreenCaptureAccess() { captureStatus = "抓屏待启动" }
            else {
                captureStatus = "需要屏幕录制权限；正在打开系统设置"
                noteScreenRecordingNeeded()
            }
        }
    }

    /// Latest JPEG from a running capture, else the optional live provider. The cache is only
    /// written while running and cleared on stop, so a restart never returns a previous
    /// generation's frame before a fresh one arrives (R2-NET-04).
    public func currentJPEG() async -> Data? {
        guard !gameMode else { return nil }
        if isRunning, let cachedJPEG { return cachedJPEG }
        let generation = captureGeneration
        let image = await snapshotHandler?()
        return generation == captureGeneration ? image : nil
    }

}

// MARK: - HTTP / WebSocket peer

@MainActor
private final class RemotePeer: @unchecked Sendable {
    let id = UUID()
    let connection: NWConnection
    weak var service: CinemaRemoteService?
    var deviceID: UUID?
    var buffer = Data()
    var webSocket = false
    var aiSocket = false
    var closed = false
    let remoteAddress: String
    private var output: [Data] = []
    private var outputBytes = 0
    private var sending = false
    private var closeAfterFlush = false
    private var requestTimeout: Task<Void, Never>?
    private var idleTimeout: Task<Void, Never>?
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var fragmentData = Data()
    private var fragmentOpcode: RemoteWebSocketOpcode?
    private var closingWebSocket = false

    init(connection: NWConnection, service: CinemaRemoteService) {
        self.connection = connection; self.service = service
        if case .hostPort(let host, _) = connection.endpoint { self.remoteAddress = host.debugDescription }
        else { self.remoteAddress = "unknown" }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor [weak self] in self?.close() } }
            if case .cancelled = state { Task { @MainActor [weak self] in guard let self else { return }; self.service?.remove(self) } }
        }
        connection.start(queue: .main)
        resetIdleTimeout()
        requestTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, !self.closed, !self.webSocket else { return }
            self.reject(408, "请求超时")
        }
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true; requestTimeout?.cancel(); requestTimeout = nil; idleTimeout?.cancel(); idleTimeout = nil
        for task in tasks.values { task.cancel() }; tasks.removeAll()
        service?.remove(self)
        connection.stateUpdateHandler = nil; connection.cancel()
    }

    private func resetIdleTimeout() {
        idleTimeout?.cancel()
        idleTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            guard let self, !self.closed else { return }
            if self.webSocket { self.beginClose(code: 1001) } else { self.reject(408, "连接空闲超时") }
        }
    }

    private func perform(_ work: @escaping @MainActor @Sendable () async -> Void) {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await work()
            guard let self else { return }
            self.tasks.removeValue(forKey: id)
        }
        tasks[id] = task
    }

    private func receive() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, eof, error in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                if error != nil { self.close(); return }
                if let data { self.buffer.append(data); self.resetIdleTimeout() }
                if self.webSocket { self.consumeWebSocket() } else { self.consumeHTTP() }
                if eof { self.close() } else if !self.closed { self.receive() }
            }
        }
    }

    private func consumeHTTP() {
        guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 16_384 { reject(400, "请求头过大") }; return
        }
        let headerLength = range.lowerBound - buffer.startIndex
        guard headerLength <= 16_384,
              let text = String(data: buffer[..<range.lowerBound], encoding: .utf8) else { reject(400, "无效请求头"); return }
        let lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ", omittingEmptySubsequences: false) ?? []
        guard requestLine.count == 3, ["GET", "POST"].contains(String(requestLine[0])),
              String(requestLine[2]) == "HTTP/1.1", String(requestLine[1]).hasPrefix("/") else { reject(400, "无效请求"); return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), !line[..<colon].isEmpty else { reject(400, "无效请求头"); return }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { reject(400, "重复请求头"); return }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil, headers["content-length"]?.allSatisfy(\.isNumber) != false else {
            reject(400, "不支持传输编码"); return
        }
        let rawPath = String(requestLine[1])
        let parts = URLComponents(string: rawPath)
        let path = parts?.path ?? rawPath
        let length = Int(headers["content-length"] ?? "0") ?? -1
        // The phone records at most 12 s of 16 kHz mono 16-bit PCM (~384 KiB). Keep the
        // 64 KiB limit for every other endpoint and only widen it for the authenticated voice
        // upload (the WAV validator independently caps it at 20 s and 1 MiB).
        let bodyLimit = path == "/api/ai/voice" ? 1_024_000 : 65_536
        guard (0...bodyLimit).contains(length) else { reject(413, "请求正文过大"); return }
        let total = range.upperBound - buffer.startIndex + length
        guard buffer.count >= total else { return }
        let body = Data(buffer[range.upperBound..<(range.upperBound + length)])
        buffer.removeFirst(total)
        // The request has arrived. Local transcription may take a few seconds; do not let the
        // 10-second header/request timer reject a correctly uploaded clip mid-transcription.
        requestTimeout?.cancel(); requestTimeout = nil
        dispatch(method: String(requestLine[0]), path: path, headers: headers, body: body)
    }

    private func dispatch(method: String, path: String, headers: [String: String], body: Data) {
        guard let service else { return }
        guard let host = headers["host"], service.allowedHost(host) else { reject(403, "Host 不允许"); return }
        let device = service.authenticate(headers["cookie"])
        if ["/pair", "/remote", "/"].contains(path) {
            guard method == "GET" else { reject(405, "方法不允许"); return }
            let showAI = device.map { service.phoneAllowsAI($0) } == true && service.aiHub.handler != nil
            respond(200, "text/html; charset=utf-8", Data(RemoteAIPage.remoteHTML(allowed: showAI).utf8)); return
        }
        if path == "/api/pair/redeem" {
            guard method == "POST" else { reject(405, "方法不允许"); return }
            guard service.validOrigin(headers["origin"], host: host) else { reject(403, "请求来源不允许"); return }
            do {
                let request = try JSONDecoder().decode(PairRequest.self, from: body)
                let result = try service.redeem(request.nonce, name: request.deviceName, source: remoteAddress)
                deviceID = result.device.id
                let response = try JSONSerialization.data(withJSONObject: ["ok": true, "deviceID": result.device.id.uuidString])
                let cookie = service.pairingCookie(result.token)
                respond(200, "application/json; charset=utf-8", response, extra: ["Set-Cookie": cookie])
            } catch CinemaRemoteError.rateLimited {
                // Per-source/global pairing limits and the 32-device cap are throttling, not a
                // malformed request (R2-NET-08).
                reject(429, "配对请求过于频繁或设备数量已达上限")
            } catch {
                reject(400, "配对失败或配对码已过期")
            }
            return
        }
        guard let device else { reject(401, "请先配对"); return }
        deviceID = device.id; service.touch(device.id)
        switch (method, path) {
        case ("GET", "/ai"):
            guard service.phoneAllowsAI(device), service.aiHub.handler != nil else { reject(403, "未授权 AI 对话"); return }
            respond(200, "text/html; charset=utf-8", Data(RemoteAIPage.html.utf8))
        case ("POST", "/api/ai/voice"):
            // Same pairing + AI grant + HTTPS + same-origin checks as the `/ai` page and WS.
            // Only the uploaded WAV reaches the local model; no transcript is logged here.
            // Game mode turns local voice off: refuse before rate limiting or any transcriber
            // work, so no whisper-cli process can be started while a game is active.
            switch service.voiceAdmission(for: device) {
            case .gameMode:
                reject(409, CinemaRemoteService.gameModeVoiceDisabledMessage); return
            case .unauthorized:
                reject(403, service.isSecure ? "未授权 AI 语音" : CinemaRemoteService.voiceHTTPSRequiredMessage); return
            case .allowed:
                break
            }
            guard let transcriber = service.voiceTranscriber else { reject(403, "未授权 AI 语音"); return }
            guard service.validOrigin(headers["origin"], host: host) else { reject(403, "请求来源不允许"); return }
            guard headers["content-type"]?.lowercased().hasPrefix("audio/wav") == true,
                  body.count > 44 else { reject(415, "需要 audio/wav 语音"); return }
            guard service.allowVoiceAttempt(device.id) else { reject(429, "语音请求过于频繁"); return }
            perform { [weak self] in
                // setGameMode(true) may run after dispatch queued this task but before it starts;
                // re-check so an already-uploaded clip cannot launch whisper during a game.
                guard !service.gameMode else {
                    self?.reject(409, CinemaRemoteService.gameModeVoiceDisabledMessage); return
                }
                do {
                    let text = try await transcriber.transcribe(wavData: body)
                    guard let self else { return }
                    guard !service.gameMode else {
                        self.reject(409, CinemaRemoteService.gameModeVoiceDisabledMessage); return
                    }
                    let payload = try JSONSerialization.data(withJSONObject: ["ok": true, "text": text])
                    self.respond(200, "application/json; charset=utf-8", payload)
                } catch let error as LocalVoiceError {
                    if service.gameMode {
                        self?.reject(409, CinemaRemoteService.gameModeVoiceDisabledMessage)
                    } else {
                        self?.reject(error == .busy ? 429 : 422, error.localizedDescription)
                    }
                } catch {
                    self?.reject(503, "本地语音转写失败")
                }
            }
        case ("POST", "/api/ai/listening"):
            // The phone asks Mac to temporarily mute while it captures so external playback is
            // not fed back into the microphone. Same auth/origin gates as the voice endpoint.
            switch service.voiceAdmission(for: device) {
            case .gameMode:
                reject(409, CinemaRemoteService.gameModeVoiceDisabledMessage); return
            case .unauthorized:
                reject(403, service.isSecure ? "未授权 AI 语音" : CinemaRemoteService.voiceHTTPSRequiredMessage); return
            case .allowed:
                break
            }
            guard service.validOrigin(headers["origin"], host: host),
                  body.count <= 256,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let active = object["active"] as? Bool else { reject(400, "语音监听状态无效"); return }
            perform { [weak self] in
                guard let self else { return }
                guard !service.gameMode else {
                    self.reject(409, CinemaRemoteService.gameModeVoiceDisabledMessage); return
                }
                _ = await service.setVoiceListening(active, device: device.id)
                let payload = try? JSONSerialization.data(withJSONObject: ["ok": true, "muted": service.macMuted])
                self.respond(200, "application/json; charset=utf-8", payload ?? Data("{}".utf8))
            }
        case ("GET", "/api/state"):
            respond(200, "application/json; charset=utf-8", service.jsonState(for: device), extra: ["Cache-Control": "no-store"])
        case ("POST", "/api/game/return"):
            guard service.phoneChannelReady, service.validOrigin(headers["origin"], host: host), body.count <= 128,
                  let session = try? JSONDecoder().decode(UUID.self, from: body) else { reject(403, "请求无效"); return }
            perform { [weak self] in
                let ok = await service.returnFromGame(generation: session, device: device.id)
                self?.respond(ok ? 200 : 409, "application/json; charset=utf-8", Self.ack(nil, ok: ok))
            }
        case ("POST", "/api/action"):
            guard service.validOrigin(headers["origin"], host: host) else { reject(403, "请求来源不允许"); return }
            do {
                let command = try JSONDecoder().decode(CinemaRemoteCommand.self, from: body).validated()
                let continuous = CinemaRemoteService.continuous(command)
                guard service.allowAction(device.id, continuous: continuous) else { reject(429, "操作过于频繁"); return }
                let requestID = Self.commandID(in: body)
                perform { [weak self] in
                    guard let self else { return }
                    let ok = await service.handle(command, device: device, peer: self)
                    self.respond(ok ? 200 : 409, "application/json; charset=utf-8", Self.ack(requestID, ok: ok))
                }
            } catch { reject(400, "遥控命令无效") }
        case ("GET", "/api/snapshot"):
            guard service.allowSnapshot(device.id) else { reject(429, "抓图请求过于频繁"); return }
            perform { [weak self] in
                guard let self else { return }
                if let jpeg = await service.currentJPEG() { self.respond(200, "image/jpeg", jpeg) }
                else { self.reject(503, "暂时无法抓图") }
            }
        case ("GET", "/remote/ws"), ("GET", "/api/ai/ws"):
            aiSocket = path == "/api/ai/ws"
            if aiSocket && !(service.phoneAllowsAI(device) && service.aiHub.handler != nil) {
                reject(403, "未授权 AI 对话"); return
            }
            guard headers["upgrade"]?.lowercased() == "websocket",
                  let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16,
                  headers["sec-websocket-version"] == "13",
                  service.validOrigin(headers["origin"], host: host) else { reject(403, "WebSocket 来源不允许"); return }
            let accept = RemoteWebSocketCodec.webSocketAccept(key: key)
            webSocket = true
            requestTimeout?.cancel(); requestTimeout = nil
            let response = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\nCache-Control: no-store\r\n\r\n".utf8)
            enqueue(response)
            if aiSocket {
                if !buffer.isEmpty { consumeWebSocket() }
                return
            }
            sendStateNow()
            service.notePhoneSocket(device.id)
            if let initSegment = service.initializationPayload() {
                enqueue(RemoteWebSocketCodec.serverFrame(payload: initSegment, opcode: .binary))
            }
            // Bytes after the HTTP headers may already contain the first client frame.
            if !buffer.isEmpty { consumeWebSocket() }
        default:
            reject(404, "路由不存在")
        }
    }

    private func consumeWebSocket() {
        guard !closingWebSocket else { return }
        do {
            while let frame = try RemoteWebSocketCodec.consume(from: &buffer) {
                switch frame.opcode {
                case .close:
                    enqueue(RemoteWebSocketCodec.serverFrame(payload: frame.payload, opcode: .close))
                    closingWebSocket = true; closeAfterFlush = true
                    if !sending { close() }
                    return
                case .ping: enqueue(RemoteWebSocketCodec.serverFrame(payload: frame.payload, opcode: .pong))
                case .pong: break
                case .text, .binary:
                    if frame.fin { handleFrame(frame.opcode, payload: frame.payload) }
                    else {
                        guard fragmentOpcode == nil else { throw CinemaRemoteError.invalidRequest }
                        fragmentOpcode = frame.opcode; fragmentData = frame.payload
                    }
                case .continuation:
                    guard let first = fragmentOpcode else { throw CinemaRemoteError.invalidRequest }
                    guard fragmentData.count + frame.payload.count <= 1_048_576 else { throw CinemaRemoteError.invalidRequest }
                    fragmentData.append(frame.payload)
                    if frame.fin {
                        let payload = fragmentData
                        fragmentOpcode = nil; fragmentData = Data()
                        handleFrame(first, payload: payload)
                    }
                }
            }
        } catch { rejectWS(code: 1008) }
    }

    private func handleFrame(_ opcode: RemoteWebSocketOpcode, payload: Data) {
        // Only text frames carry commands. Binary/other data frames are an unsupported data type
        // (1003), never a revoked pairing (4401): the phone page never sends them and must keep
        // its authorization. Only a missing/disabled device closes with 4401 (R2-NET-06).
        guard opcode == .text else { beginClose(code: 1003); return }
        guard let service, let deviceID,
              let device = service.devices.first(where: { $0.id == deviceID && $0.enabled }) else {
            beginClose(code: 4401); return
        }
        if aiSocket {
            guard service.isRunning, service.phoneAllowsAI(device) else { beginClose(code: 4403); return }
            do { try service.aiHub.receive(payload, from: device) }
            catch CinemaRemoteError.rateLimited { sendAI(Data(#"{"kind":"error","text":"请求频繁，请稍后重试"}"#.utf8)) }
            catch RemoteAIHubError.sessionFull { sendAI(Data(#"{"kind":"error","text":"会话记录已满；未重新执行。请在 Mac 重新授权 AI 或重启服务后重试。"}"#.utf8)) }
            catch RemoteAIHubError.resultExpired { sendAI(Data(#"{"kind":"error","text":"该请求的结果已超出保留窗口，未重新执行；请重新发送。"}"#.utf8)) }
            catch { sendAI(Data(#"{"kind":"error","text":"请求未授权、已过期或不存在"}"#.utf8)) }
            return
        }
        let requestID = Self.commandID(in: payload)
        let command: CinemaRemoteCommand
        do { command = try JSONDecoder().decode(CinemaRemoteCommand.self, from: payload).validated() }
        catch {
            enqueue(RemoteWebSocketCodec.serverFrame(payload: Self.ack(requestID, ok: false, message: "invalid_command"), opcode: .text))
            return
        }
        let continuous = CinemaRemoteService.continuous(command)
        guard service.allowAction(device.id, continuous: continuous) else {
            enqueue(RemoteWebSocketCodec.serverFrame(payload: Self.ack(requestID, ok: false, message: "rate_limited"), opcode: .text))
            return
        }
        perform { [weak self] in
            guard let self else { return }
            let ok = await service.handle(command, device: device, peer: self)
            if !continuous {
                self.enqueue(RemoteWebSocketCodec.serverFrame(payload: Self.ack(requestID, ok: ok), opcode: .text))
            }
        }
    }

    func sendState() async { sendStateNow() }

    private func sendStateNow() {
        guard !aiSocket else { return }
        guard webSocket, !closed, !closingWebSocket, let service, let deviceID,
              let device = service.devices.first(where: { $0.id == deviceID }) else { return }
        enqueue(RemoteWebSocketCodec.serverFrame(payload: service.jsonState(for: device), opcode: .text))
    }

    func sendFrame(_ frame: Data) {
        guard webSocket, !aiSocket, !closed, !closingWebSocket else { return }
        enqueue(frame)
    }

    func sendAI(_ payload: Data) {
        guard aiSocket, webSocket, !closed, !closingWebSocket else { return }
        enqueue(RemoteWebSocketCodec.serverFrame(payload: payload, opcode: .text))
    }

    private func rejectWS(code: UInt16 = 1008) {
        guard !closed else { return }
        enqueue(RemoteWebSocketCodec.serverFrame(payload: Data("{\"error\":\"invalid\"}".utf8), opcode: .text))
        beginClose(code: code)
    }

    func requestClose(code: UInt16) {
        if webSocket { beginClose(code: code) } else { close() }
    }

    private func beginClose(code: UInt16) {
        guard !closingWebSocket else { return }
        closingWebSocket = true
        let payload = Data([UInt8((code >> 8) & 0xff), UInt8(code & 0xff)])
        enqueue(RemoteWebSocketCodec.serverFrame(payload: payload, opcode: .close))
        closeAfterFlush = true
        if !sending { close() }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.close()
        }
    }

    private static func commandID(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["requestID"] as? String, id.count <= 64,
              id.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return id
    }

    private static func ack(_ id: String?, ok: Bool, message: String? = nil) -> Data {
        var object: [String: Any] = ["type": "ack", "ok": ok]
        if let id { object["requestID"] = id }
        if let message { object["message"] = message }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    private func enqueue(_ data: Data) {
        guard !closed else { return }
        guard outputBytes + data.count <= 8 * 1024 * 1024 else { close(); return }
        output.append(data); outputBytes += data.count
        guard !sending else { return }
        sending = true
        flush()
    }

    private func flush() {
        if output.isEmpty {
            sending = false
            if closeAfterFlush { close() }
            return
        }
        guard !closed else { sending = false; return }
        let data = output.removeFirst(); outputBytes -= data.count
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in self?.flush() }
        })
    }

    private func respond(_ status: Int, _ contentType: String, _ body: Data, extra: [String: String] = [:]) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        var header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\nCache-Control: no-store\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' blob: data:; connect-src 'self' ws: wss:; media-src blob:; object-src 'none'; base-uri 'none'; frame-ancestors 'none'\r\n"
        for (key, value) in extra where key.lowercased() != "cache-control" { header += "\(key): \(value)\r\n" }
        var data = Data(header.utf8); data.append(Data("\r\n".utf8)); data.append(body)
        enqueue(data)
        closeAfterFlush = true
        if !sending { close() }
    }

    private func reject(_ status: Int, _ message: String) {
        let body = (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": ["message": message]])) ?? Data()
        respond(status, "application/json; charset=utf-8", body)
    }
}

private struct PairRequest: Decodable {
    let nonce: String
    let deviceName: String
}
