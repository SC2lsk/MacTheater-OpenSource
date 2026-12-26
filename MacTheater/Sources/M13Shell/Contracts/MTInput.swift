// Sources/M13Shell/Contracts/MTInput.swift —— T09 交付，之后只读
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum MTDirection: String, Sendable { case up, down, left, right }

public enum MTKey: String, Sendable {            // 键盘兜底（M13 §12 已知陷阱）
    case enter, escape, space, backspace
    case left, right, up, down
    case letters  // A–Z 走 textInput
}

/// 输入语义事件。D-09：在 M13 任务书 §4 草案基础上追加 textInput / key 两个 case。
public enum MTInputEvent: Sendable {
    case move(MTDirection)
    case confirm                    // A
    case back                       // B
    case menu                       // 三横线
    case playPause
    case stop
    case seek(deltaMs: Int64)       // 长按方向键：±10s / ±60s
    case volume(Double)             // 0…1 绝对值
    case volumeDelta(Double)
    case subtitle                   // 轮换字幕轨
    case audioTrack
    case openSettings
    case textInput(String)          // 屏幕键盘产出的一段文本
    case key(MTKey)                 // 键盘兜底
}

public protocol MTInputSource: Sendable {
    /// 单播流；实现方负责在手柄断开/重连时保持流存活（不结束）。
    func events() -> AsyncStream<MTInputEvent>
}
