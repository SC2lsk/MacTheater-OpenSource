// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M06 · 文件: M06Requests.swift · 责任: HTTP 请求/响应 DTO 与上限常量

import Foundation

/// `POST /v1/items/resolve` 请求体。
///
/// 未知 JSON 字段按 Codable 默认行为忽略；`mtime` 由服务层按 ISO 8601 解码。
/// - Note: 纯值类型；服务层校验后才用于身份解析与入库。
struct M06ResolveRequest: Decodable, Sendable {
    /// 原始媒体 URI（`smb://` 或 `file://`），规范化后作为身份键。
    let uri: String
    /// 调用方观察到的内容字节数，必须 ≥ 0。
    let sizeBytes: Int64
    /// 调用方观察到的修改时间；入库前转成毫秒整数参与变化判定。
    let mtime: Date
    /// 可选展示标题；缺省或空白时服务层按 URI 最后一段回退。
    let title: String?
}

/// `PUT /v1/items/{id}/position` 请求体。
///
/// `durationMs` 是契约外的可选增量字段：调用方已知时长时一并上报，用于 98% 归零判定。
struct M06PositionRequest: Decodable, Sendable {
    /// 续播位置（毫秒），必须 ≥ 0 且不超过 `M06Limits.maxTimeMs`。
    let positionMs: Int64
    /// 可选播放总时长（毫秒）；> 0 时视为已知时长并写入条目。
    let durationMs: Int64?
}

/// `PUT /v1/directories/preferences` 请求体（全量替换语义；`nil` 表示清除该项偏好）。
struct M06DirectoryPreferencesRequest: Decodable, Sendable {
    /// 目录 URI；规范化后作为目录偏好键。
    let directory: String
    /// 首选音轨语言；去空白后空串按未设置处理。
    let audioLang: String?
    /// 首选音轨序号，存在时必须在 0...999。
    let audioIndex: Int?
    /// 首选字幕语言；去空白后空串按未设置处理。
    let subtitleLang: String?
    /// 首选字幕序号，存在时必须在 0...999。
    let subtitleIndex: Int?
    /// 字幕开关；`nil` 表示沿用播放器默认策略。
    let subtitleEnabled: Bool?
}

/// `GET/PUT /v1/directories/preferences` 响应体。
///
/// 未知目录返回全 `nil` + `updatedAt` 为 `nil`（HTTP 200），不报错。
/// - Note: 冻结契约之外的 M06 本地类型，不写入 `MTMediaItem`。
struct M06DirectoryPreferences: Codable, Sendable, Equatable {
    /// 规范化目录 URI。
    let directory: String
    /// 首选音轨语言。
    let audioLang: String?
    /// 首选音轨序号。
    let audioIndex: Int?
    /// 首选字幕语言。
    let subtitleLang: String?
    /// 首选字幕序号。
    let subtitleIndex: Int?
    /// 字幕开关。
    let subtitleEnabled: Bool?
    /// 最近一次写入时刻；未知目录为 `nil`。
    let updatedAt: Date?
}

/// M06 请求字段的上限常量。
///
/// 供服务层校验与身份规范化共用，避免各处散落魔数。
/// - Note: 长度均为 UTF-8 字节数；时间上限用于避免 98% 比较的整数溢出。
enum M06Limits {
    /// 媒体 URI 的最大 UTF-8 字节数。
    static let maxURIBytes = 4_096
    /// 标题的最大 UTF-8 字节数。
    static let maxTitleBytes = 512
    /// 音轨/字幕语言标记的最大 UTF-8 字节数。
    static let maxLanguageBytes = 32
    /// 音轨/字幕序号上限（含 999）。
    static let maxTrackIndex = 999
    /// 位置与时长上限（100 天，毫秒）。
    static let maxTimeMs: Int64 = 100 * 24 * 3_600 * 1_000
}
