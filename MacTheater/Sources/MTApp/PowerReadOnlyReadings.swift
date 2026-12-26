// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 1.5.0.18 开发快照的电源只读回退（不涉及 M01 XPC 写入）。
import Foundation

/// 把只读 `/usr/bin/pmset -g` 的 `[key: int]` 映射为电源页使用的四个键。
///
/// 仅用于 ad-hoc 开发包在 M01 XPC 验签失败时展示当前值：M01 电源 daemon 要求 Developer ID
/// 签名与硬化运行时，开发包不能也不应绕过。缺少的键保持 `nil`（未知），不伪造成 `0` / `false`。
/// 任何写入/恢复仍必须走 M01 daemon 的签名与逐项授权路径，本类型不提供任何写入口。
struct PowerReadOnlyReadings: Equatable, Sendable {
    let sleepDisabled: Bool?
    let sleepMinutes: Int?
    let displaySleepMinutes: Int?
    let lidWake: Bool?

    init(settings: [String: Int]) {
        func flag(_ key: String) -> Bool? {
            switch settings[key] {
            case 0: false
            case 1: true
            default: nil
            }
        }
        sleepDisabled = flag("disablesleep")
        sleepMinutes = settings["sleep"].flatMap { $0 >= 0 ? $0 : nil }
        displaySleepMinutes = settings["displaysleep"].flatMap { $0 >= 0 ? $0 : nil }
        lidWake = flag("lidwake")
    }
}
