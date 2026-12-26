// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 文件: Strings.swift · 责任: 本地播放提示

enum Strings {
    static let localOnly = "播放来源必须是有效的本地文件或 NAS 媒体 URI"
    static let nasShareUnavailable = "无法唯一定位 NAS 共享"
    static let nasInvalidSource = "NAS 返回的媒体来源无效"
    static let nasDisconnected = "NAS 来源已失效，请重新打开媒体"
    static let invalidMediaID = "媒体 ID 无效"
    static let unreadable = "无法读取本地媒体文件"
    static let engineUnavailable = "无法启动播放引擎"
    static let playbackFailed = "文件无法播放"
    static let engineExited = "播放引擎已退出"
}
