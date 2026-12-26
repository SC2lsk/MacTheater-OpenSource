// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 影院页面的宿主接线入口
import CoreKit

/// 一页一对。宿主在主线程把 `surface` 挂到页面并布局，再向 `player` 提交打开请求。
/// 离页时先等待 `player.stopAndCapture()` 保存位置，或 `detach()` 丢弃位置，然后拆视图。
@MainActor public struct CinemaPlayback {
    public let surface: CinemaVideoSurface
    public let player: PlayerService

    public init(nasClient: MTServiceClient = .init(endpoint: .nas, maxRetries: 0),
                audio: (any CinemaMixProviding)? = nil) throws {
        let surface = try CinemaVideoSurface.make()
        self.surface = surface
        self.player = PlayerService(cinemaSurface: surface, nasClient: nasClient, audio: audio)
    }

    /// 结束当前会话并等待释放。不会自动卸载宿主视图；同一页面可再次打开。
    public func detach() async { await player.detach() }
}
