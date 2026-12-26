// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderPadState.swift · 责任: 手柄原始状态 → 语义命令的纯状态机（可单测，无 GameController 依赖）
//
// 需求映射（默认）：
// - A（确认）      → 下一张
// - X              → 上一张
// - B（返回）      → 关闭阅读器（松开沿触发，避免同一次按键在 M09 语义流里重放 back）
// - 按住 Y + RT    → 连续放大（RT 模拟量过阈值才生效）
// - 按住 Y + LT    → 连续缩小
// - 右摇杆         → 放大后平移画面（死区 + 归一化，方向按“看哪里”定义：推右看右，推上看上）

import CoreGraphics
import Foundation

package enum ImageReaderPadButton: Hashable, Sendable, CaseIterable {
    case a, b, x, y
}

package enum ImageReaderPadTrigger: Hashable, Sendable {
    case left, right
}

package struct ImageReaderPadState: Sendable {
    /// 一次 60Hz tick 产出的连续动作。倍率/位移都是本 tick 的增量。
    package struct Tick: Equatable, Sendable {
        package var zoomFactor: Double = 1
        package var panX: Double = 0
        package var panY: Double = 0
        package var isZooming: Bool { abs(zoomFactor - 1) > 0.000_001 }
        package var isPanning: Bool { panX != 0 || panY != 0 }
    }

    private let config: ImageReaderConfig
    private var pressed: Set<ImageReaderPadButton> = []
    private var yHeld = false
    private var leftTrigger: Double = 0
    private var rightTrigger: Double = 0
    private var stickX: Double = 0
    private var stickY: Double = 0

    /// 触发器被判定为“按下”的模拟量阈值。
    package static let triggerThreshold: Double = 0.5

    package init(config: ImageReaderConfig) {
        self.config = config
    }

    /// 数字键边沿。内部记住按下状态：同一个键连续上报按下只会产生一次命令（按住不翻页）。
    package mutating func setButton(_ button: ImageReaderPadButton, pressed: Bool) -> ImageReaderCommand? {
        let wasPressed = self.pressed.contains(button)
        guard wasPressed != pressed else { return nil }
        if pressed { self.pressed.insert(button) } else { self.pressed.remove(button) }
        switch button {
        case .y:
            yHeld = pressed
            return nil
        case .a:
            return pressed ? .next : nil
        case .x:
            return pressed ? .previous : nil
        case .b:
            // B 在松开时关闭：M09 的 .back 在按下沿发生时阅读器仍打开，会被宿主吞掉；
            // 松开再 close 可避免“关闭后 0.5s 吞掉所有输入”的时间窗依赖。
            return pressed ? nil : .close
        }
    }

    package mutating func setTrigger(_ trigger: ImageReaderPadTrigger, value: Double) {
        let clamped = min(max(value.isFinite ? value : 0, 0), 1)
        switch trigger {
        case .left: leftTrigger = clamped
        case .right: rightTrigger = clamped
        }
    }

    package mutating func setStick(x: Double, y: Double) {
        stickX = min(max(x.isFinite ? x : 0, -1), 1)
        stickY = min(max(y.isFinite ? y : 0, -1), 1)
    }

    package mutating func reset() {
        pressed.removeAll()
        yHeld = false
        leftTrigger = 0
        rightTrigger = 0
        stickX = 0
        stickY = 0
    }

    /// 推进一帧；`dt` 为距上次 tick 的秒数。
    package mutating func tick(dt: Double) -> Tick {
        var tick = Tick()
        guard dt.isFinite, dt > 0 else { return tick }

        if yHeld {
            let zoomIn = rightTrigger >= Self.triggerThreshold
            let zoomOut = leftTrigger >= Self.triggerThreshold
            let seconds = max(0.05, config.zoomSecondsPerOctave)
            if zoomIn, !zoomOut {
                tick.zoomFactor = pow(2, dt / seconds)
            } else if zoomOut, !zoomIn {
                tick.zoomFactor = pow(0.5, dt / seconds)
            }
        }

        let magnitude = (stickX * stickX + stickY * stickY).squareRoot()
        let deadzone = min(max(config.panDeadzone, 0), 0.9)
        if magnitude > deadzone, magnitude > 0 {
            // 死区外重新归一化，保证轻推不跳变、推满能到 1。
            let scaled = min(1, (magnitude - deadzone) / max(0.000_001, 1 - deadzone))
            let nx = stickX / magnitude * scaled
            let ny = stickY / magnitude * scaled
            tick.panX = nx * config.panSpeedViewportPerSecond * dt
            // 摇杆向上 = 看图片上方 = center.y 减小（见 ImageReaderModel.pan 的约定）。
            tick.panY = -ny * config.panSpeedViewportPerSecond * dt
        }
        return tick
    }
}
