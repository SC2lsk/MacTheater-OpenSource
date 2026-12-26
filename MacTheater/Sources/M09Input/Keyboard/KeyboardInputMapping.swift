// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardInputMapping.swift · 责任: 把手柄语义动作映射为屏幕键盘动作与触觉档位（LB/RB 翻页、RT 退格）

import Foundation

/// 手柄/遥控语义动作 → 屏幕键盘动作的映射。
///
/// - Note: T17 卡要求手柄可操作键盘并翻候选页。T16 把 LB/RB 映射为 `seek(±10s)`，
///   键盘上下文沿用同一物理键：LB（seek 负向 10000ms）→ 候选上一页，RB（seek 正向 10000ms）→ 候选下一页。
///   现场反馈增补：RT（seek 正向 60000ms）→ 退格；LT（-60000ms）仍不消费，保持播放语义。
enum KeyboardInputMapping {
    /// LB/RB 在 T16 映射里的 seek 步长（毫秒）。
    static let pageSeekMilliseconds: Int64 = 10_000
    /// RT 在 T16 映射里的 seek 步长（毫秒）；键盘上下文用作退格。
    static let deleteSeekMilliseconds: Int64 = 60_000

    /// 把 M09 输入语义动作映射为键盘动作。
    ///
    /// - Parameter action: 手柄语义动作。
    /// - Returns: 键盘动作；该动作在键盘上下文不消费时返回 `nil`。
    /// - Throws: 无。
    /// - Note: 纯函数。`.move`→`navigate`、`.confirm`→`confirm`、`.back`→`cancel`、LB/RB→`pagePrev/pageNext`。
    static func screenAction(for action: M09InputAction) -> ScreenKeyboardAction? {
        switch action {
        case .move(let direction):
            return .navigate(direction)
        case .confirm:
            return .confirm
        case .back:
            return .cancel
        case .seek(let deltaMs) where deltaMs == -pageSeekMilliseconds:
            return .pagePrev
        case .seek(let deltaMs) where deltaMs == pageSeekMilliseconds:
            return .pageNext
        case .seek(let deltaMs) where deltaMs == deleteSeekMilliseconds:
            return .press("delete")
        default:
            return nil
        }
    }

    /// 手柄动作对应的触觉反馈档位。
    ///
    /// - Parameter action: 手柄语义动作。
    /// - Returns: 档位；键盘上下文不需要反馈的动作返回 `nil`。
    /// - Note: 纯函数。方向移动最轻（selection），A 确认略强（confirm），翻页与退格用 selection；
    ///   播放器语义（播放/暂停/字幕等）不在键盘上下文，不反馈。
    static func hapticLevel(for action: M09InputAction) -> M09HapticLevel? {
        switch action {
        case .move, .back:
            return .selection
        case .confirm:
            return .confirm
        case .seek(let deltaMs) where deltaMs == -pageSeekMilliseconds
            || deltaMs == pageSeekMilliseconds
            || deltaMs == deleteSeekMilliseconds:
            return .selection
        default:
            return nil
        }
    }
}
