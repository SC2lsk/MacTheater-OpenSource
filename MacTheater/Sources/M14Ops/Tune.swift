// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Tune.swift · 责任: tune 默认清单 v0（空写白名单）

import Foundation

/// tune 干跑结果。
public struct MTStateTuneReport: Codable, Sendable, Equatable {
    public let scope: String
    public let persistentWrites: [String]
    public let note: String
    public let plan: MTStatePlan

    public init(scope: String, persistentWrites: [String], note: String, plan: MTStatePlan) {
        self.scope = scope
        self.persistentWrites = persistentWrites
        self.note = note
        self.plan = plan
    }
}

/// tune 默认清单 v0：不写任何持久系统设置，保留当前值。
public enum MTStateTuner {
    /// 生成空变更的 tune 报告。
    ///
    /// - Parameter current: 当前快照。
    /// - Returns: 目标=当前、持久写白名单为空；空计划不证明恢复有效。
    public static func dryRun(current: MTStateSnapshot) -> MTStateTuneReport {
        let plan = MTStatePlanBuilder.build(current: current, target: current)
        return MTStateTuneReport(
            scope: "all current values; persistent write whitelist empty",
            persistentWrites: [],
            note: "v0 不预设家电态；AC sleep=0、电池档、JMGO、登录/锁屏策略均保留现值。",
            plan: plan)
    }
}
