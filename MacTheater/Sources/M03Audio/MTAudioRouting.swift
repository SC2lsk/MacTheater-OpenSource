// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct MTAudioDevice: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let kind: String
    public let channels: Int
    public let sampleRate: Int
    public let supportsMultiChannel: Bool
    public let supportsHardwareVolume: Bool

    public init(id: String, name: String, kind: String, channels: Int, sampleRate: Int,
                supportsMultiChannel: Bool, supportsHardwareVolume: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.channels = channels
        self.sampleRate = sampleRate
        self.supportsMultiChannel = supportsMultiChannel && kind != "bluetooth" && channels > 2
        self.supportsHardwareVolume = supportsHardwareVolume
    }
}

public struct MTAudioOutputSnapshot: Codable, Sendable, Equatable {
    public let devices: [MTAudioDevice]
    public let defaultDeviceId: String?

    public init(devices: [MTAudioDevice], defaultDeviceId: String?) {
        self.devices = devices
        self.defaultDeviceId = defaultDeviceId
    }
}

public protocol MTAudioOutputSource: Sendable {
    func snapshot() throws -> MTAudioOutputSnapshot
    func changes() throws -> AsyncStream<Void>
}

/// M14 接线适配器：仅在白名单、journal 与回读提交成功后返回。拒绝/失败必须抛错。
/// 目标唯一为 `audio.defaultDevice`（稳定 CoreAudio UID）。不持有写许可时不要注入写者。
public protocol MTAudioDefaultDeviceApplying: Sendable {
    func applyDefaultOutput(deviceId: String) async throws
}

public enum MTAudioChannelMode: String, Sendable, Codable {
    case auto, stereo
}

/// M07 解码输出策略：不使用 passthrough；stereo 时让播放器下混。
public enum MTAudioPCMPolicy: Sendable, Equatable {
    case automatic, stereo
}

/// M07 回报的实测 PCM 输出（而非 HAL 端口标称能力）。
public struct MTAudioPlaybackFormat: Sendable, Equatable {
    public let sampleRate: Int
    public let channels: Int
    public let encoding: String

    public init(sampleRate: Int, channels: Int, encoding: String) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.encoding = encoding
    }
}

public struct MTAudioState: Sendable, Equatable {
    public let current: MTAudioDevice?
    public let devices: [MTAudioDevice]
    public let latencyCompensationMs: Int
    public let degraded: String?
    public let pcmPolicy: MTAudioPCMPolicy
    public let playbackFormat: MTAudioPlaybackFormat?
    public var volumeNotice: String? {
        current?.supportsHardwareVolume == false ? "此设备不支持硬件音量，使用播放器软件音量" : nil
    }
}

public protocol MTAudioRouting: Sendable {
    func state() async -> MTAudioState
    func select(_ deviceId: String) async throws
    func setLatencyCompensation(ms: Int) async
    func updates() -> AsyncStream<MTAudioState>
}

public enum MTAudioRoutingError: Error, LocalizedError, Equatable {
    case unavailableDevice(String), writeUnavailable, busy, readbackMismatch(String), noCurrentDevice

    public var errorDescription: String? {
        switch self {
        case .unavailableDevice(let id): "音频输出不可用：\(id)"
        case .writeUnavailable: "M14 尚未授权切换系统默认输出"
        case .busy: "正在切换音频输出，请稍后重试"
        case .readbackMismatch(let id): "未回读到目标音频输出：\(id)"
        case .noCurrentDevice: "没有当前音频输出"
        }
    }
}
