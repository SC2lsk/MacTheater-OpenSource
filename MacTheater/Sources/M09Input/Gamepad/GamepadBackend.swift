// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadBackend.swift · 责任: 手柄硬件后端协议与后端事件定义（可注入假实现做隔离测试）

import Foundation

/// 后端上报的手柄事件。所有时间戳统一使用单调时钟秒数。
///
/// - Note: 只用边沿事件描述硬件；按住重复由输入源按 300ms/120ms 节奏生成，后端不产生重复。
public enum GamepadBackendEvent: Sendable, Equatable {
    /// 设备连接（含启动时已经连接的设备与运行中的热插拔）。
    case connected(M09InputDevice)

    /// 设备断开。
    case disconnected(deviceID: String)

    /// 数字键或扳机的按下/松开边沿。
    ///
    /// - Parameters:
    ///   - deviceID: 设备标识。
    ///   - button: 物理键。
    ///   - pressed: `true` 为按下、`false` 为松开。
    ///   - timestamp: 硬件回调进入时的单调时间戳（秒）。
    /// - Note: 同一物理键的重复按下事件应被输入源视为噪声丢弃。
    case button(deviceID: String, button: GamepadButton, pressed: Bool, timestamp: TimeInterval)

    /// Physical L3 (left-stick click), reserved for the browser keyboard shortcut.
    case leftStickClick(deviceID: String, pressed: Bool, timestamp: TimeInterval)

    /// Physical R3 (right-stick click), reserved for the browser rather than the remappable action table.
    case rightStickClick(deviceID: String, pressed: Bool, timestamp: TimeInterval)

    /// 左摇杆合并坐标（一次回调同时给出两轴，避免单轴回调产生两个方向）。
    ///
    /// - Parameters:
    ///   - deviceID: 设备标识。
    ///   - x: 水平轴，向右为正，范围 -1…1。
    ///   - y: 垂直轴，向上为正，范围 -1…1。
    ///   - timestamp: 硬件回调进入时的单调时间戳（秒）。
    /// - Note: 死区与主轴量化由输入源负责，后端原样上报。
    case stick(deviceID: String, x: Double, y: Double, timestamp: TimeInterval)

    /// 电量读数或读数变化。
    ///
    /// - Parameters:
    ///   - deviceID: 设备标识。
    ///   - percent: 电量百分比；`nil` 表示设备不上报电量。
    ///   - charging: 是否处于充电/满电状态。
    /// - Note: GameController 框架无电量变化回调，真实后端在设备连接时与每次输入回调后读取。
    case battery(deviceID: String, percent: Int?, charging: Bool)
}

/// 可注入的手柄硬件后端。
///
/// - Note: 生产实现 `GameControllerBackend` 走 GameController 框架 + 热插拔通知；
///   隔离测试用假后端逐条注入事件，不依赖真实硬件。
public protocol GamepadBackend: Sendable {
    /// 当前已连接设备快照。
    ///
    /// - Returns: 设备数组；无设备时为空数组。
    /// - Throws: 无。
    /// - Note: 线程安全、不阻塞；只供探针展示，输入源不轮询它。
    func devices() -> [M09InputDevice]

    /// 启动后端：先枚举已连接设备，再监听热插拔；事件通过 `handler` 上报。
    ///
    /// - Parameter handler: 事件回调；可能在任意线程调用，实现方不得在其中做重活。
    /// - Throws: 平台不可用或监听注册失败时抛 `MTError`。
    /// - Note: 必须监听连接/断开通知，不能只在启动时枚举（T00 结论：启动瞬间通常为 0 台）；
    ///   禁止用定时器轮询。可重复调用，第二次应被忽略。
    func start(_ handler: @escaping @Sendable (GamepadBackendEvent) -> Void) throws

    /// 停止后端并移除全部监听。
    ///
    /// - Throws: 无。
    /// - Note: 幂等；停止后不得再调用 `handler`。
    func stop()
}
