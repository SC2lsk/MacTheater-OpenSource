// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: RootBackend.swift · 责任: M01 root 适配层与路由（不直接执行命令）

import ContractKit
import Foundation

/// root 写入请求；生产由 M01 XPC 传输实现。
public struct MTStateRootRequest: Codable, Sendable, Equatable {
    public let key: String
    public let value: MTStateValue
    public let scope: String

    public init(key: String, value: MTStateValue, scope: String) {
        self.key = key
        self.value = value
        self.scope = scope
    }
}

/// root 写入结果。
public struct MTStateRootResult: Codable, Sendable, Equatable {
    public let key: String
    public let accepted: Bool
    public let detail: String?

    public init(key: String, accepted: Bool, detail: String? = nil) {
        self.key = key
        self.accepted = accepted
        self.detail = detail
    }
}

/// M01 授权接口的传输替身/真实客户端都实现此协议。
public protocol MTStateRootTransport: Sendable {
    func readState(keys: [String]) throws -> [String: MTStateRecord]
    func applyState(changes: [MTStateRootRequest]) throws -> [MTStateRootResult]
}

/// root 后端：只提交已登记键；unset/无 scope 直接拒绝，不退回 shell。
public struct MTStateM01RootBackend: MTStateBackend {
    public let transport: MTStateRootTransport

    public init(transport: MTStateRootTransport) {
        self.transport = transport
    }

    public func read(_ key: String) throws -> MTStateRecord? {
        try transport.readState(keys: [key])[key]
    }

    public func apply(_ change: MTStatePlannedChange) throws {
        guard change.action == .set, let after = change.after, let value = after.value else {
            throw MTError(
                code: "MT-14-003", message: "M01 不授权 unset 或缺失目标值", retryable: false,
                detail: change.key)
        }
        guard let scope = change.scope else {
            throw MTError(
                code: "MT-14-003", message: "root 写入缺少供电作用域", retryable: false,
                detail: change.key)
        }
        let results = try transport.applyState(
            changes: [MTStateRootRequest(key: change.key, value: value, scope: scope)])
        guard results.count == 1, results[0].accepted else {
            throw MTError(
                code: "MT-14-003", message: "M01 拒绝写入", retryable: false,
                detail: results.first?.detail ?? change.key)
        }
    }
}

/// local/root 路由：按注册表 `requiresRoot` 分发，不把 root 键交给本地后端。
public struct MTStateRoutingBackend: MTStateBackend {
    public let local: MTStateBackend?
    public let root: MTStateBackend?

    public init(local: MTStateBackend?, root: MTStateBackend?) {
        self.local = local
        self.root = root
    }

    public func read(_ key: String) throws -> MTStateRecord? {
        try backend(for: key, requiresRoot: MTStateRegistry.key(for: key)?.requiresRoot == true)?.read(key)
    }

    public func apply(_ change: MTStatePlannedChange) throws {
        guard let backend = backend(for: change.key, requiresRoot: change.requiresRoot) else {
            throw MTError(
                code: "MT-14-003", message: "没有可用的写入后端", retryable: false, detail: change.key)
        }
        try backend.apply(change)
    }

    private func backend(for key: String, requiresRoot: Bool) -> MTStateBackend? {
        requiresRoot ? root : local
    }
}
