// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Exit.swift · 责任: 退户执行体（停播放/卸挂载/释放断言/恢复/拍 post/写 session.state）

import ContractKit
import Foundation

extension MTStatePaths {
    /// 会话状态文件；`exited` 时看门狗不得拉起。
    public var sessionStateFile: URL { root.appendingPathComponent("session.state") }
}

/// 退户模式。
public enum MTStateExitMode: String, Codable, Sendable {
    case restore
    case keepSettings
    case stageEntry
}

/// 退户前的外部动作；测试用替身，生产由 M07/M05/M01 注入。
public protocol MTStateExitHooks: Sendable {
    func stopPlayback() throws
    func unmountAll() throws
    func releaseAssertions() throws
}

/// 空替身：只用于隔离测试。
public struct MTStateNoopExitHooks: MTStateExitHooks {
    public init() {}
    public func stopPlayback() throws {}
    public func unmountAll() throws {}
    public func releaseAssertions() throws {}
}

/// 退户报告；残留不阻塞退出但必须列出。
public struct MTStateExitReport: Codable, Sendable, Equatable {
    public let mode: MTStateExitMode
    public let targetID: String?
    public let postID: String?
    public let restored: Bool
    public let diffClean: Bool
    public let residualKeys: [String]
    public let hookFailures: [String]
    public let sessionState: String
}

/// 退户执行体。首切片只接隔离后端；真实调用前需 PM 放行。
public final class MTStateExitEngine: @unchecked Sendable {
    private let service: MTStateService
    private let backend: MTStateBackend
    private let journal: MTStateJournal?
    private let hooks: MTStateExitHooks
    private let currentProvider: (@Sendable () throws -> MTStateSnapshot)?
    private let postProvider: (@Sendable (String) throws -> MTStateSnapshot)?

    public init(
        service: MTStateService, backend: MTStateBackend,
        journal: MTStateJournal? = nil, hooks: MTStateExitHooks = MTStateNoopExitHooks(),
        currentProvider: (@Sendable () throws -> MTStateSnapshot)? = nil,
        postProvider: (@Sendable (String) throws -> MTStateSnapshot)? = nil
    ) {
        self.service = service
        self.backend = backend
        self.journal = journal
        self.hooks = hooks
        self.currentProvider = currentProvider
        self.postProvider = postProvider
    }

    /// 只计算退户恢复计划，不执行任何动作。
    public func dryRun(mode: MTStateExitMode, target: String? = nil) throws -> MTStatePlan {
        let expected = try resolveTarget(mode: mode, target: target)
        return MTStatePlanBuilder.build(current: try currentSnapshot(), target: expected)
    }

    /// 执行退户；hook 失败和 A 类残留只报告，不阻止写 `session.state=exited`。
    public func run(mode: MTStateExitMode, target: String? = nil) throws -> MTStateExitReport {
        var hookFailures: [String] = []
        for action in [
            ("stopPlayback", hooks.stopPlayback),
            ("unmountAll", hooks.unmountAll),
            ("releaseAssertions", hooks.releaseAssertions),
        ] {
            do { try action.1() } catch { hookFailures.append("\(action.0): \(error)") }
        }

        let expected = try resolveTarget(mode: mode, target: target)
        var restored = mode != .keepSettings
        if mode != .keepSettings {
            let current = try currentSnapshot()
            let plan = MTStatePlanBuilder.build(current: current, target: expected)
            let report = try MTStateRestoreEngine(backend: backend, journal: journal).apply(plan)
            restored = report.isClean
        }
        let post: MTStateSnapshot
        if let postProvider {
            post = try postProvider("session-post")
        } else {
            post = try service.snapshot(stage: "session-post", note: "退户后复核").snapshot
        }
        let diff = try service.diff(expected.id, post.id)
        let residuals = diff.entries.filter { $0.stateClass == .a || $0.stateClass == .b }.map(\.key)
        let sessionState = "exited"
        try writeSessionState(sessionState)
        return MTStateExitReport(
            mode: mode, targetID: expected.id, postID: post.id, restored: restored,
            diffClean: diff.isEmpty, residualKeys: residuals, hookFailures: hookFailures,
            sessionState: sessionState)
    }

    private func currentSnapshot() throws -> MTStateSnapshot {
        if let currentProvider { return try currentProvider() }
        return service.currentSnapshot()
    }

    private func resolveTarget(mode: MTStateExitMode, target: String?) throws -> MTStateSnapshot {
        switch mode {
        case .restore:
            return try service.resolve("session-pre")
        case .stageEntry:
            guard let target else {
                throw MTError(code: "MT-00-004", message: "stageEntry 需要目标引用", retryable: false)
            }
            return try service.resolve(target)
        case .keepSettings:
            return try service.resolve("session-pre")
        }
    }

    private func writeSessionState(_ value: String) throws {
        do {
            try Data((value + "\n").utf8).write(to: service.paths.sessionStateFile, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: service.paths.sessionStateFile.path)
        } catch {
            throw MTError(
                code: "MT-14-008", message: "session.state 写入失败", retryable: false,
                detail: String(describing: error))
        }
    }
}
