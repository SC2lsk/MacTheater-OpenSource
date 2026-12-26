// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Tests/VolumeMapping/HALCheck.swift
// 责任: 真实默认输出上的音量档位写入验证；不写配置，不碰其它设备。

import Foundation
import M14Ops

@main
struct HALCheck {
    @MainActor static func main() async {
        guard let start = CinemaDeviceVolume.currentLevel() else {
            print("SKIP: 默认输出没有可写硬件音量")
            exit(2)
        }
        print("START uid=\(start.uid) percent=\(start.percent)%")
        var failures: [String] = []
        func check(_ target: Int, _ label: String, tolerance: Int = 0) async {
            do {
                let readback = try await CinemaDeviceVolume.set(percent: target, pressedAt: .now)
                let ok = abs(readback - target) <= tolerance
                print("\(label): target=\(target)% readback=\(readback)% \(ok ? "OK" : "MISMATCH")")
                if !ok { failures.append("\(label): expected \(target)% got \(readback)%") }
            } catch {
                print("\(label): ERROR \(error.localizedDescription)")
                failures.append("\(label): \(error.localizedDescription)")
            }
        }
        // 端点必须精确：0 档=0%、30 档=100%。
        await check(0, "level0")
        await check(100, "level30")
        // 中间档位允许硬件量化 ±1%；映射值 15 档=50%、1 档=3%、29 档=97%。
        for level in [15, 1, 29] {
            await check(Int((Double(level) * 100 / 30).rounded()), "level\(level)", tolerance: 1)
        }
        // 恢复用户原来的音量。
        await check(start.percent, "restore", tolerance: 1)
        if failures.isEmpty {
            print("RESULT PASS")
        } else {
            print("RESULT FAIL: " + failures.joined(separator: " | "))
            exit(1)
        }
    }
}
