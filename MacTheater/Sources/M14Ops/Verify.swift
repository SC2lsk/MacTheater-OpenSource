// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Verify.swift · 责任: 漂移检测与 repair 计划

import Foundation

/// 一条漂移。
public struct MTStateDrift: Codable, Sendable, Equatable {
    public let key: String
    public let stateClass: MTStateClass
    public let bestEffort: Bool
    public let expected: MTStateRecord
    public let actual: MTStateRecord?

    public init(
        key: String, stateClass: MTStateClass, bestEffort: Bool,
        expected: MTStateRecord, actual: MTStateRecord?
    ) {
        self.key = key
        self.stateClass = stateClass
        self.bestEffort = bestEffort
        self.expected = expected
        self.actual = actual
    }
}

/// `verify` 结果。
public struct MTStateVerifyReport: Codable, Sendable, Equatable {
    public let targetID: String
    public let targetStage: String
    public let currentID: String
    public let checked: Int
    public let drifts: [MTStateDrift]
    public let skipped: [MTStatePlanSkip]

    public init(
        targetID: String, targetStage: String, currentID: String, checked: Int,
        drifts: [MTStateDrift], skipped: [MTStatePlanSkip]
    ) {
        self.targetID = targetID
        self.targetStage = targetStage
        self.currentID = currentID
        self.checked = checked
        self.drifts = drifts
        self.skipped = skipped
    }

    public var isClean: Bool { drifts.isEmpty }
    public var classADrifts: [MTStateDrift] { drifts.filter { $0.stateClass == .a } }
}

/// 只读漂移检测；不写系统设置。
public enum MTStateVerifier {
    /// 对比当前与目标，只检查 A/B 类目标键。
    ///
    /// - Parameters:
    ///   - current: 当前快照（通常是 `now`）。
    ///   - target: 期望快照（P1-A）。
    /// - Returns: 漂移清单；C/D/skipped/unsupported 不检查。
    public static func verify(current: MTStateSnapshot, target: MTStateSnapshot) -> MTStateVerifyReport {
        var drifts: [MTStateDrift] = []
        var skipped: [MTStatePlanSkip] = []
        var checked = 0
        for key in target.values.keys.sorted() {
            guard let expected = target.values[key] else { continue }
            guard let definition = MTStateRegistry.key(for: key) else {
                skipped.append(.init(key: key, stateClass: nil, reason: .unknownKey))
                continue
            }
            if definition.class == .c {
                skipped.append(.init(key: key, stateClass: .c, reason: .unrestorable))
                continue
            }
            if definition.class == .d {
                skipped.append(.init(key: key, stateClass: .d, reason: .footprint))
                continue
            }
            if expected.status == .skipped {
                skipped.append(.init(key: key, stateClass: definition.class, reason: .unavailable))
                continue
            }
            if expected.status == .unsupported {
                skipped.append(.init(key: key, stateClass: definition.class, reason: .unsupported))
                continue
            }
            if definition.requiresRoot, definition.domain != "power" {
                skipped.append(.init(key: key, stateClass: definition.class, reason: .notExecutable))
                continue
            }
            // Write authorization is irrelevant to read-only drift detection.
            if key == "power.disablesleep", expected.status == .ok,
               expected.value == .bool(false), target.fileDigest == nil {
                skipped.append(.init(key: key, stateClass: definition.class, reason: .ambiguousLegacy))
                continue
            }
            checked += 1
            let actual = current.values[key]
            if let actual, actual.semanticallyEquals(expected) { continue }
            if actual == nil, expected.status == .unset { continue }
            drifts.append(
                .init(
                    key: key, stateClass: definition.class, bestEffort: definition.class == .b,
                    expected: expected, actual: actual))
        }
        return MTStateVerifyReport(
            targetID: target.id, targetStage: target.stage, currentID: current.id,
            checked: checked, drifts: drifts, skipped: skipped)
    }
}
