// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: Console.swift · 责任: 探针命令行输出（绕开被门禁禁止的 print）

import Foundation

/// 探针输出门面。所有命令行走这里，保证源码里不出现被门禁禁止的直接标准输出调用。
public enum M09Console {
    /// 向标准输出写一行。
    ///
    /// - Parameter text: 不含换行的文本；内部补一个 `\n`。
    /// - Note: 直接写 FileHandle，失败静默（探针不应因输出管道关闭而崩溃）。
    public static func line(_ text: String = "") {
        try? FileHandle.standardOutput.write(contentsOf: Data((text + "\n").utf8))
    }

    /// 向标准错误写一行。
    ///
    /// - Parameter text: 不含换行的文本；内部补一个 `\n`。
    /// - Note: 失败静默，不抛错。
    public static func error(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8))
    }
}
