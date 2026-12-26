// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaAppAudio.swift · 责任: 影院音频组合，不持有默认设备/硬件音量写者
import CoreKit
import Foundation
import M03Audio
import M07Player
import M13Shell
import M14Ops

@MainActor enum CinemaAppAudio {
    private static weak var current: PlayerService?
    /// 宿主注入的 UI 音量绑定（`CinemaSystemVolume.swift`）：新会话/输出切换时决定 mpv 软件音量。
    /// nil 时保留 M07 原有的“按设备记忆 m07.player.volumeByDevice”语义（隔离测试与旧接线）。
    static var softwareVolumeProvider: (any CinemaSoftwareVolumeProviding)?
    /// 当前影院播放器；UI 音量绑定用它把软件音量立即写进正在播放的会话。
    static var currentPlayer: PlayerService? { current }
    static func make(nasClient: MTServiceClient) throws -> CinemaPlayback {
        let cinema = try CinemaPlayback(nasClient: nasClient,
                                        audio: CinemaAudioBridge(softwareVolume: softwareVolumeProvider))
        current = cinema.player
        return cinema
    }

    static func settingsBackend(source: any MTAudioOutputSource = CoreAudioOutputSource(),
                                player: @escaping @MainActor () -> PlayerService? = { current }) -> T18AudioBackend {
        let select: ((String, String) async throws -> T18AudioSnapshot)?
        if let hal = source as? CoreAudioOutputSource {
            select = { original, target in
                try await CinemaOutputSwitch.performSelection(from: original, to: target,
                    current: { try hal.snapshot().defaultDeviceId }, resolve: { try hal.liveObjectID(for:$0) })
                let confirmed = try await settings(source: source, player: player())
                guard confirmed.uid == target else { throw CinemaOutputSwitchError.mismatch }
                return confirmed
            }
        } else { select = nil }
        return T18AudioBackend(read: { try await settings(source: source, player: player()) }, select: select, change: { uid, change in
            let before = try await settings(source: source, player: player())
            guard before.uid == uid else { throw MTAudioRoutingError.noCurrentDevice }
            switch change {
            case .volume(let delta):
                guard delta.isFinite else { throw MTAudioRoutingError.noCurrentDevice }
                let level = min(1, max(0, (before.liveVolume ?? before.volume) + delta))
                try await CinemaVolumeMemory.shared.save(level, for: uid)
                try await player()?.applyCinemaSettings(deviceID: uid, volume: level, delayMs: nil)
            case .delay(let delta):
                let ms = min(500, max(-500, before.delayMs + min(1000,max(-1000,delta))))
                let router = try await AudioRouter.start(source: source, config: ConfigStore.cinemaClient(.audio), writer: nil)
                try await router.saveLatencyCompensation(ms: ms, expectedDevice: uid)
                try await player()?.applyCinemaSettings(deviceID: uid, volume: nil, delayMs: ms)
            }
            return try await settings(source: source, player: player())
        })
    }

    private static func settings(source: any MTAudioOutputSource, player: PlayerService?) async throws -> T18AudioSnapshot {
        let router = try await AudioRouter.start(source: source, config: ConfigStore.cinemaClient(.audio), writer: nil)
        let state = await router.state(), device = state.current
        let levels = try ConfigStore.cinemaClient(.player).value(CinemaVolumeMemory.key, default: [String: Double]())
        let r = await player?.audioReadback(forDevice: device?.id) ?? [:]
        let volume = r["volume"].flatMap(Double.init).flatMap { $0.isFinite && (0...100).contains($0) ? $0 / 100 : nil }
        let delay = r["audio-delay"].flatMap(Double.init).flatMap { $0.isFinite && (-0.5...0.5).contains($0) ? Int(($0 * 1000).rounded()) : nil }
        let saved = device.flatMap { levels[$0.id] }.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
        let pcm = r["audio-out-params/format"].map { "\($0) / \(r["audio-out-params/samplerate"] ?? "—") Hz / \(r["audio-out-params/channel-count"] ?? "—") ch" }
        return .init(uid: device?.id, output: device?.name, devices: state.devices.map(\.name), sampleRate: device?.sampleRate,
                     channels: device?.channels, volume: saved ?? volume ?? 1, delayMs: state.latencyCompensationMs,
                     liveVolume: volume, liveDelayMs: delay, pcm: pcm, outputs: state.devices.map { .init(uid:$0.id,name:$0.name) })
    }
}

/// Delay/channel policy is M03's. Software volume belongs to M07. A new observation
/// starts at open, not when displaying a directory; stop/detach releases it.
struct CinemaAudioBridge: CinemaMixProviding {
    let source: any MTAudioOutputSource
    /// 宿主音量绑定；nil 时沿用 M07 自己的按设备记忆（`m07.player.volumeByDevice`）。
    let softwareVolume: (any CinemaSoftwareVolumeProviding)?
    init(source: any MTAudioOutputSource = CoreAudioOutputSource(),
         softwareVolume: (any CinemaSoftwareVolumeProviding)? = nil) {
        self.source = source
        self.softwareVolume = softwareVolume
    }

    func policies() async throws -> AsyncStream<CinemaMixPolicy> {
        let audio = try ConfigStore.cinemaClient(.audio)
        let player = try ConfigStore.cinemaClient(.player)
        let router = try await AudioRouter.start(source: source, config: audio, writer: nil)
        let (stream, sink) = AsyncStream<CinemaMixPolicy>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            defer { sink.finish() }
            for await state in router.updates() {
                guard !Task.isCancelled else { break }
                let id = state.current?.id
                let remembered: Double?
                if let softwareVolume {
                    // 硬件可写音量由宿主负责；软件设备取该设备记住的百分比，未记录则沿用最近一次 UI 音量。
                    remembered = await softwareVolume.softwareVolume(
                        forDevice: id, supportsHardwareVolume: state.current?.supportsHardwareVolume == true)
                } else {
                    let levels = player.value(CinemaVolumeMemory.key, default: [String: Double]())
                    remembered = id.flatMap { levels[$0] }
                }
                let policy = CinemaMixPolicy(deviceID: id, stereo: state.pcmPolicy == .stereo,
                                             delayMs: state.latencyCompensationMs, rememberedVolume: remembered)
                if case .terminated = sink.yield(policy) { break }
            }
            withExtendedLifetime(router) {}
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }

    func remember(volume: Double, deviceID: String) async throws {
        try await CinemaVolumeMemory.shared.save(volume, for: deviceID)
    }
}

private actor CinemaVolumeMemory {
    static let shared = CinemaVolumeMemory()
    static let key = "m07.player.volumeByDevice"
    private var pending: (UUID, Task<Void, Error>)?

    func save(_ level: Double, for deviceID: String) async throws {
        guard level.isFinite, (0...1).contains(level), !deviceID.isEmpty else { return }
        let previous = pending?.1, token = UUID()
        let write = Task {
            _ = try? await previous?.value
            let store = try ConfigStore.cinemaClient(.player)
            var values = store.value(Self.key, default: [String: Double]())
            values[deviceID] = level
            try await store.set(Self.key, values)
        }
        pending = (token, write)
        defer { if pending?.0 == token { pending = nil } }
        try await write.value
    }
}
