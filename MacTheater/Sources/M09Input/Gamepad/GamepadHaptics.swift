// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadHaptics.swift · 责任: 手柄最轻档触觉反馈（GameController + CoreHaptics，不支持时静默）

import CoreHaptics
import Foundation
import GameController

/// 手柄触觉反馈引擎。
///
/// - 每个已连接设备一个 `CHHapticEngine`；引擎创建/启动/播放全部在内部串行队列执行，调用方不阻塞。
/// - `pulse` 做最小节流（40ms 内合并），避免方向重复 120ms 节奏下触觉过密、变成持续震动。
/// - 设备不支持触觉（`controller.haptics == nil`）、引擎创建/启动/播放失败时一律静默；触觉是增强项，不影响输入。
/// - Note: 强度刻意压到很低（选择 0.22 / 确认 0.38），只做"指尖能感觉到"的提示，不做游戏级震动。
final class GamepadHaptics: @unchecked Sendable {
    /// 两次触觉之间的最小间隔（秒）：同一窗口内只保留第一下。
    private static let minimumPulseInterval: TimeInterval = 0.04

    private let queue = DispatchQueue(label: "org.mactheater.m09.gamepad.haptics", qos: .userInteractive)
    private var engines: [String: CHHapticEngine] = [:]
    private var players: [String: [M09HapticLevel: CHHapticPatternPlayer]] = [:]
    private var patterns: [M09HapticLevel: CHHapticPattern] = [:]
    private var lastPulseAt: TimeInterval = 0

    /// 为设备创建并启动触觉引擎；不支持触觉时静默跳过。
    ///
    /// - Parameters:
    ///   - controller: 已连接的 GCController。
    ///   - deviceID: M09 设备标识。
    /// - Note: 在内部队列异步执行；重复 attach 同一设备会先停止旧引擎。
    func attach(controller: GCController, deviceID: String) {
        guard let deviceHaptics = controller.haptics else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if let old = self.engines.removeValue(forKey: deviceID) { old.stop() }
            self.players.removeValue(forKey: deviceID)
            guard let engine = deviceHaptics.createEngine(withLocality: .default) else { return }
            engine.stoppedHandler = { [weak self] _ in
                self?.queue.async {
                    self?.engines.removeValue(forKey: deviceID)
                    self?.players.removeValue(forKey: deviceID)
                }
            }
            engine.resetHandler = { [weak self] in
                self?.queue.async { try? self?.engines[deviceID]?.start() }
            }
            do {
                try engine.start()
            } catch {
                return
            }
            self.engines[deviceID] = engine
        }
    }

    /// 停止并移除设备触觉引擎。
    ///
    /// - Parameter deviceID: M09 设备标识。
    /// - Note: 幂等；在内部队列异步执行。
    func detach(deviceID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if let engine = self.engines.removeValue(forKey: deviceID) { engine.stop() }
            players.removeValue(forKey: deviceID)
        }
    }

    /// 播放一次轻触觉。
    ///
    /// - Parameter level: 反馈档位（选择/确认）。
    /// - Note: 无已启动引擎、40ms 节流窗口内、或播放失败时静默丢弃。
    func pulse(_ level: M09HapticLevel) {
        queue.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastPulseAt >= Self.minimumPulseInterval else { return }
            guard let (deviceID, engine) = self.engines.first else { return }
            guard let player = self.player(for: level, deviceID: deviceID, engine: engine) else { return }
            self.lastPulseAt = now
            try? player.start(atTime: CHHapticTimeImmediate)
        }
    }

    /// 取（或创建）某设备某档位的模式播放器。
    ///
    /// - Parameters:
    ///   - level: 反馈档位。
    ///   - deviceID: 设备标识（播放器与引擎绑定）。
    ///   - engine: 该设备的触觉引擎。
    /// - Returns: 可播放的播放器；创建失败返回 `nil`。
    private func player(for level: M09HapticLevel, deviceID: String, engine: CHHapticEngine) -> CHHapticPatternPlayer? {
        if let existing = players[deviceID]?[level] { return existing }
        guard let pattern = pattern(for: level) else { return nil }
        guard let player = try? engine.makePlayer(with: pattern) else { return nil }
        players[deviceID, default: [:]][level] = player
        return player
    }

    /// 构造/缓存档位对应的触觉模式。
    ///
    /// - Parameter level: 反馈档位。
    /// - Returns: 可播放模式；构造失败返回 `nil`。
    private func pattern(for level: M09HapticLevel) -> CHHapticPattern? {
        if let cached = patterns[level] { return cached }
        let intensity: Float
        let sharpness: Float
        switch level {
        case .selection:
            intensity = 0.22
            sharpness = 0.40
        case .confirm:
            intensity = 0.38
            sharpness = 0.55
        }
        let event = CHHapticEvent(eventType: .hapticTransient, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
        ], relativeTime: 0)
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []) else { return nil }
        patterns[level] = pattern
        return pattern
    }
}
