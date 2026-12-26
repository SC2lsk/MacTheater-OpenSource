// SPDX-License-Identifier: GPL-3.0-or-later

import CoreKit
import Foundation

public actor AudioRouter: MTAudioRouting {
    private static let deviceKey = "m03.audio.deviceId"
    private static let latencyKey = "m03.audio.latencyMs"
    private static let channelKey = "m03.audio.channelMode"
    private static let deviceChannelKey = "m03.audio.channelModeByDevice"

    private let source: any MTAudioOutputSource
    private let config: any ConfigClient
    private let writer: (any MTAudioDefaultDeviceApplying)?
    private var outputs: MTAudioOutputSnapshot
    private var observers: [UUID: AsyncStream<MTAudioState>.Continuation] = [:]
    private var monitor: Task<Void, Never>?
    private var configMonitor: Task<Void, Never>?
    private var applying = false
    // HAL can announce a default change before it announces removal from the device list.
    private var departedBluetooth: (id: String, at: ContinuousClock.Instant)?
    private var needsFallback = false
    private var lastFailedFallback: MTAudioOutputSnapshot?
    private var inputCodec: String?
    private var inputProfile: String?
    private var playbackFormat: MTAudioPlaybackFormat?

    private init(source: any MTAudioOutputSource, config: any ConfigClient,
                 writer: (any MTAudioDefaultDeviceApplying)?, outputs: MTAudioOutputSnapshot) {
        self.source = source
        self.config = config
        self.writer = writer
        self.outputs = outputs
    }

    /// Attach notifications before taking the first snapshot. With no writer, routing is read-only.
    public static func start(source: any MTAudioOutputSource = CoreAudioOutputSource(),
                             config: any ConfigClient,
                             writer: (any MTAudioDefaultDeviceApplying)? = nil) async throws -> AudioRouter {
        let changes = try source.changes()
        let router = AudioRouter(source: source, config: config, writer: writer, outputs: try source.snapshot())
        await router.monitor(changes, config.observe("m03.audio."))
        return router
    }

    private func monitor(_ changes: AsyncStream<Void>, _ settings: AsyncStream<ConfigChange>) {
        monitor = Task { [weak self] in
            for await _ in changes { await self?.handleOutputChange() }
        }
        configMonitor = Task { [weak self] in
            for await change in settings where change.key == Self.latencyKey || change.key == Self.channelKey
                || change.key == Self.deviceChannelKey {
                await self?.publish()
            }
        }
    }

    deinit {
        monitor?.cancel()
        configMonitor?.cancel()
        for observer in observers.values { observer.finish() }
    }

    private var current: MTAudioDevice? { outputs.devices.first { $0.id == outputs.defaultDeviceId } }

    public func state() -> MTAudioState {
        let device = current
        let latency = config.value(Self.latencyKey, default: [String: Int]())
        let defaultMode = config.value(Self.channelKey, default: MTAudioChannelMode.auto)
        let modes = config.value(Self.deviceChannelKey, default: [String: MTAudioChannelMode]())
        let mode = device.flatMap { modes[$0.id] } ?? defaultMode
        let degraded: String? = switch (inputCodec, inputProfile) {
        case ("truehd", _), ("truehd_atmos", _): "TrueHD → LPCM"
        case ("dts", "dts-hd ma"), ("dts", "dts-hd master audio"), ("dts", "dts-hd ma + dts:x"),
             ("dts-hd ma", _), ("dts_hd_ma", _), ("dts-hd-ma", _), ("dts_ma", _): "DTS-HD MA → LPCM"
        default: nil
        }
        return MTAudioState(current: device, devices: outputs.devices,
                            latencyCompensationMs: Self.clamp(device.flatMap { latency[$0.id] } ?? 0),
                            degraded: playbackFormat?.encoding.lowercased().hasPrefix("pcm") == true
                                || playbackFormat?.encoding.lowercased() == "lpcm" ? degraded : nil,
                            pcmPolicy: device?.kind == "bluetooth" || mode == .stereo
                                || device?.supportsMultiChannel == false ? .stereo : .automatic,
                            playbackFormat: playbackFormat)
    }

    public func select(_ deviceId: String) async throws {
        try await select(deviceId, remember: true)
    }

    /// Call once after the independently authorized M14 startup/resume path, not from the probe.
    /// A temporarily absent saved output must not erase the preference or override the live default.
    public func restorePreferredOutput() async throws {
        let preferred = config.value(Self.deviceKey, default: "")
        guard !preferred.isEmpty else { return }
        try refresh()
        guard outputs.devices.contains(where: { $0.id == preferred }) else { return }
        try await select(preferred, remember: false)
    }

    private func select(_ id: String, remember: Bool) async throws {
        guard !applying else { throw MTAudioRoutingError.busy }
        try refresh()
        guard outputs.devices.contains(where: { $0.id == id }) else { throw MTAudioRoutingError.unavailableDevice(id) }
        applying = true
        do {
            try await applyIfNeeded(id)
            needsFallback = false
            departedBluetooth = nil
            if remember { try await config.set(Self.deviceKey, id) }
        } catch {
            applying = false
            await recoverBluetoothOutput()
            throw error
        }
        applying = false
        await recoverBluetoothOutput()
    }

    private func applyIfNeeded(_ id: String) async throws {
        guard current?.id != id else { return }
        guard let writer else { throw MTAudioRoutingError.writeUnavailable }
        try await writer.applyDefaultOutput(deviceId: id)
        try refresh()
        guard current?.id == id else { throw MTAudioRoutingError.readbackMismatch(id) }
    }

    public func setLatencyCompensation(ms: Int) async {
        do { try await saveLatencyCompensation(ms: ms) }
        catch { MTLog.warn("audio.latency.save_failed", ["reason": error.localizedDescription]) }
    }

    private var preferenceWrites: [String: (id: UUID, task: Task<Void, Error>)] = [:]

    /// Throwing variant for UI consumers that need a visible error on config write failure.
    public func saveLatencyCompensation(ms: Int) async throws {
        guard let id = current?.id else { throw MTAudioRoutingError.noCurrentDevice }
        try await saveDevicePreference(Self.latencyKey, deviceID: id, value: Self.clamp(ms))
    }

    public func saveLatencyCompensation(ms: Int, expectedDevice: String) async throws {
        try refresh()
        guard current?.id == expectedDevice else { throw MTAudioRoutingError.noCurrentDevice }
        try await saveDevicePreference(Self.latencyKey, deviceID: expectedDevice, value: Self.clamp(ms))
    }

    public func setChannelMode(_ mode: MTAudioChannelMode) async throws {
        guard let id = current?.id else { throw MTAudioRoutingError.noCurrentDevice }
        try await saveDevicePreference(Self.deviceChannelKey, deviceID: id, value: mode)
    }

    private func saveDevicePreference<Value: Codable & Sendable>(_ key: String, deviceID: String, value: Value) async throws {
        let previous = preferenceWrites[key]?.task
        let token = UUID()
        let write = Task { [config] in
            _ = try? await previous?.value
            var values = config.value(key, default: [String: Value]())
            values[deviceID] = value
            try await config.set(key, values)
        }
        preferenceWrites[key] = (token, write)
        defer {
            if preferenceWrites[key]?.id == token { preferenceWrites[key] = nil }
        }
        try await write.value
        publish()
    }

    /// Report the selected source codec (not the decoded PCM codec), and the actual AO parameters
    /// when known. Pass nil on stop/track reset. Stale AO data for a departed device is discarded.
    public func reportPlayback(inputCodec: String?, profile: String? = nil, format: MTAudioPlaybackFormat?, deviceId: String?) {
        self.inputCodec = inputCodec?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        inputProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        playbackFormat = inputCodec != nil && current != nil && current?.id == deviceId ? format : nil
        publish()
    }

    public nonisolated func updates() -> AsyncStream<MTAudioState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<MTAudioState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Wait for registration in a single task before honoring cancellation, so it cannot leak.
        let registration = Task { [weak self] in await self?.subscribe(id, continuation) }
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in await registration.value; await self?.unsubscribe(id) }
        }
        return stream
    }

    private func subscribe(_ id: UUID, _ continuation: AsyncStream<MTAudioState>.Continuation) {
        if case .terminated = continuation.yield(state()) { return }
        observers[id] = continuation
    }

    private func unsubscribe(_ id: UUID) { observers.removeValue(forKey: id) }

    private var lastPublished: MTAudioState?
    private func publish() {
        let next = state()
        guard next != lastPublished else { return }
        lastPublished = next
        for observer in observers.values { observer.yield(next) }
    }

    private static func clamp(_ ms: Int) -> Int { min(500, max(-500, ms)) }

    private func refresh() throws {
        let next = try source.snapshot()
        let old = current
        let now = ContinuousClock.now
        outputs = next
        if old?.id != current?.id {
            playbackFormat = nil
            if let old, old.kind == "bluetooth" { departedBluetooth = (old.id, now) }
        }
        if current?.kind == "bluetooth" {
            departedBluetooth = nil
            needsFallback = false
        } else if let departed = departedBluetooth {
            if departed.at.duration(to: now) >= .seconds(3) { departedBluetooth = nil }
            else if !next.devices.contains(where: { $0.id == departed.id }) {
                departedBluetooth = nil
                needsFallback = true
            }
        }
        if next != lastFailedFallback { lastFailedFallback = nil }
        publish()
    }

    private func handleOutputChange() async {
        do { try refresh() }
        catch {
            MTLog.warn("audio.outputs.refresh_failed", ["reason": error.localizedDescription])
            return
        }
        await recoverBluetoothOutput()
    }

    private func recoverBluetoothOutput() async {
        guard needsFallback, !applying else { return }
        let target = outputs.devices.first { $0.kind == "hdmi" }
            ?? outputs.devices.first { $0.kind == "builtin" }
        guard let target else { return }
        if current?.id == target.id { needsFallback = false; return }
        guard writer != nil, outputs != lastFailedFallback else { return }
        applying = true
        do {
            try await applyIfNeeded(target.id)
            needsFallback = false
        } catch {
            lastFailedFallback = outputs
            MTLog.warn("audio.output.fallback_failed", ["reason": error.localizedDescription])
        }
        applying = false
    }
}
