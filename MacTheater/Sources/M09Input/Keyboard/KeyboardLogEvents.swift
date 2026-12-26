// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardLogEvents.swift · 责任: 屏幕键盘日志事件与字段构造（只记 length，绝不记明文）

import Foundation

/// 屏幕键盘的结构化日志事件。
///
/// - Note: 事件名为英文小写点分；字段里**只允许**出现模式、是否遮挡、长度与耗时，
///   不得出现任何输入明文、密码、提示原文或绝对路径。遮挡模式只记 `secure=true` 与 `length`。
struct KeyboardLogEvents {
    /// 日志接口。
    let log: any M09Logging

    /// 记录键盘打开事件。
    ///
    /// - Parameters:
    ///   - mode: 输入模式。
    ///   - initialLength: 初始文本长度（不是文本本身）。
    ///   - openMs: 打开耗时（毫秒）。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 不记录 prompt 原文与初始文本内容。
    func opened(mode: M09TextMode, initialLength: Int, openMs: Double) {
        log.log(.info, "input.keyboard.open", [
            "mode": mode.rawValue,
            "secure": Self.boolText(mode == .secure),
            "initialLength": String(initialLength),
            "openMs": Self.milliseconds(openMs),
        ])
    }

    /// 记录键盘提交事件。
    ///
    /// - Parameters:
    ///   - secure: 是否遮挡模式。
    ///   - length: 提交文本长度（不是文本本身）。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 任何模式下都不记录文本内容。
    func committed(secure: Bool, length: Int) {
        log.log(.info, "input.keyboard.commit", [
            "secure": Self.boolText(secure),
            "length": String(length),
        ])
    }

    /// 记录键盘取消事件。
    ///
    /// - Parameters:
    ///   - secure: 是否遮挡模式。
    ///   - length: 取消时的文本长度。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 不记录文本内容。
    func cancelled(secure: Bool, length: Int) {
        log.log(.info, "input.keyboard.cancel", [
            "secure": Self.boolText(secure),
            "length": String(length),
        ])
    }

    /// 记录候选翻页事件。
    ///
    /// - Parameters:
    ///   - secure: 是否遮挡模式。
    ///   - page: 候选页码（0 起）。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 不记录候选内容。
    func candidatePageChanged(secure: Bool, page: Int) {
        log.log(.debug, "input.keyboard.page", [
            "secure": Self.boolText(secure),
            "page": String(page),
        ])
    }

    /// 记录键盘错误事件。
    ///
    /// - Parameters:
    ///   - secure: 是否遮挡模式。
    ///   - reason: 英文短原因码（不得含用户输入）。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: reason 由调用方给出固定英文 token。
    func failed(secure: Bool, reason: String) {
        log.log(.error, "input.keyboard.error", [
            "secure": Self.boolText(secure),
            "reason": reason,
        ])
    }

    /// 布尔字段的文本形式。
    ///
    /// - Parameter value: 布尔值。
    /// - Returns: `true` / `false`。
    /// - Throws: 无。
    /// - Note: 纯函数。
    private static func boolText(_ value: Bool) -> String { value ? "true" : "false" }

    /// 毫秒字段的文本形式（保留两位小数）。
    ///
    /// - Parameter value: 毫秒数。
    /// - Returns: 两位小数文本。
    /// - Throws: 无。
    /// - Note: 纯函数；使用 POSIX 格式化避免区域差异。
    private static func milliseconds(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}
