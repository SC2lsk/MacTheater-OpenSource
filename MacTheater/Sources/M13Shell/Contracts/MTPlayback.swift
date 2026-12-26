// Sources/M13Shell/Contracts/MTPlayback.swift —— T09 交付
import ContractKit

/// 外壳 → 播放器。所有方法必须幂等；`open` 在已有播放时先停旧片。
public protocol MTPlaybackControlling: Sendable {
    func open(item: MTMediaItem, startAtMs: Int64) async throws
    func play() async
    func pause() async
    func seek(toMs: Int64) async
    func seek(byMs delta: Int64) async
    /// 音量 0…1；由 M07 持久化（R-4），M03 只广播设备切换。
    func setVolume(_ v: Double) async
    func selectAudioTrack(index: Int) async
    /// `nil` = 关闭字幕
    func selectSubtitle(index: Int?) async
    func stop() async
}

/// Optional live mix controls. Return the level actually read back from libmpv (0…1).
public protocol MTCinemaAudioControlling: Sendable {
    func adjustSoftwareVolume(by delta: Double) async -> Double?
    func audioConversionNotice() async -> String?
}

/// A track ID belongs only to one loaded mpv file. Never treat the row index as the ID.
public struct MTCinemaSubtitleTrack: Sendable, Equatable {
    public let id: Int, language: String?, title: String?, external: Bool
    public init(id: Int, language: String?, title: String?, external: Bool) {
        self.id = id; self.language = language; self.title = title; self.external = external
    }
    public var label: String {
        let metadata = [language, title].compactMap { $0 }.joined(separator: " · ")
        return "\(external ? "外挂" : "内嵌")字幕 #\(id)" + (metadata.isEmpty ? "" : " · " + metadata)
    }
}
public struct MTSubtitleState: Sendable, Equatable {
    public let generation: UInt64, tracks: [MTCinemaSubtitleTrack], selectedID: Int?
    public init(generation: UInt64, tracks: [MTCinemaSubtitleTrack], selectedID: Int?) {
        self.generation = generation; self.tracks = tracks; self.selectedID = selectedID
    }
}
public protocol MTSubtitleControlling: Sendable {
    /// nil = no active movie / unreadable track list; [] = confirmed no subtitles.
    func subtitleState() async -> MTSubtitleState?
    /// Returns a read-back snapshot only on success; stale generation and unknown IDs cannot change playback.
    func chooseSubtitle(id: Int?, generation: UInt64) async -> MTSubtitleState?
}

/// Request IDs and actual decoder/hardware readbacks belong to one playing file.
public struct MTVideoDecodeState: Equatable, Sendable {
    public let generation: UInt64
    public let decoders: [String], decoder: String, hardwareModes: [String], hardware: String
    /// Native vd-lavc-threads option (0 = automatic), not a measured worker count.
    public let softwareThreadRequest: Int?
    public let motionInterpolationEnabled: Bool?, motionOutputFPS: Double?, playbackSpeed: Double?
    public let activeDecoder: String?, activeHardware: String?
    public init(generation: UInt64, decoders: [String], decoder: String, hardwareModes: [String], hardware: String,
                activeDecoder: String?, activeHardware: String?, softwareThreadRequest: Int? = nil,
                 motionInterpolationEnabled: Bool? = nil, motionOutputFPS: Double? = nil, playbackSpeed: Double? = nil) {
        self.playbackSpeed = playbackSpeed
        self.motionInterpolationEnabled = motionInterpolationEnabled; self.motionOutputFPS = motionOutputFPS
        self.softwareThreadRequest = softwareThreadRequest
        self.generation = generation; self.decoders = decoders; self.decoder = decoder
        self.hardwareModes = hardwareModes; self.hardware = hardware
        self.activeDecoder = activeDecoder; self.activeHardware = activeHardware
    }
}
public protocol MTVideoDecodeControlling: Sendable {
    func videoDecodeState() async -> MTVideoDecodeState?
    func chooseVideoDecode(decoder: String, hardware: String, generation: UInt64) async -> MTVideoDecodeState?
    func chooseMotionInterpolation(enabled: Bool, generation: UInt64) async -> MTVideoDecodeState?
}
public extension MTVideoDecodeControlling {
    func chooseMotionInterpolation(enabled: Bool, generation: UInt64) async -> MTVideoDecodeState? { nil }
}

/// 播放器 → 外壳。`updates()` 推首帧、进度、缓冲、错误；外壳不轮询。
public protocol MTPlaybackObserving: Sendable {
    var isPlaying: Bool { get }
    var phase: MTPlaybackPhase { get }
    var bufferAheadMs: Int64 { get }
    func updates() -> AsyncStream<MTPlaybackSnapshot>
}
