// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: InputSemantics.swift · 责任: M09 输入语义、设备状态与文字输入接口（与 M13 冻结协议对齐的模块内定义）

import Foundation

/// 方向。与 M13 `MTDirection` 的语义一一对应；M09 不依赖 M13Shell，桥接在 MTApp。
public enum M09Direction: String, Sendable, Equatable, CaseIterable {
    case up, down, left, right
}

/// 手柄 / 遥控类设备产出的语义动作。
///
/// - Note: 这是 M09 对外的输入语义，不含文本与键盘按键；文字输入由屏幕键盘通道负责。
/// 与 M13 `MTInputEvent` 的映射关系：`.move`→`.move`、`.confirm`→`.confirm`、`.back`→`.back`、
/// `.menu`→`.menu`、`.playPause`→`.playPause`、`.stop`→`.stop`、`.seek`→`.seek`、
/// `.subtitle`→`.subtitle`、`.audioTrack`→`.audioTrack`、`.openSettings`→`.openSettings`、
/// `.volumeDelta`→`.volumeDelta`。桥接代码见 `Sources/MTApp/main.swift`。
public enum M09InputAction: Sendable, Equatable {
    case move(M09Direction)
    case confirm
    case back
    case menu
    case playPause
    case stop
    case seek(deltaMs: Int64)
    case subtitle
    case audioTrack
    case openSettings
    case volumeDelta(Double)
}

/// 设备类别。只用于选择图标与默认映射，不参与语义判断。
public enum M09InputDeviceCategory: String, Sendable, Equatable {
    case standard, extended, micro, unknown
}

/// 一个已连接的输入设备快照。
public struct M09InputDevice: Sendable, Equatable, Identifiable {
    /// 稳定设备标识：同一设备重连后保持一致的哈希值，不暴露硬件序列号。
    public let id: String
    /// 厂商名，供界面显示；空串表示未提供。
    public let vendor: String
    /// 设备类别。
    public let category: M09InputDeviceCategory
    /// 电量百分比；`nil` 表示设备不上报电量。
    public let batteryPercent: Int?
    /// 连接方式（`bluetooth` / `usb` / `unknown`）。
    public let transport: String

    public init(id: String, vendor: String, category: M09InputDeviceCategory,
                batteryPercent: Int?, transport: String) {
        self.id = id
        self.vendor = vendor
        self.category = category
        self.batteryPercent = batteryPercent
        self.transport = transport
    }
}

/// 设备状态变化，供外壳显示提示条 / 记录日志。断开对应错误码 `MT-09-001`。
public enum M09InputStatus: Sendable, Equatable {
    case connected(M09InputDevice)
    case disconnected(deviceID: String)
    case lowBattery(deviceID: String, percent: Int)
    /// 从硬件回调到动作入队的调度延迟超过 50ms 时上报。
    case latencyWarning(deviceID: String, observedMs: Int)
    /// 映射配置缺失或非法，已回退默认映射；重启后生效。
    case mappingFallback(deviceID: String, detail: String)
}

/// 手柄类输入源。实现方负责在设备断开/重连时保持流存活（不结束）。
public protocol M09ActionSource: Sendable {
    /// 语义动作流。单个订阅者；重复订阅返回已结束的流，不抢占事件。
    ///
    /// - Returns: 事件流；`continuation.finish()` 只在输入源关闭时发生。
    /// - Note: 线程安全。事件在实现方队列产出，订阅方自行 hop 到主线程。
    func actions() -> AsyncStream<M09InputAction>

    /// 设备状态流。订阅者数量不设上限（提示条与日志可同时订阅）。
    ///
    /// - Returns: 状态流；关闭后结束。
    func statuses() -> AsyncStream<M09InputStatus>

    /// 当前已连接设备快照；无设备时为空数组。
    func devices() -> [M09InputDevice]

    /// 关闭输入源并结束所有流；幂等。
    func close()
}

/// 屏幕键盘的输入模式。`secure` 只影响呈现与日志，不改变返回的原始文本。
public enum M09TextMode: String, Sendable, Equatable {
    case text
    case number
    case literal // NAS host/account: preserve each key exactly; no candidate selection.
    case secure
}

/// 外壳 → 屏幕键盘。返回值语义与 M13 `MTTextInputPresenting` 一致：`nil` 表示取消，`""` 表示确认但为空。
public protocol M09TextInputPresenting: Sendable {
    /// 唤起屏幕键盘并等待一次提交。
    ///
    /// - Parameters:
    ///   - initial: 初始文本；光标置于末尾。
    ///   - prompt: 面向用户的标题（中文）。
    ///   - mode: 输入模式；`secure` 时不得把明文写入日志。
    /// - Returns: 用户确认的文本；取消返回 `nil`。
    /// - Note: 在 `@MainActor` 调用；实现方负责焦点捕获与关闭后回焦。
    @MainActor
    func present(initial: String, prompt: String, mode: M09TextMode) async -> String?
}

/// 触觉反馈档位。只在输入设备支持触觉时使用；调用方不得依赖它。
public enum M09HapticLevel: Sendable, Equatable {
    /// 选择/移动（最轻，避免频繁操作打扰）。
    case selection
    /// 确认（比选择略强一点）。
    case confirm
}

/// 可选的触觉反馈能力。
///
/// - Note: 输入源不支持触觉或触觉引擎启动失败时，实现必须是静默 no-op；
///   调用方不得因为触觉失败而改变输入处理或报错。
public protocol M09HapticFeedback: Sendable {
    /// 在最近使用的输入设备上播放一次轻触觉反馈。
    ///
    /// - Parameter level: 反馈档位。
    /// - Note: 非阻塞；内部队列执行，硬件不支持时直接丢弃。
    func pulse(_ level: M09HapticLevel)
}
