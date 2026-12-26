// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: RemoteKeyboard.swift · 责任: 屏幕键盘打开时手机输入的纯映射与远程转发桥
import Foundation

/// 手机输入在屏幕键盘打开时的语义意图。
///
/// - Note: 与物理手柄 `KeyboardInputMapping` 对齐：方向移动、A 确认、B 取消、LB/RB 候选翻页、
///   RT 退格、LT 不消费；手机「回车」/pressEnter 映射为 `.submit`（提交当前键盘缓冲并关闭）；
///   手机文本框额外提供「先退格再字面插入并提交」的一次编辑意图。
///   `MTDirection` 属 M13Shell，M13 不依赖 M09Input，方向→`M09Direction` 的换算在 MTApp
///   （`WorkspaceGamepad.performRemoteKeyboard`）完成。
public enum RemoteKeyboardIntent: Sendable, Equatable {
    /// 方向移动键盘焦点（按键网格/候选行）。
    case move(MTDirection)
    /// 确认当前焦点（候选项或按键）。
    case confirm
    /// 提交当前键盘缓冲并关闭键盘（手机「回车」/pressEnter）。
    case submit
    /// 取消输入并关闭键盘。
    case cancel
    /// 候选上一页。
    case pagePrev
    /// 候选下一页。
    case pageNext
    /// 退格/删除一个字符。
    case delete
    /// 先退格 `backspaces` 次，再字面插入 `text`；`backspaces` 已归一化到 `0...maxBackspaces`。
    ///
    /// - Note: `text` 非空时由 `WorkspaceGamepad` 追加提交（`press("submit")`）让手机「发送文字」
    ///   立即结束键盘并回传文本；`text` 为空时只退格、不提交，键盘保持打开。
    case edit(text: String, backspaces: Int)
}

/// 手机协议（动作名 / seek 步长 / 文本 / `MTInputEvent`）→ `RemoteKeyboardIntent` 的纯映射。
///
/// - Note: 纯函数、无状态、不触碰 AppKit；供 `main.swift` 的 commandHandler、`ShellApp` 的
///   已入队事件兜底以及契约测试共用，保证「键盘打开时」手机各入口语义一致。
public enum RemoteKeyboardInput {
    /// LB/RB 在手机/手柄协议里的 seek 步长（毫秒）：负→候选上一页，正→候选下一页。
    public static let pageSeekMilliseconds: Int64 = 10_000
    /// RT 在手机/手柄协议里的 seek 步长（毫秒）：正→退格；负（LT）不消费，保持原语义。
    public static let deleteSeekMilliseconds: Int64 = 60_000
    /// 手机一次文本命令最多执行的退格次数（与手势路由的既有上限一致）。
    public static let maxBackspaces = 128

    /// 手机 action 名 → 键盘意图。
    ///
    /// - Parameter name: 手机 `/api/action` 的 action 名（已由白名单校验）。
    /// - Returns: 键盘意图；该动作在键盘上下文不消费（menu/playPause/subtitle/audioTrack/stop/
    ///   openSettings/settings/nextImage/previousImage 等）时返回 `nil`。
    /// - Note: 水平滑动动作复用键盘候选翻页：pagePrev/browserBack→上一页，pageNext/browserForward→下一页，
    ///   避免键盘打开时水平滑动变成死键。
    public static func intent(forAction name: String) -> RemoteKeyboardIntent? {
        switch name {
        case "up": return .move(.up)
        case "down": return .move(.down)
        case "left": return .move(.left)
        case "right": return .move(.right)
        case "confirm": return .confirm
        case "pressEnter": return .submit
        case "back": return .cancel
        case "pagePrev", "browserBack": return .pagePrev
        case "pageNext", "browserForward": return .pageNext
        default: return nil
        }
    }

    /// 手机 seek 步长（毫秒）→ 键盘意图；与物理 `KeyboardInputMapping` 完全对齐。
    ///
    /// - Parameter delta: seek 毫秒数：-10000→上一页，+10000→下一页，+60000→退格。
    /// - Returns: 对应意图；其余值（含 -60000、0、其他步长）返回 `nil`。
    public static func intent(forSeekMs delta: Int64) -> RemoteKeyboardIntent? {
        if delta == -pageSeekMilliseconds { return .pagePrev }
        if delta == pageSeekMilliseconds { return .pageNext }
        if delta == deleteSeekMilliseconds { return .delete }
        return nil
    }

    /// 手机文本框内容 + 退格次数 → 编辑意图。
    ///
    /// - Parameters:
    ///   - text: 要插入的文字（可为空，表示只退格）。
    ///   - backspaces: 退格次数；负数按 0 处理，超过 `maxBackspaces` 截到上限。
    /// - Returns: 有实际动作（文字非空或退格数 > 0）时返回 `.edit`；两者都为空时返回 `nil`（无需发送）。
    public static func intent(text: String, backspaces: Int) -> RemoteKeyboardIntent? {
        let count = min(max(backspaces, 0), maxBackspaces)
        guard !text.isEmpty || count > 0 else { return nil }
        return .edit(text: text, backspaces: count)
    }

    /// `MTInputEvent` → 键盘意图：仅 move/confirm/back/seek 有键盘语义，其余返回 `nil`。
    ///
    /// - Parameter event: 手机已入队的语义事件。
    /// - Returns: 对应意图；menu/playPause/stop/volume/volumeDelta/subtitle/audioTrack/
    ///   openSettings/textInput/key 等非键盘动作返回 `nil`。
    /// - Note: `.confirm` 仍映射 `.confirm`（A 键＝确认当前焦点键，与物理手柄一致）；手机「回车」
    ///   是动作名 `pressEnter` 或 `.submit` 手势，由调用方直接发送 `.submit`，不经过本函数。
    public static func intent(for event: MTInputEvent) -> RemoteKeyboardIntent? {
        switch event {
        case .move(let direction): return .move(direction)
        case .confirm: return .confirm
        case .back: return .cancel
        case .seek(let deltaMs): return intent(forSeekMs: deltaMs)
        default: return nil
        }
    }
}

/// MTApp 与 M13 之间的屏幕键盘远程桥。
///
/// - Note: `main.swift` 创建并绑定：`isPresenting` 查询当前屏幕键盘是否打开（`WorkspaceGamepad`），
///   `perform` 把意图转成 `ScreenKeyboardAction` 发给当前键盘会话。`isActive` 实时读取
///   `isPresenting`，不缓存状态；`send` 仅在键盘打开时转发，避免键盘已关闭时误投。
@MainActor
public final class RemoteKeyboardBridge {
    /// 屏幕键盘当前是否正在呈现；未绑定时视为未打开。
    public var isPresenting: (@MainActor () -> Bool)?
    /// 把意图交给当前键盘会话；返回是否被消费。
    public var perform: (@MainActor (RemoteKeyboardIntent) -> Bool)?

    public init() {}

    /// 屏幕键盘当前是否处于可路由状态。
    public var isActive: Bool { isPresenting?() ?? false }

    /// 转发一个键盘意图；仅当键盘打开且 `perform` 返回 true 时视为已消费。
    ///
    /// - Parameter intent: 待转发的键盘意图。
    /// - Returns: `true` 表示键盘打开并消费了该意图；`false` 表示键盘未打开或未消费。
    @discardableResult
    public func send(_ intent: RemoteKeyboardIntent) -> Bool {
        guard isActive else { return false }
        return perform?(intent) ?? false
    }
}
