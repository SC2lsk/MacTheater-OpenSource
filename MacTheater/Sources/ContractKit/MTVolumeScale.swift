// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: MTVolumeScale.swift · 责任: 影院音量档位（0…30）与系统音量百分比（0…100）的唯一定义
//
// 肩键（LB/RB）调节的“音量”是一个 0…30 的整数档位，系统音量百分比是该档位的线性映射：
//   0 档 = 0%，15 档 = 50%，30 档 = 100%。
// 每次按键只移动一个档位（±1），从 0 档按 30 次恰好到 30 档（100%）；不会出现 5% 步进
// 在中间档位跳档、或端点差 1% 的情况。HUD、设置页和 CoreAudio 写入共用同一套取整规则，
// 保证“显示第几档”和“系统音量百分之几”始终一一对应。
//
// 纯值计算，不读配置、不碰 HAL；显示层与写入层可以各自引用而不引入依赖。

import Foundation

public enum MTVolumeScale {
    /// 最大档位；系统音量的 100% 对应此档。
    public static let maxLevel = 30

    /// 百分比夹紧到 0…100。
    public static func clampPercent(_ percent: Int) -> Int { min(100, max(0, percent)) }

    /// 系统音量百分比 → 档位（四舍五入后夹紧到 0…30）。
    public static func levelIndex(percent: Int) -> Int {
        Int((Double(clampPercent(percent)) * Double(maxLevel) / 100).rounded())
    }

    /// 档位 → 系统音量百分比（0→0、15→50、30→100；越界先夹紧）。
    public static func percent(levelIndex level: Int) -> Int {
        Int((Double(min(maxLevel, max(0, level))) * 100 / Double(maxLevel)).rounded())
    }

    /// 一次 ±1 档的目标百分比：先取当前百分比对应档位，再移动一档并换算回百分比。
    /// 已在端点时返回端点百分比——外部改动留下的 1%/99% 会在按键时吸附回 0%/100%。
    public static func steppedPercent(fromPercent percent: Int, increase: Bool) -> Int {
        let current = levelIndex(percent: percent)
        let target = increase ? min(maxLevel, current + 1) : max(0, current - 1)
        return self.percent(levelIndex: target)
    }
}
