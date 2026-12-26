// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Device capabilities are separate from the active decoder/AO readback.
public struct T18OutputRow: Sendable {
    public let uid: String, name: String
    public init(uid: String, name: String) { self.uid = uid; self.name = name }
}
public struct T18AudioSnapshot: Sendable {
    public let outputs: [T18OutputRow]
    public let uid: String?, output: String?, devices: [String], sampleRate: Int?, channels: Int?, volume: Double, delayMs: Int
    public let liveVolume: Double?, liveDelayMs: Int?, pcm: String?
    public init(uid: String?, output: String?, devices: [String], sampleRate: Int?, channels: Int?, volume: Double,
                delayMs: Int, liveVolume: Double?, liveDelayMs: Int?, pcm: String?, outputs: [T18OutputRow] = []) {
        self.outputs = outputs
        self.uid = uid; self.output = output; self.devices = devices; self.sampleRate = sampleRate; self.channels = channels
        self.volume = volume; self.delayMs = delayMs; self.liveVolume = liveVolume; self.liveDelayMs = liveDelayMs; self.pcm = pcm
    }
}
public enum T18AudioChange: Sendable { case volume(Double), delay(Int) }

/// 影院 UI 音量当前实际控制的那一层。快捷菜单/设置页据此如实标注，而不是一律写“系统音量”。
public enum T18VolumeKind: String, Sendable, Equatable {
    /// 当前输出有可写的系统硬件音量：HAL 回读即用户实际听到的音量。
    case systemHardware
    /// 当前输出没有可写硬件音量：由播放器软件音量（mpv）控制。
    case playerSoftware
}

/// 一次 UI 音量回读：百分比 + 控制面。
public struct T18VolumeReading: Sendable, Equatable {
    public let percent: Int
    public let kind: T18VolumeKind
    public init(percent: Int, kind: T18VolumeKind) { self.percent = percent; self.kind = kind }
}

/// The UI-facing system-volume boundary. MTApp owns the CoreAudio/journal implementation and
/// the read-back HUD; M13 only displays and triggers the user's explicit step.
///
/// 新的 MTApp 接线同时注入 `readVolume`/`stepVolume`，让同一个音量键在“硬件音量设备”和
/// “只有播放器软件音量的设备”上都是同一条语义；旧注入式后端（测试/旧接线）没有这两个闭包，
/// 仍按“系统音量”展示，行为不变。
@MainActor public struct T18SystemVolumeBackend {
    public let read: @MainActor () async throws -> Int
    public let step: @MainActor (_ increase: Bool) async throws -> Int
    public let readVolume: (@MainActor () async throws -> T18VolumeReading)?
    public let stepVolume: (@MainActor (_ increase: Bool) async throws -> T18VolumeReading)?
    public init(read: @escaping @MainActor () async throws -> Int,
                step: @escaping @MainActor (_ increase: Bool) async throws -> Int,
                readVolume: (@MainActor () async throws -> T18VolumeReading)? = nil,
                stepVolume: (@MainActor (_ increase: Bool) async throws -> T18VolumeReading)? = nil) {
        self.read = read; self.step = step; self.readVolume = readVolume; self.stepVolume = stepVolume
    }
}
@MainActor public struct T18AudioBackend {
    public let read: () async throws -> T18AudioSnapshot
    public let change: (String, T18AudioChange) async throws -> T18AudioSnapshot
    public let select: ((String, String) async throws -> T18AudioSnapshot)?
    public init(read: @escaping () async throws -> T18AudioSnapshot,
                select: ((String, String) async throws -> T18AudioSnapshot)? = nil,
                change: @escaping (String, T18AudioChange) async throws -> T18AudioSnapshot) {
        self.select = select
        self.read = read; self.change = change
    }
}
