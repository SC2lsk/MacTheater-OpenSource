// SPDX-License-Identifier: GPL-3.0-or-later
//
// 1006.31 · 影院 UI 音量策略：档位步进委托给 `MTVolumeScale`，软件音量语义保持不变。
import M07Player
import Testing

@Test func uiVolumePolicyDelegatesToVolumeScale() {
    #expect(CinemaUIVolumePolicy.maxLevel == 30)
    #expect(CinemaUIVolumePolicy.steppedPercent(fromPercent: 0, increase: true) == 3)
    #expect(CinemaUIVolumePolicy.steppedPercent(fromPercent: 50, increase: true) == 53)
    #expect(CinemaUIVolumePolicy.steppedPercent(fromPercent: 50, increase: false) == 47)
    #expect(CinemaUIVolumePolicy.steppedPercent(fromPercent: 100, increase: true) == 100)
    #expect(CinemaUIVolumePolicy.steppedPercent(fromPercent: 0, increase: false) == 0)
    #expect(CinemaUIVolumePolicy.clampPercent(-20) == 0)
    #expect(CinemaUIVolumePolicy.clampPercent(140) == 100)
}

@Test func softwareVolumeBoundariesAreUnchanged() {
    // 硬件音量权威的设备上 mpv 保持 100%，仅 0 档（0%）强制静音；软件音量设备 0…1 夹紧。
    #expect(CinemaUIVolumePolicy.softwareLevel(hardwarePercent: 0) == 0)
    #expect(CinemaUIVolumePolicy.softwareLevel(hardwarePercent: 1) == 1)
    #expect(CinemaUIVolumePolicy.softwareLevel(hardwarePercent: 3) == 1)
    #expect(CinemaUIVolumePolicy.softwareLevel(hardwarePercent: 100) == 1)
    #expect(CinemaUIVolumePolicy.percent(fromLevel: 0) == 0)
    #expect(CinemaUIVolumePolicy.percent(fromLevel: 1) == 100)
    #expect(CinemaUIVolumePolicy.percent(fromLevel: -0.1) == nil)
    #expect(CinemaUIVolumePolicy.percent(fromLevel: 1.1) == nil)
    #expect(CinemaUIVolumePolicy.percent(fromLevel: .nan) == nil)
    #expect(CinemaUIVolumePolicy.level(fromPercent: -20) == 0)
    #expect(CinemaUIVolumePolicy.level(fromPercent: 140) == 1)
    // 档位映射出的百分比（3%…100%）都在软件音量合法区间内。
    for level in 0...CinemaUIVolumePolicy.maxLevel {
        let percent = CinemaUIVolumePolicy.steppedPercent(fromPercent: level * 100 / CinemaUIVolumePolicy.maxLevel, increase: true)
        #expect((0...1).contains(CinemaUIVolumePolicy.level(fromPercent: percent)))
    }
}
