// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaSystemVolume.swift · 责任: 影院 UI 音量的唯一权威（硬件 HAL 或播放器软件音量）
import ContractKit
import CoreKit
import Foundation
import M03Audio
import M07Player
import M13Shell
import M14Ops

/// 可写硬件音量的接线：M14 的只读能力查询 + journaled 用户手势写入。
/// 只有用户按键/按钮会走 `setPercent`/`step`；`read` 绝不写设备或 journal。
@MainActor struct CinemaHardwareVolumeLink {
    let read: @MainActor () -> CinemaDeviceLevel?
    let step: @MainActor (_ increase: Bool, _ pressedAt: ContinuousClock.Instant) async throws -> Int
    /// 绝对百分比写入（0…100）：档位 0…30 映射后的值，端点精确。
    let setPercent: @MainActor (_ percent: Int, _ pressedAt: ContinuousClock.Instant) async throws -> Int

    /// 正式接线：默认输出有可写硬件音量时由 M14 回读；没有时 read 返回 nil。
    static let m14 = CinemaHardwareVolumeLink(
        read: { CinemaDeviceVolume.currentLevel() },
        step: { increase, pressedAt in
            try await CinemaDeviceVolume.step(increase: increase, pressedAt: pressedAt)
        },
        setPercent: { percent, pressedAt in
            try await CinemaDeviceVolume.set(percent: percent, pressedAt: pressedAt)
        })
}

/// 播放器软件音量路径。`apply` 只在该设备已有活动会话时写 mpv；
/// 返回宿主能确认的回读（0…1），nil 表示没有活动会话（本次只持久化，下次播放生效）。
@MainActor struct CinemaPlayerVolumeLink {
    let apply: @MainActor (_ level: Double, _ deviceID: String) async throws -> Double?
    let readback: @MainActor (_ deviceID: String) async -> Double?

    static let none = CinemaPlayerVolumeLink(apply: { _, _ in nil }, readback: { _ in nil })

    static func live(player: @escaping @MainActor () -> PlayerService?) -> CinemaPlayerVolumeLink {
        CinemaPlayerVolumeLink(apply: { level, deviceID in
            guard let player = player() else { return nil }
            // 没有该设备的活动会话时 applyCinemaSettings 是空操作；先只读确认，避免把“未播放”当成“已应用”。
            guard await Self.readback(player, deviceID) != nil else { return nil }
            try await player.applyCinemaSettings(deviceID: deviceID, volume: level, delayMs: nil)
            return await Self.readback(player, deviceID)
        }, readback: { deviceID in
            guard let player = player() else { return nil }
            return await Self.readback(player, deviceID)
        })
    }

    private static func readback(_ player: PlayerService, _ deviceID: String) async -> Double? {
        guard let raw = await player.audioReadback(forDevice: deviceID)["volume"],
              let value = Double(raw), value.isFinite else { return nil }
        return min(1, max(0, value / 100))
    }
}

/// 影院 UI 音量的单一语义：
/// - 当前默认输出有可写硬件音量（内置扬声器/耳机等）：硬件 HAL 是权威，保留 M14 journal、回读与
///   设备变化校验；mpv 软件音量保持 100%，仅目标为 0% 时置 0 作为强制静音保证（避免双重衰减）。
/// - 没有可写硬件音量（HDMI/DisplayPort/投影仪/部分蓝牙）：播放器软件音量（mpv）是权威，
///   0% 真静音、100% 满音量；播放中立即生效，未播放时持久化并在下次播放/切换输出时应用。
/// 用户选择的百分比按输出设备记在 `m03.audio.uiVolumeByDevice`（不影响 `m07.player.volumeByDevice`）。
@MainActor final class CinemaVolumeBinding: CinemaSoftwareVolumeProviding {
    static let memoryKey = "m03.audio.uiVolumeByDevice"
    /// 1004 及更早版本的按设备播放器音量；只读兜底，保持升级后第一次播放的音量不跳变。
    private static let legacyMemoryKey = "m07.player.volumeByDevice"

    private let source: any MTAudioOutputSource
    private let hardware: CinemaHardwareVolumeLink
    private let player: CinemaPlayerVolumeLink
    private let store: (any ConfigClient)?
    private let legacyStore: (any ConfigClient)?
    /// 最近一次对外的 UI 百分比：软件设备无记录时用它承接当前听感，避免切换输出后突然满音量。
    private var lastPercent: Int?
    private var pendingWrite: Task<Void, Never>?

    init(source: any MTAudioOutputSource = CoreAudioOutputSource(),
         hardware: CinemaHardwareVolumeLink = .m14,
         player: CinemaPlayerVolumeLink = .none,
         store: (any ConfigClient)? = nil,
         legacyStore: (any ConfigClient)? = nil) {
        self.source = source
        self.hardware = hardware
        self.player = player
        self.store = store
        self.legacyStore = legacyStore
    }

    /// 生产装配：M03 只读设备快照 + M14 硬件音量 + 当前影院播放器 + M03 配置键空间。
    static func make(player: @escaping @MainActor () -> PlayerService?) -> CinemaVolumeBinding {
        CinemaVolumeBinding(source: CoreAudioOutputSource(), hardware: .m14,
                            player: .live(player: player),
                            store: try? ConfigStore.cinemaClient(.audio),
                            legacyStore: try? ConfigStore.cinemaClient(.player))
    }

    // MARK: - 对外读回

    /// 当前 UI 音量的实际回读：硬件可写时是 HAL 值，否则是播放器软件音量（未播放时是记住的百分比）。
    func read() async -> T18VolumeReading {
        if let level = hardwareLevel() {
            lastPercent = level.percent
            await reconcileSoftwareGuard(percent: level.percent, deviceID: level.uid)
            return .init(percent: level.percent, kind: .systemHardware)
        }
        let uid = currentOutputID()
        let percent = await softwarePercent(deviceID: uid)
        lastPercent = percent
        return .init(percent: percent, kind: .playerSoftware)
    }

    // MARK: - 用户一次 ±1 档手势（0…30 档 ↔ 0…100%）

    func step(increase: Bool, pressedAt: ContinuousClock.Instant = .now) async throws -> T18VolumeReading {
        if let level = hardwareLevel() {
            do {
                // 写绝对目标而不是固定 5%：0 档=0%、15 档=50%、30 档=100%；
                // 已在端点时把外部改动留下的 1%/99% 吸附回 0%/100%。
                let target = MTVolumeScale.steppedPercent(fromPercent: level.percent, increase: increase)
                let percent = CinemaUIVolumePolicy.clampPercent(
                    try await hardware.setPercent(target, pressedAt))
                lastPercent = percent
                remember(percent, deviceID: level.uid)
                await reconcileSoftwareGuard(percent: percent, deviceID: level.uid)
                return .init(percent: percent, kind: .systemHardware)
            } catch CinemaVolumeError.unsupported {
                // 设备能力查询与写入之间发生竞态（设备/驱动拒绝硬件音量）：本次改走软件音量，
                // 绝不让“当前设备不支持硬件音量”变成一次失败按键。
            }
        }
        let uid = currentOutputID()
        let current = await softwarePercent(deviceID: uid)
        let target = MTVolumeScale.steppedPercent(fromPercent: current, increase: increase)
        var percent = target
        if let uid {
            if let applied = try await player.apply(CinemaUIVolumePolicy.level(fromPercent: target), uid),
               let confirmed = CinemaUIVolumePolicy.percent(fromLevel: applied) {
                percent = confirmed
            }
            lastPercent = percent
            remember(percent, deviceID: uid)
        } else {
            lastPercent = percent
        }
        return .init(percent: percent, kind: .playerSoftware)
    }

    // MARK: - 宿主软件音量策略（M07 在开始播放/输出变化时调用）

    func softwareVolume(forDevice deviceID: String?, supportsHardwareVolume: Bool) async -> Double? {
        if let level = hardwareLevel(), deviceID == nil || level.uid == deviceID {
            lastPercent = level.percent
            return CinemaUIVolumePolicy.softwareLevel(hardwarePercent: level.percent)
        }
        if let deviceID, let remembered = rememberedPercent(deviceID) {
            return CinemaUIVolumePolicy.level(fromPercent: remembered)
        }
        if let lastPercent { return CinemaUIVolumePolicy.level(fromPercent: lastPercent) }
        return nil
    }

    // MARK: - 设备能力与回读

    /// 只有“M14 能读到可写音量”且 UID 与当前默认输出一致时才是硬件模式；
    /// 能力查询一旦不一致就回退软件音量（不抛错、不猜测）。
    private func hardwareLevel() -> CinemaDeviceLevel? {
        guard let level = hardware.read() else { return nil }
        guard let snapshot = try? source.snapshot() else { return level }
        guard snapshot.defaultDeviceId == level.uid else { return nil }
        return level
    }

    private func currentOutputID() -> String? {
        (try? source.snapshot())?.defaultDeviceId
    }

    /// 软件模式下的当前百分比：播放中优先 libmpv 回读，其次该设备记住的百分比，最后沿用最近一次 UI 音量。
    private func softwarePercent(deviceID: String?) async -> Int {
        if let deviceID, let live = await player.readback(deviceID),
           let percent = CinemaUIVolumePolicy.percent(fromLevel: live) {
            return percent
        }
        if let deviceID, let remembered = rememberedPercent(deviceID) { return remembered }
        return lastPercent ?? 100
    }

    /// 硬件模式防双重衰减：mpv 保持 100%，0% 时置 0 保证真静音。只在有活动会话且值不一致时写。
    private func reconcileSoftwareGuard(percent: Int, deviceID: String) async {
        let desired = CinemaUIVolumePolicy.softwareLevel(hardwarePercent: percent)
        guard let live = await player.readback(deviceID), abs(live - desired) > 0.005 else { return }
        do { _ = try await player.apply(desired, deviceID) }
        catch { MTLog.warn("audio.uiVolume.guard_failed", ["reason": error.localizedDescription]) }
    }

    // MARK: - 按设备记忆

    private func rememberedPercent(_ deviceID: String) -> Int? {
        if let store {
            let levels = store.value(Self.memoryKey, default: [String: Double]())
            if let level = levels[deviceID], level.isFinite, (0...1).contains(level) {
                return Int((level * 100).rounded())
            }
        }
        // 升级自 1004：旧的按设备播放器音量只读兜底，不写回旧键。
        if let legacyStore {
            let levels = legacyStore.value(Self.legacyMemoryKey, default: [String: Double]())
            if let level = levels[deviceID], level.isFinite, (0...1).contains(level) {
                return Int((level * 100).rounded())
            }
        }
        return nil
    }

    private func remember(_ percent: Int, deviceID: String) {
        guard let store, !deviceID.isEmpty else { return }
        let level = CinemaUIVolumePolicy.level(fromPercent: percent)
        let previous = pendingWrite
        pendingWrite = Task { [store] in
            _ = await previous?.value
            var values = store.value(Self.memoryKey, default: [String: Double]())
            guard values[deviceID] != level else { return }
            values[deviceID] = level
            do { try await store.set(Self.memoryKey, values) }
            catch { MTLog.warn("audio.uiVolume.save_failed", ["reason": error.localizedDescription]) }
        }
    }
}
