// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 仅包含应用内混音策略，绝不持有 HAL 写者。
import ContractKit
import Foundation

public struct CinemaMixPolicy: Sendable, Equatable {
    public let deviceID: String?
    public let stereo: Bool
    public let delayMs: Int
    public let rememberedVolume: Double?

    public init(deviceID: String?, stereo: Bool, delayMs: Int, rememberedVolume: Double?) {
        self.deviceID = deviceID
        self.stereo = deviceID == nil || stereo
        self.delayMs = min(500, max(-500, delayMs))
        self.rememberedVolume = rememberedVolume.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
    }
}

public protocol CinemaMixProviding: Sendable {
    /// First element is the initial policy; subsequent values reflect observed HAL/config changes.
    func policies() async throws -> AsyncStream<CinemaMixPolicy>
    func remember(volume: Double, deviceID: String) async throws
}

/// 宿主（影院 UI）注入的软件音量策略：只回答“mpv 软件音量应为多少”，绝不写 HAL。
/// 硬件可写音量的设备由宿主的 journal 路径负责，这里让播放器保持满音量，避免双重衰减。
public protocol CinemaSoftwareVolumeProviding: Sendable {
    /// - Parameters:
    ///   - deviceID: 当前输出设备的稳定 CoreAudio UID；nil 表示宿主也没有可确认的默认输出。
    ///   - supportsHardwareVolume: M03 观察到的硬件音量能力（仅供参考，宿主可自行复核）。
    /// - Returns: 0…1；nil 表示不干预，播放器沿用自身当前音量。
    func softwareVolume(forDevice deviceID: String?, supportsHardwareVolume: Bool) async -> Double?
}

/// 影院 UI 音量与播放器软件音量的组合规则。纯值计算，不读配置、不写设备。
public enum CinemaUIVolumePolicy {
    /// 音量键的档位定义（0…30 ↔ 0…100%）统一来自 `MTVolumeScale`。
    public static let maxLevel = MTVolumeScale.maxLevel
    /// 一次音量键 = 移动一个档位；目标百分比由 `MTVolumeScale` 统一换算。
    public static func steppedPercent(fromPercent percent: Int, increase: Bool) -> Int {
        MTVolumeScale.steppedPercent(fromPercent: percent, increase: increase)
    }
    public static func clampPercent(_ percent: Int) -> Int { MTVolumeScale.clampPercent(percent) }
    /// 硬件音量权威的设备上，mpv 保持 100%；仅目标为 0% 时置 0，作为强制静音保证。
    public static func softwareLevel(hardwarePercent percent: Int) -> Double {
        clampPercent(percent) == 0 ? 0 : 1
    }
    /// 0…1 → 0…100 百分比；非有限或越界返回 nil。
    public static func percent(fromLevel level: Double) -> Int? {
        guard level.isFinite, (0...1).contains(level) else { return nil }
        return Int((level * 100).rounded())
    }
    /// 0…100 百分比 → 0…1 软件音量，越界先夹紧。
    public static func level(fromPercent percent: Int) -> Double {
        Double(clampPercent(percent)) / 100
    }
}
