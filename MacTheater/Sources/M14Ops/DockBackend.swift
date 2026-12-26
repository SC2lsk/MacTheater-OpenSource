// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: DockBackend.swift · 责任: 隔离偏好域的 Dock 后端（首切片仅 dock.autohide）

import ContractKit
import Foundation

/// 只写隔离偏好域的 Dock 后端；不碰 `com.apple.dock`、不重启用户 Dock。
public struct MTStateIsolatedDockBackend: MTStateBackend {
    public let domain: String
    private let key = "autohide"
    private let managedKey = "dock.autohide"

    /// - Parameter domain: 必须以 `com.mactheater.t06.` 开头，防止误写用户真实域。
    /// - Throws: `MT-14-003`：域不在隔离白名单。
    public init(domain: String) throws {
        guard domain.hasPrefix("com.mactheater.t06."), domain != "com.apple.dock" else {
            throw MTError(
                code: "MT-14-003", message: "Dock 后端只允许隔离偏好域", retryable: false,
                detail: domain)
        }
        self.domain = domain
    }

    public func read(_ key: String) throws -> MTStateRecord? {
        guard key == managedKey else {
            throw MTError(code: "MT-14-003", message: "Dock 后端未管理该键", retryable: false, detail: key)
        }
        let result = try run(["read", domain, self.key])
        guard result.status == 0 else { return nil }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value: Bool
        switch text {
        case "1", "true", "yes": value = true
        case "0", "false", "no": value = false
        default: return nil
        }
        return MTStateRecord(
            type: .bool, value: .bool(value), stateClass: .a, source: "defaults:\(domain)", status: .ok)
    }

    public func apply(_ change: MTStatePlannedChange) throws {
        guard change.key == managedKey else {
            throw MTError(code: "MT-14-003", message: "Dock 后端未管理该键", retryable: false, detail: change.key)
        }
        switch change.action {
        case .set:
            guard let after = change.after, case let .bool(value)? = after.value else {
                throw MTError(code: "MT-00-004", message: "Dock 值必须是 bool", retryable: false)
            }
            let result = try run(["write", domain, key, "-bool", value ? "true" : "false"])
            guard result.status == 0 else {
                throw MTError(code: "MT-14-008", message: "Dock 隔离域写入失败", retryable: false)
            }
        case .unset:
            if try read(managedKey) == nil { return }
            let result = try run(["delete", domain, key])
            guard result.status == 0 else {
                throw MTError(code: "MT-14-008", message: "Dock 隔离域删除失败", retryable: false)
            }
        }
    }

    /// 测试清理：删除整个隔离域；不是生产路径。
    public func removeIsolatedDomain() throws {
        _ = try run(["delete", domain])
    }

    private struct CommandResult {
        let status: Int32
        let output: String
    }

    private func run(_ arguments: [String]) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch {
            throw MTError(code: "MT-14-008", message: "defaults 无法启动", retryable: false)
        }
        process.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
            + err.fileHandleForReading.readDataToEndOfFile()
        return CommandResult(
            status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}
