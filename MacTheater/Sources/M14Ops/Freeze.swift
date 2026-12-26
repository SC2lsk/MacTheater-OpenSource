// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Freeze.swift · 责任: 冻结 P1-A 家电态目标

import ContractKit
import Foundation

/// 把当前状态冻结为目标快照。
public enum MTStateFreezer {
    /// 冻结当前状态为指定阶段快照。
    ///
    /// - Parameters:
    ///   - service: 状态服务。
    ///   - name: 目标名，如 `P1-A`；不允许 `S0`。
    ///   - note: 备注。
    /// - Returns: 已落盘的目标快照。
    /// - Throws: `MT-14-002`：名称非法或无有效 S0；`MT-14-008`：存储不可用。
    public static func freeze(
        service: MTStateService, name: String, note: String? = nil
    ) throws -> MTStateSnapshot {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "S0" else {
            throw MTError(
                code: "MT-14-002", message: "目标名非法；S0 不可冻结", retryable: false,
                detail: name)
        }
        let sessionFile = service.paths.sessionStateFile
        if FileManager.default.fileExists(atPath: sessionFile.path) {
            let text: String
            do {
                text = try String(contentsOf: sessionFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                throw MTError(
                    code: "MT-14-008", message: "session.state 不可读，拒绝冻结", retryable: false)
            }
            if text == "exited" {
                throw MTError(
                    code: "MT-14-005", message: "退户状态禁止冻结 P1-A", retryable: false)
            }
        }
        return try service.snapshot(stage: trimmed, note: note).snapshot
    }
}
