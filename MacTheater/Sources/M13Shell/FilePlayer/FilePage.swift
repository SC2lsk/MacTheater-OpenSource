// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FilePage.swift · 责任: 把宿主持有的服务和实际视频面接入文件页，不引入 M07 的反向依赖
import AppKit
import Combine
import ContractKit
import SwiftUI

/// 供宿主在显式进入文件页时构造。不创建播放器、系统窗口、网络客户端或挂载路径。
@MainActor public final class MTFilePage {
    let slice: FilePlayerSlice
    let imageReader: ImageReaderController
    private let videoView: NSView
    private let availability: AnyCancellable?
    var view: FilePlayerView {
        FilePlayerView(slice: slice, video: AnyView(FileVideoSurface(surface: videoView)))
    }

    /// - Parameters:
    ///   - rootURI: 经配置选择的 M05 目录 URI，不是本机挂载路径。
    ///   - shareName: M05 配置名；只有订阅后主动确认该名称在线才能浏览或开片。
    ///   - videoView: 专用于本页且地址稳定的宿主视图，须与构造 M07 时使用的 windowID 对应。
    ///   - player: 同一个播放器的控制和订阅接口；updates() 注册后应重放当前快照。
    ///   - browse: 使用规范目录 URI 读出浏览条目（可在适配器中处理分页）。不从 localPath 开片。
    ///   - resolve: 按浏览路径、尺寸和修改时间解析稳定媒体 ID 及续播位置。
    ///   - save: 保存原 ID 的快照。失败须抛出，不能伪装成功。
    ///   - pauseAndCapture: 同一播放器的原子暂停与快照；未起播返回 nil。
    ///   - stopAndCapture: 同一播放器的原子停止与快照。
    ///   - subscribe: 建立完成后才返回；传输失联必须结束/抛错，不能留下沉默流。
    ///   - confirm: 主动查询此刻在线的共享配置名，不能返回订阅前缓存。
    ///   - forward: 按序将有效挂载事件转交给同一播放器。
    ///   - loadImage: 按媒体 URI（FileMediaEntry.path，smb/file URI）读取原始图片字节；由宿主负责定位本机文件。
    ///     读取不在主线程序列化执行，默认实现直接抛 sourceUnavailable（生产装配点必须显式传入）。
    ///   - local: true 表示本机文件页：条目不带共享名，不等 NAS 在线确认；`localPermit` 必须在开片前
    ///     再次核对当前授权（路径可能由宿主外的鼠标事件构造）。
    ///   - title: 文件页标题；本地页使用“本地文件”。
    public init(rootURI: String, shareName: String, videoView: NSView,
                player: any MTPlaybackControlling & MTPlaybackObserving,
                browse: @escaping @MainActor (String) async throws -> [MTBrowseEntry],
                resolve: @escaping @MainActor (String, Int64, Date) async throws -> MTMediaItem,
                save: @escaping @MainActor (MTPlaybackSnapshot) async throws -> Void,
                pauseAndCapture: @escaping @MainActor () async -> MTPlaybackSnapshot?,
                stopAndCapture: @escaping @MainActor () async -> MTPlaybackSnapshot?,
                subscribe: @escaping @MainActor () async throws -> AsyncThrowingStream<MTEvent, Error>,
                confirm: @escaping @MainActor () async throws -> Set<String>,
                forward: @escaping @MainActor (MTEvent) async -> Void,
                loadImage: @escaping @Sendable (String) async throws -> Data = { _ in throw ImageReaderError.sourceUnavailable },
                local: Bool = false, title: String? = nil,
                localPermit: (@MainActor (String) -> Bool)? = nil) {
        let pageTitle = title ?? Strings.FilePlayback.files
        self.videoView = videoView
        let reader = ImageReaderController()
        imageReader = reader
        let browser = FileBrowser(root: rootURI, title: pageTitle, fetch: { uri in
            let entries = try await browse(uri)
            var used = Set<String>()
            return entries.compactMap { entry -> FileBrowserRow? in
                guard entry.readable, !entry.path.isEmpty, used.insert(entry.path).inserted else { return nil }
                if entry.isDir { return .directory(id: entry.path, title: entry.name, mtime: entry.mtime) }
                return .media(FileMediaEntry(id: entry.path, title: entry.name, uri: entry.path,
                                             sizeBytes: entry.sizeBytes, mtime: entry.mtime,
                                             share: local ? nil : shareName))
            }
        })
        let ports = PlaybackPorts(resolve: { try await resolve($0.uri, $0.sizeBytes, $0.mtime) },
                                  updates: { player.updates() }, open: { try await player.open(item: $0, startAtMs: $1) },
                                  pauseAndCapture: pauseAndCapture, play: { await player.play() },
                                  seek: { await player.seek(toMs: $0) }, stopAndCapture: stopAndCapture, save: save)
        slice = FilePlayerSlice(browser: browser, ports: ports, subscribe: subscribe, confirm: confirm, forward: forward,
                                audio: player as? any MTCinemaAudioControlling, subtitles: player as? any MTSubtitleControlling,
                                decode: player as? any MTVideoDecodeControlling,
                                imageReader: reader, loadImage: loadImage, localPermit: localPermit)
        if local {
            // 本机文件不依赖 NAS 在线状态；授权已在 browse 和开片前由宿主核对。
            browser.setAvailable(true)
            availability = nil
        } else {
            // 发布与消费均在主线程。使用 publisher 传入的新集合，而非 willSet 回调中尚未更新的属性。
            availability = slice.nas.$trusted.sink { [weak browser] shares in
                browser?.setAvailable(!shareName.isEmpty && shares.contains(shareName))
            }
        }
    }

    /// 只有文件路由显式进入才建立订阅；重复进入通知不重复获取目录。
    func activate() {
        slice.start()
    }
}

/// SwiftUI 只挂载原视图，不制作替代的播放窗口或把快照伪装成视频。
@MainActor private struct FileVideoSurface: NSViewRepresentable {
    let surface: NSView
    func makeNSView(context: Context) -> NSView { surface }
    func updateNSView(_ nsView: NSView, context: Context) {}
    // 播放器原生视图即便报告片源固有尺寸，也不应在全幅 frame 内只占中央一块。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        guard let w = proposal.width, let h = proposal.height, w.isFinite, h.isFinite else { return nil }
        return CGSize(width: w, height: h)
    }
}
