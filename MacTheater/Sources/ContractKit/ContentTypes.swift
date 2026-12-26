// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ContractKit · 文件: ContentTypes.swift · 责任: 媒体条目与播放快照
//
// 冻结契约。字段名不可改（关系 JSON 兼容性）。

import Foundation

public enum MTMediaKind: String, Codable, Sendable {
    case movie, episode, other
}

public enum MTProvider: String, Codable, Sendable {
    case nas, local, staged
}

public enum MTHDRKind: String, Codable, Sendable {
    case none, hdr10, hdr10plus, dv, hlg
}

public struct MTFingerprint: Codable, Sendable, Equatable {
    public let size: Int64
    public let headSha256: String
    public let tailSha256: String

    public init(size: Int64, headSha256: String, tailSha256: String) {
        self.size = size
        self.headSha256 = headSha256
        self.tailSha256 = tailSha256
    }
}

public struct MTVideoInfo: Codable, Sendable {
    public let codec: String
    public let width: Int
    public let height: Int
    public let bitrateBps: Int64
    public let hdr: MTHDRKind

    public init(codec: String, width: Int, height: Int, bitrateBps: Int64, hdr: MTHDRKind) {
        self.codec = codec
        self.width = width
        self.height = height
        self.bitrateBps = bitrateBps
        self.hdr = hdr
    }
}

public struct MTAudioTrack: Codable, Sendable {
    public let index: Int
    public let codec: String
    public let channels: Int
    public let lang: String

    public init(index: Int, codec: String, channels: Int, lang: String) {
        self.index = index
        self.codec = codec
        self.channels = channels
        self.lang = lang
    }
}

public struct MTSubtitleTrack: Codable, Sendable {
    public let index: Int
    public let codec: String
    public let lang: String
    public let external: Bool

    public init(index: Int, codec: String, lang: String, external: Bool) {
        self.index = index
        self.codec = codec
        self.lang = lang
        self.external = external
    }
}

/// 内容条目。`id` 入库时分配，**搬迁后不变**（FR-DL-16）。
public struct MTMediaItem: Codable, Sendable, Identifiable {
    public let id: String
    public var title: String
    public var kind: MTMediaKind
    public var seriesKey: String?
    public var episode: Int?
    public var durationMs: Int64
    public var sizeBytes: Int64
    public var provider: MTProvider
    public var uri: String
    public var fingerprint: MTFingerprint
    public var video: MTVideoInfo?
    public var audio: [MTAudioTrack]
    public var subtitle: [MTSubtitleTrack]
    public var positionMs: Int64
    public var lastPlayedAt: Date?
    public var addedAt: Date

    public init(
        id: String, title: String, kind: MTMediaKind,
        seriesKey: String? = nil, episode: Int? = nil,
        durationMs: Int64 = 0, sizeBytes: Int64, provider: MTProvider,
        uri: String, fingerprint: MTFingerprint, video: MTVideoInfo? = nil,
        audio: [MTAudioTrack] = [], subtitle: [MTSubtitleTrack] = [],
        positionMs: Int64 = 0, lastPlayedAt: Date? = nil, addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.seriesKey = seriesKey
        self.episode = episode
        self.durationMs = durationMs
        self.sizeBytes = sizeBytes
        self.provider = provider
        self.uri = uri
        self.fingerprint = fingerprint
        self.video = video
        self.audio = audio
        self.subtitle = subtitle
        self.positionMs = positionMs
        self.lastPlayedAt = lastPlayedAt
        self.addedAt = addedAt
    }
}

public enum MTPlaybackPhase: String, Codable, Sendable {
    case idle, loading, playing, paused, buffering, ended, failed
}

public enum MTCacheMode: String, Codable, Sendable {
    case a = "A"
    case b = "B"
    case c = "C"
}

/// 播放快照。播放器只负责采集，**R 值判定由 M04 做**。
public struct MTPlaybackSnapshot: Codable, Sendable {
    public let itemId: String
    public let phase: MTPlaybackPhase
    public let positionMs: Int64
    public let durationMs: Int64
    public let bufferAheadMs: Int64
    public let throughputBps: Int64
    public let consumeRateBps: Int64
    public let mode: MTCacheMode
    public let audioDeviceId: String?
    public let error: MTError?

    public init(
        itemId: String, phase: MTPlaybackPhase, positionMs: Int64, durationMs: Int64,
        bufferAheadMs: Int64 = 0, throughputBps: Int64 = 0, consumeRateBps: Int64 = 0,
        mode: MTCacheMode = .a, audioDeviceId: String? = nil, error: MTError? = nil
    ) {
        self.itemId = itemId
        self.phase = phase
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.bufferAheadMs = bufferAheadMs
        self.throughputBps = throughputBps
        self.consumeRateBps = consumeRateBps
        self.mode = mode
        self.audioDeviceId = audioDeviceId
        self.error = error
    }
}
