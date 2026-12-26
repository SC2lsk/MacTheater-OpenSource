// SPDX-License-Identifier: GPL-3.0-or-later
//
// 1006.31 · 肩键音量：0…30 档与系统音量 0…100% 的均匀映射。
//
// 行为契约：
// - 0 档 = 0%、15 档 = 50%、30 档 = 100%；31 个档位各自对应一个不同的百分比。
// - 每次按键只移动一个档位；从 0 档按 30 次上恰好到 100%，不会在中间跳档。
// - 已在端点时按键把外部改动留下的 1%/99% 吸附回 0%/100%。
// - HUD/设置页显示档位时与写入层使用同一取整规则（`levelIndex`）。
import ContractKit
import Testing

@Test func scaleEndpointsAndUniformMapping() {
    #expect(MTVolumeScale.maxLevel == 30)
    #expect(MTVolumeScale.percent(levelIndex: 0) == 0)
    #expect(MTVolumeScale.percent(levelIndex: 15) == 50)
    #expect(MTVolumeScale.percent(levelIndex: 30) == 100)
    #expect(MTVolumeScale.levelIndex(percent: 0) == 0)
    #expect(MTVolumeScale.levelIndex(percent: 50) == 15)
    #expect(MTVolumeScale.levelIndex(percent: 100) == 30)
    // 越界夹紧
    #expect(MTVolumeScale.percent(levelIndex: -5) == 0)
    #expect(MTVolumeScale.percent(levelIndex: 99) == 100)
    #expect(MTVolumeScale.levelIndex(percent: -1) == 0)
    #expect(MTVolumeScale.levelIndex(percent: 101) == 30)
}

@Test func everyLevelMapsToDistinctUniformPercentAndRoundTrips() {
    var previous = -1
    for level in 0...MTVolumeScale.maxLevel {
        let percent = MTVolumeScale.percent(levelIndex: level)
        #expect(percent > previous, "档位 \(level) 的百分比必须严格递增")
        #expect(MTVolumeScale.levelIndex(percent: percent) == level, "档位 \(level) ↔ \(percent)% 必须可逆")
        previous = percent
    }
}

@Test func oneKeyPressMovesExactlyOneLevelFromZeroToFull() {
    var percent = 0
    for expected in 1...MTVolumeScale.maxLevel {
        percent = MTVolumeScale.steppedPercent(fromPercent: percent, increase: true)
        #expect(MTVolumeScale.levelIndex(percent: percent) == expected, "第 \(expected) 次按键应到 \(expected) 档")
    }
    #expect(percent == 100)
    // 反向按 30 次回到 0%
    for expected in stride(from: MTVolumeScale.maxLevel - 1, through: 0, by: -1) {
        percent = MTVolumeScale.steppedPercent(fromPercent: percent, increase: false)
        #expect(MTVolumeScale.levelIndex(percent: percent) == expected)
    }
    #expect(percent == 0)
}

@Test func endpointPressSnapsExternalOffGridValues() {
    // 外部（系统音量键/控制中心）留下的 1%/99% 显示为 0/30 档，按键后吸附回端点。
    #expect(MTVolumeScale.levelIndex(percent: 1) == 0)
    #expect(MTVolumeScale.steppedPercent(fromPercent: 1, increase: false) == 0)
    #expect(MTVolumeScale.levelIndex(percent: 99) == 30)
    #expect(MTVolumeScale.steppedPercent(fromPercent: 99, increase: true) == 100)
    // 已在端点：继续按不会越界或跳动。
    #expect(MTVolumeScale.steppedPercent(fromPercent: 0, increase: false) == 0)
    #expect(MTVolumeScale.steppedPercent(fromPercent: 100, increase: true) == 100)
}

@Test func displayRoundingMatchesWriteMapping() {
    // HUD 以回读百分比显示档位；0…100 每个百分比换算出的档位必须与写入层一致。
    for percent in 0...100 {
        #expect(MTVolumeScale.levelIndex(percent: percent) == Int((Double(percent) * 30 / 100).rounded()))
    }
    // 肩键写入的百分比都是 0…100 的合法档位值。
    for level in 0...MTVolumeScale.maxLevel {
        let percent = MTVolumeScale.percent(levelIndex: level)
        #expect((0...100).contains(percent))
        #expect(MTVolumeScale.clampPercent(percent) == percent)
    }
}
