// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadStrings.swift · 责任: 手柄通道全部用户可见中文文案（逻辑层不得内联中文提示）

import Foundation

/// 手柄通道面向用户的中文文案与探针输出格式。
///
/// - Note: 所有用户可见字符串集中于此；日志 `event` 名仍是英文小写点分，不放这里。
public enum GamepadStrings {
    // MARK: - 断连与兜底

    /// 断连提示条标题。
    public static let disconnectTitle = "手柄已断开"

    /// 断开时写入日志的中文 message（错误码 `MT-09-001` 的 message）。
    public static let disconnectMessage = "手柄连接已断开"

    /// 断连后的键盘兜底提示；UI 必须原样展示，保证用户知道还能继续操作。
    public static let keyboardFallbackHint = "手柄已断开，可用键盘方向键与回车继续操作"

    /// 断连提示的完整文案（标题 + 兜底提示）。
    ///
    /// - Returns: 两行中文提示。
    /// - Note: 探针与提示条共用，避免各自拼串。
    public static var disconnectBanner: String { "\(disconnectTitle)。\(keyboardFallbackHint)" }

    // MARK: - 低电量与延迟

    /// 低电量提示。
    ///
    /// - Parameter percent: 当前电量百分比（0–100）。
    /// - Returns: 中文提示。
    public static func lowBattery(percent: Int) -> String {
        "手柄电量低（\(percent)%），请及时充电"
    }

    /// 调度延迟告警提示。
    ///
    /// - Parameter observedMs: 实测从硬件回调到动作入队的毫秒数。
    /// - Returns: 中文提示。
    public static func latency(observedMs: Int) -> String {
        "手柄事件处理延迟 \(observedMs)ms，超过 50ms 阈值"
    }

    // MARK: - 映射回退

    /// 映射回退的整体提示。
    ///
    /// - Parameter detail: 逐项回退说明（分号连接）。
    /// - Returns: 中文提示。
    public static func mappingFallback(detail: String) -> String {
        "手柄映射配置有误，已回退默认映射：\(detail)"
    }

    /// 映射配置整体不可解析时的说明。
    public static let mappingConfigUnreadable = "映射配置无法解析，已整体回退默认映射"

    /// 未知按键名说明。
    ///
    /// - Parameter name: 配置里出现的未知按键名。
    /// - Returns: 中文说明。
    public static func mappingUnknownButton(_ name: String) -> String {
        "未知按键「\(name)」已回退默认"
    }

    /// 非法动作名说明。
    ///
    /// - Parameters:
    ///   - button: 按键名。
    ///   - value: 配置里出现的非法动作名。
    /// - Returns: 中文说明。
    public static func mappingUnknownAction(button: String, value: String) -> String {
        "按键「\(button)」的动作「\(value)」非法，已回退默认"
    }

    // MARK: - 动作名（日志与探针展示）

    /// 语义动作的中文名。
    ///
    /// - Parameter action: 语义动作。
    /// - Returns: 中文名；`.seek` 附带毫秒数、`.volumeDelta` 附带音量增量。
    /// - Note: 只用于展示，不作为配置值（配置值见 `GamepadMapping.save(to:)`）。
    public static func actionName(_ action: M09InputAction) -> String {
        switch action {
        case .move(let direction): return "移动 \(directionName(direction))"
        case .confirm: return "确认"
        case .back: return "返回"
        case .menu: return "菜单"
        case .playPause: return "播放/暂停"
        case .stop: return "停止"
        case .seek(let deltaMs): return "快进/快退 \(deltaMs)ms"
        case .subtitle: return "字幕"
        case .audioTrack: return "音轨"
        case .openSettings: return "打开设置"
        case .volumeDelta(let delta): return "音量 \(delta >= 0 ? "+" : "")\(delta)"
        }
    }

    /// 方向的中文名。
    ///
    /// - Parameter direction: M09 方向。
    /// - Returns: 「上 / 下 / 左 / 右」。
    public static func directionName(_ direction: M09Direction) -> String {
        switch direction {
        case .up: return "上"
        case .down: return "下"
        case .left: return "左"
        case .right: return "右"
        }
    }

    // MARK: - 设备与状态展示

    /// 设备类别的中文名。
    ///
    /// - Parameter category: 设备类别。
    /// - Returns: 中文名。
    public static func categoryName(_ category: M09InputDeviceCategory) -> String {
        switch category {
        case .standard: return "标准手柄"
        case .extended: return "扩展手柄"
        case .micro: return "微型手柄"
        case .unknown: return "未知类别"
        }
    }

    /// 连接方式的中文名。
    ///
    /// - Parameter transport: `bluetooth` / `usb` / `unknown`。
    /// - Returns: 中文名；GameController 未提供传输类型时显示「未知」。
    public static func transportName(_ transport: String) -> String {
        switch transport {
        case "bluetooth": return "蓝牙"
        case "usb": return "USB"
        default: return "未知"
        }
    }

    /// 一行设备描述（探针用）。
    ///
    /// - Parameter device: 设备快照。
    /// - Returns: 含 id / 厂商 / 类别 / 电量 / 连接方式的中文行。
    public static func deviceLine(_ device: M09InputDevice) -> String {
        let vendor = device.vendor.isEmpty ? "未知厂商" : device.vendor
        let battery = device.batteryPercent.map { "\($0)%" } ?? "未上报"
        return "id=\(device.id) 厂商=\(vendor) 类别=\(categoryName(device.category)) "
            + "电量=\(battery) 连接=\(transportName(device.transport))"
    }

    /// 无设备提示。
    ///
    /// - Returns: 中文提示；说明启动时为 0 属正常、热插拔通知随后到达。
    public static var noDevicesHint: String {
        "当前没有已连接的手柄（启动瞬间枚举为空属正常，约 1 秒内会收到热插拔通知；请插拔手柄或唤醒手柄）"
    }

    // MARK: - 探针输出

    /// 探针标题。
    public static let probeTitle = "MacTheater M09 手柄探针"

    /// 探针用法。
    public static let probeUsage = """
        用法：swift run MacTheater --role ui --probe-gamepad [选项]
        选项：
          --idle-seconds N   启动后先空闲 N 秒并自报 CPU%（默认 10）
          --timeout N        非交互超时秒数；到时退出（默认不超时，Ctrl-C 退出）
          --once             收到第一条语义动作后退出（自动化用）
          --mapping-file P   从 JSON 文件读取映射（按键名 → 动作名）
          --config P         从指定配置文件读取 m09.input.mapping
          --help             显示本帮助
        """

    /// 探针参数错误前缀。
    public static let probeUsageError = "参数错误"

    /// 已连接设备段落标题。
    public static let devicesTitle = "已连接设备："

    /// 生效映射段落标题。
    public static let effectiveMappingTitle = "生效映射："

    /// 一行映射描述（探针用）。
    ///
    /// - Parameters:
    ///   - button: 按键名。
    ///   - actionToken: 配置值动作名，如 `move.up`、`seek:-10000`。
    ///   - actionName: 动作中文名。
    /// - Returns: 形如 `dpad.up → 移动 上 (move.up)` 的中文行。
    /// - Note: 动作名与配置值同时展示，便于用户照着改配置文件。
    public static func mappingLine(button: GamepadButton, actionToken: String, actionName: String) -> String {
        "\(button.configName) → \(actionName) (\(actionToken))"
    }

    /// 映射回退说明前缀。
    public static let mappingIssuePrefix = "映射回退"

    /// 空闲 CPU 段落标题。
    public static let idleCPUTitle = "空闲 CPU 自报："

    /// 等待动作提示。
    public static let waitingActions = "等待手柄语义动作（Ctrl-C 退出）……"

    /// 断连时打印的提示。
    ///
    /// - Returns: 含键盘兜底提示的中文行。
    public static var disconnectProbeHint: String { "【断连】\(disconnectBanner)" }

    /// 重连时打印的提示。
    ///
    /// - Returns: 中文行。
    public static var reconnectProbeHint: String { "【重连】手柄已恢复，映射已自动还原" }

    /// 空闲 CPU 行。
    ///
    /// - Parameters:
    ///   - seconds: 空闲时长（秒）。
    ///   - cpuPercent: 实测 CPU 占用百分比。
    /// - Returns: 中文行，含三位小数。
    public static func idleCPULine(seconds: Double, cpuPercent: Double) -> String {
        String(format: "空闲 %.1f 秒 CPU=%.3f%%（getrusage 自报，阈值 <0.300%%）", seconds, cpuPercent)
    }

    /// 语义动作行。
    ///
    /// - Parameters:
    ///   - event: 动作事件。
    ///   - elapsed: 相对探针启动的秒数。
    /// - Returns: 中文行，含时间戳、来源按键、是否重复、设备。
    public static func actionLine(_ event: GamepadActionEvent, elapsed: TimeInterval) -> String {
        let repeatText = event.isRepeat ? "重复" : "边沿"
        let stamp = String(format: "%8.3f", elapsed)
        return "[\(stamp)s] 动作=\(actionName(event.action)) 来源=\(event.button.configName) "
            + "(\(repeatText)) 设备=\(event.deviceID)"
    }

    /// 状态行。
    ///
    /// - Parameters:
    ///   - status: 设备状态。
    ///   - elapsed: 相对探针启动的秒数。
    /// - Returns: 中文行。
    public static func statusLine(_ status: M09InputStatus, elapsed: TimeInterval) -> String {
        let stamp = "[\(String(format: "%8.3f", elapsed))s]"
        switch status {
        case .connected(let device):
            return "\(stamp) 状态=已连接 \(deviceLine(device))"
        case .disconnected(let deviceID):
            return "\(stamp) \(disconnectProbeHint) 设备=\(deviceID)"
        case .lowBattery(let deviceID, let percent):
            return "\(stamp) 状态=低电量 \(lowBattery(percent: percent)) 设备=\(deviceID)"
        case .latencyWarning(let deviceID, let observedMs):
            return "\(stamp) 状态=延迟告警 \(latency(observedMs: observedMs)) 设备=\(deviceID)"
        case .mappingFallback(_, let detail):
            return "\(stamp) 状态=映射回退 \(detail)"
        }
    }
}
