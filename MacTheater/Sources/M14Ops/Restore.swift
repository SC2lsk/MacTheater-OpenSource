// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Restore.swift · 责任: 目标快照差异计划 / 模拟或真实写入引擎

import ContractKit
import Foundation

/// 一次计划中的动作。
public enum MTStateAction: String, Codable, Sendable, Equatable {
    case set
    case unset
}

/// 无法或不应写入的键。
public enum MTStatePlanSkipReason: String, Codable, Sendable, Equatable {
    case unrestorable
    case footprint
    case unavailable
    case unsupported
    case malformed
    case ambiguousLegacy
    case unknownKey
    case notExecutable
}

/// 计划中跳过的一个键。
public struct MTStatePlanSkip: Codable, Sendable, Equatable {
    public let key: String
    public let stateClass: MTStateClass?
    public let reason: MTStatePlanSkipReason
    public let detail: String?

    public init(key: String, stateClass: MTStateClass?, reason: MTStatePlanSkipReason, detail: String? = nil) {
        self.key = key
        self.stateClass = stateClass
        self.reason = reason
        self.detail = detail
    }
}

/// 计划中的一个写入项。
public struct MTStatePlannedChange: Codable, Sendable, Equatable {
    public let key: String
    public let action: MTStateAction
    public let before: MTStateRecord?
    public let after: MTStateRecord?
    public let stateClass: MTStateClass
    public let requiresRoot: Bool
    public let bestEffort: Bool
    /// root 供电作用域（ac/battery/system）；非 root 为 nil。
    public let scope: String?
    public let reason: String?

    public init(
        key: String, action: MTStateAction, before: MTStateRecord?, after: MTStateRecord?,
        stateClass: MTStateClass, requiresRoot: Bool, bestEffort: Bool, scope: String? = nil,
        reason: String? = nil
    ) {
        self.key = key
        self.action = action
        self.before = before
        self.after = after
        self.stateClass = stateClass
        self.requiresRoot = requiresRoot
        self.bestEffort = bestEffort
        self.scope = scope
        self.reason = reason
    }

    /// 当前值是否仍是写入前的值（用于 journal 续做冲突检测）。
    public func matchesBefore(_ record: MTStateRecord?) -> Bool {
        guard let before else { return record == nil || record?.status == .unset }
        guard let record else { return false }
        return record.semanticallyEquals(before)
    }

    /// 读回是否与目标一致；`unset` 接受缺失或 unset。
    public func matches(_ record: MTStateRecord?) -> Bool {
        switch action {
        case .set:
            guard let record, let after else { return false }
            return record.semanticallyEquals(after)
        case .unset:
            return record == nil || record?.status == .unset
        }
    }
}

/// 一份可审计的恢复计划；不执行写入。
public struct MTStatePlan: Codable, Sendable, Equatable {
    public let targetID: String
    public let targetStage: String
    public let currentID: String
    public let currentStage: String
    public let changes: [MTStatePlannedChange]
    public let skipped: [MTStatePlanSkip]
    public let unchanged: Int

    public init(
        targetID: String, targetStage: String, currentID: String, currentStage: String,
        changes: [MTStatePlannedChange], skipped: [MTStatePlanSkip], unchanged: Int
    ) {
        self.targetID = targetID
        self.targetStage = targetStage
        self.currentID = currentID
        self.currentStage = currentStage
        self.changes = changes
        self.skipped = skipped
        self.unchanged = unchanged
    }

    public var isEmpty: Bool { changes.isEmpty }
    public var rootChanges: [MTStatePlannedChange] { changes.filter(\.requiresRoot) }
    public var localChanges: [MTStatePlannedChange] { changes.filter { !$0.requiresRoot } }
}

/// 目标/当前状态到计划的纯计算。
public enum MTStatePlanBuilder {
    /// 生成计划。
    ///
    /// - Parameters:
    ///   - current: 当前快照（通常是 `now`）。
    ///   - target: 目标快照（P1-A、T05-entry 或 gate 快照）。
    /// - Returns: 只包含差异的计划；C/D/skipped/未知键进入 `skipped`。
    /// - Note: 旧快照（无 `fileDigest`）的 `power.disablesleep=false` 与“未设置”不可区分，默认跳过。
    public static func build(current: MTStateSnapshot, target: MTStateSnapshot) -> MTStatePlan {
        var changes: [MTStatePlannedChange] = []
        var skipped: [MTStatePlanSkip] = []
        var unchanged = 0

        for key in target.values.keys.sorted() {
            guard let after = target.values[key] else { continue }
            guard let definition = MTStateRegistry.key(for: key) else {
                skipped.append(.init(key: key, stateClass: nil, reason: .unknownKey, detail: "注册表未登记"))
                continue
            }
            if definition.class == .c {
                skipped.append(.init(key: key, stateClass: .c, reason: .unrestorable, detail: "C 类不可还原"))
                continue
            }
            if definition.class == .d {
                skipped.append(.init(key: key, stateClass: .d, reason: .footprint, detail: "D 类是我方足迹"))
                continue
            }
            if after.status == .unsupported {
                skipped.append(.init(key: key, stateClass: definition.class, reason: .unsupported, detail: "目标为 unsupported"))
                continue
            }
            if after.status == .skipped {
                skipped.append(.init(key: key, stateClass: definition.class, reason: .unavailable, detail: "目标采集不可读"))
                continue
            }

            let action: MTStateAction
            switch after.status {
            case .unset:
                action = .unset
            case .ok:
                guard after.value != nil else {
                    skipped.append(.init(key: key, stateClass: definition.class, reason: .malformed, detail: "ok 但无值"))
                    continue
                }
                action = .set
            case .unsupported, .skipped:
                continue
            }

            if definition.requiresRoot, definition.domain != "power" {
                skipped.append(
                    .init(
                        key: key, stateClass: definition.class, reason: .notExecutable,
                        detail: "root 非电源键当前只读；未接 M01 写路径"))
                continue
            }
            if key == "power.disablesleep" {
                if action == .set, after.value == .bool(false), target.fileDigest == nil {
                    skipped.append(
                        .init(
                            key: key, stateClass: definition.class, reason: .ambiguousLegacy,
                            detail: "旧快照的 false 与未显式设置不可区分，不自动回写"))
                } else {
                    skipped.append(
                        .init(
                            key: key, stateClass: definition.class, reason: .notExecutable,
                            detail: "当前能力仅只读；不调用后端，不把跳过计作还原成功"))
                }
                continue
            }

            let before = current.values[key]
            if let before, before.semanticallyEquals(after) {
                unchanged += 1
                continue
            }
            if before == nil, action == .unset {
                unchanged += 1
                continue
            }
            let scope: String? = if definition.requiresRoot {
                key == "power.disablesleep" ? "system" : (definition.domain == "power" ? "ac" : nil)
            } else {
                nil
            }
            changes.append(
                .init(
                    key: key, action: action, before: before, after: after,
                    stateClass: definition.class, requiresRoot: definition.requiresRoot,
                    bestEffort: definition.class == .b, scope: scope, reason: definition.reason))
        }
        return MTStatePlan(
            targetID: target.id, targetStage: target.stage, currentID: current.id,
            currentStage: current.stage, changes: changes, skipped: skipped, unchanged: unchanged)
    }
}

/// 写入后端；真实后端与测试替身都实现此协议。
///
/// - Note: root 键应由 M01 授权接口实现；本协议不暴露任意命令或 key 名。
public protocol MTStateBackend: Sendable {
    /// 读取当前键；不存在返回 nil。
    func read(_ key: String) throws -> MTStateRecord?
    /// 执行一个计划项；失败抛错，由引擎收集。
    func apply(_ change: MTStatePlannedChange) throws
}

/// 单键失败类型。
public enum MTStateFailureKind: String, Codable, Sendable, Equatable {
    case write
    case readback
    case conflict
    case contended
}

/// 单键失败记录。
public struct MTStateApplyFailure: Codable, Sendable, Equatable {
    public let key: String
    public let stateClass: MTStateClass
    public let bestEffort: Bool
    public let kind: MTStateFailureKind
    public let message: String

    public init(
        key: String, stateClass: MTStateClass, bestEffort: Bool,
        kind: MTStateFailureKind = .write, message: String
    ) {
        self.key = key
        self.stateClass = stateClass
        self.bestEffort = bestEffort
        self.kind = kind
        self.message = message
    }
}

/// 执行结果；失败不抛出，交由调用方决定是否继续/退户。
public struct MTStateApplyReport: Codable, Sendable, Equatable {
    public let targetID: String
    public let targetStage: String
    public let applied: Int
    public let unchanged: Int
    public let skipped: Int
    public let failures: [MTStateApplyFailure]

    public init(
        targetID: String, targetStage: String, applied: Int, unchanged: Int, skipped: Int,
        failures: [MTStateApplyFailure]
    ) {
        self.targetID = targetID
        self.targetStage = targetStage
        self.applied = applied
        self.unchanged = unchanged
        self.skipped = skipped
        self.failures = failures
    }

    public var isClean: Bool { failures.isEmpty }
    /// A 类失败必须为零；B 类失败仅汇报。
    public var hasClassAFailure: Bool { failures.contains { $0.stateClass == .a } }
}

/// 逐键写入引擎：journal → backend.apply → 读回 → done/failed。
public final class MTStateRestoreEngine: @unchecked Sendable {
    public let backend: MTStateBackend
    public let journal: MTStateJournal?
    private let owner: String

    public init(backend: MTStateBackend, journal: MTStateJournal? = nil, owner: String = UUID().uuidString) {
        self.backend = backend
        self.journal = journal
        self.owner = owner
    }

    /// 执行计划。锁内先重读当前值：已达目标不写，第三方改值不覆盖。
    public func apply(_ plan: MTStatePlan) throws -> MTStateApplyReport {
        guard let journal else {
            throw MTError(
                code: "MT-14-008", message: "真实写入路径必须持有有效 journal", retryable: false)
        }
        let executionLock = try journal.acquireExecutionLock()
        defer { executionLock.release() }
        try journal.clearClaims()
        // 后端写入前必须能完整读出待办；坏行/查询不完整一律失败关闭。
        guard try journal.pending().isEmpty else {
            throw MTError(
                code: "MT-14-008", message: "存在未完成 pending，先 resume 再 apply", retryable: false)
        }
        var applied = 0
        var unchanged = 0
        var failures: [MTStateApplyFailure] = []
        for change in plan.changes {
            let current: MTStateRecord?
            do {
                current = try backend.read(change.key)
            } catch {
                let message = (error as? MTError)?.message ?? String(describing: error)
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass,
                        bestEffort: change.bestEffort, kind: .write, message: message))
                continue
            }
            if change.matches(current) {
                unchanged += 1
                continue
            }
            guard change.matchesBefore(current) else {
                let message = "第三方改值，拒绝覆盖"
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass,
                        bestEffort: change.bestEffort, kind: .conflict, message: message))
                continue
            }
            let entryID = try journal.begin(change)
            guard try journal.claim(entryID, owner: owner) else {
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass,
                        bestEffort: change.bestEffort, kind: .contended,
                        message: "journal 记录被其他进程认领"))
                continue
            }
            do {
                try backend.apply(change)
                let readback = try backend.read(change.key)
                if change.matches(readback) {
                    applied += 1
                    try journal.finish(entryID, state: .done, error: nil)
                } else {
                    failures.append(
                        .init(
                            key: change.key, stateClass: change.stateClass, bestEffort: change.bestEffort,
                            kind: .readback, message: "写入后读回不一致"))
                    try journal.finish(entryID, state: .failed, error: "写入后读回不一致")
                }
            } catch {
                let message = (error as? MTError)?.message ?? String(describing: error)
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass, bestEffort: change.bestEffort,
                        kind: .write, message: message))
                try journal.finish(entryID, state: .failed, error: message)
            }
        }
        return MTStateApplyReport(
            targetID: plan.targetID, targetStage: plan.targetStage, applied: applied,
            unchanged: plan.unchanged + unchanged, skipped: plan.skipped.count, failures: failures)
    }

    /// 续做 journal 中的 pending 项；已达成目标的项直接标 done。
    public func resumePending() throws -> MTStateApplyReport {
        guard let journal else {
            throw MTError(
                code: "MT-14-008", message: "续做必须持有有效 journal", retryable: false)
        }
        let executionLock = try journal.acquireExecutionLock()
        defer { executionLock.release() }
        try journal.clearClaims()
        var applied = 0
        var failures: [MTStateApplyFailure] = []
        for entry in try journal.pending() {
            let change = entry.change
            guard try journal.claim(entry.id, owner: owner) else {
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass,
                        bestEffort: change.bestEffort, kind: .contended,
                        message: "journal 记录被其他进程认领"))
                continue
            }
            if change.reason == "explicit-power-approval" {
                // An active-profile read cannot attest a particular AC/battery scope. Never guess
                // this interactive request succeeded or replay it on behalf of a crashed client.
                let message = "电源变更结果待人工逐作用域复核；禁止自动重放"
                failures.append(.init(key: change.key, stateClass: change.stateClass,
                                      bestEffort: false, kind: .readback, message: message))
                try journal.finish(entry.id, state: .failed, error: message)
                continue
            }
            let current: MTStateRecord?
            do {
                current = try backend.read(change.key)
            } catch {
                let message = (error as? MTError)?.message ?? String(describing: error)
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass,
                        bestEffort: change.bestEffort, kind: .write, message: message))
                continue
            }
            if change.key == "audio.volume", change.reason == CinemaDeviceVolume.reason {
                let message = "音量按键仅在用户按下时有效；不自动重放"
                failures.append(.init(key:change.key,stateClass:change.stateClass,bestEffort:false,kind:.readback,message:message))
                try journal.finish(entry.id,state:.failed,error:message)
                continue
            }
            if change.matches(current) {
                try journal.finish(entry.id, state: .done, error: nil)
                continue
            }
            if change.key == "audio.defaultDevice", change.reason == "interactive-output-selection" {
                let message = "设备切换未确认；只允许用户重新点选，不自动重放"
                failures.append(.init(key:change.key,stateClass:change.stateClass,bestEffort:false,kind:.readback,message:message))
                try journal.finish(entry.id,state:.failed,error:message)
                continue
            }
            // 第三方已改成既非 before 也非 after：不覆盖，标 conflict 待人工。
            guard change.matchesBefore(current) else {
                let message = "第三方改值，拒绝覆盖"
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass,
                        bestEffort: change.bestEffort, kind: .conflict, message: message))
                try journal.finish(entry.id, state: .conflict, error: message)
                continue
            }
            do {
                try backend.apply(change)
                let readback = try backend.read(change.key)
                if change.matches(readback) {
                    applied += 1
                    try journal.finish(entry.id, state: .done, error: nil)
                } else {
                    let message = "续做后读回不一致"
                    failures.append(
                        .init(
                            key: change.key, stateClass: change.stateClass,
                            bestEffort: change.bestEffort, kind: .readback, message: message))
                    try journal.finish(entry.id, state: .failed, error: message)
                }
            } catch {
                let message = (error as? MTError)?.message ?? String(describing: error)
                failures.append(
                    .init(
                        key: change.key, stateClass: change.stateClass, bestEffort: change.bestEffort,
                        kind: .write, message: message))
                try journal.finish(entry.id, state: .failed, error: message)
            }
        }
        return MTStateApplyReport(
            targetID: "", targetStage: "", applied: applied, unchanged: 0, skipped: 0,
            failures: failures)
    }
}
