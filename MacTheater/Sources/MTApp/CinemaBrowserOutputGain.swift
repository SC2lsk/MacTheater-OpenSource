// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaBrowserOutputGain.swift · 责任: 浏览器网页音频跟随影院音量
import M07Player
import M13Shell

/// 浏览器里的网页音频使用和首页、设置页同一次 LB/RB 的音量。
/// 有硬件音量时网页保持 1，由系统音量统一衰减；没有硬件音量时写入同一百分比。0 为静音。
@MainActor enum CinemaBrowserOutputGain {
    static var currentLevel: () async -> Double = { 1 }
    private static var apply: ((Double) -> Void)?
    private static weak var owner: AnyObject?

    static func audibleLevel(_ reading: T18VolumeReading) -> Double {
        switch reading.kind {
        case .systemHardware:
            return reading.percent == 0 ? 0 : 1
        case .playerSoftware:
            return CinemaUIVolumePolicy.level(fromPercent: reading.percent)
        }
    }

    static func publish(_ level: Double) {
        guard level.isFinite else { return }
        apply?(min(1, max(0, level)))
    }

    static func bind(_ page: AnyObject, apply handler: @escaping (Double) -> Void) {
        owner = page; apply = handler
    }

    static func clearApply(for page: AnyObject) {
        guard owner === page else { return }
        owner = nil; apply = nil
    }
}
