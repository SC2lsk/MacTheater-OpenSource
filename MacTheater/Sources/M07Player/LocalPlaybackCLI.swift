// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 文件: LocalPlaybackCLI.swift · 责任: 本地首播 AppKit 验收入口
#if canImport(CMpv)
import AppKit
import ContractKit
import Foundation

/// 仅供 `--role ui --play-file` 使用，不接管正式播放页。
public enum LocalPlaybackCLI {
    /// 使用真实的 libmpv 窗口和默认音频输出播放一个本地路径。
    /// - Parameter path: 绝对路径或相对当前目录的路径。
    /// - Returns: 正常结束 0，打开或解码失败 1。不向调用方抛错。
    /// - Note: 主线程独占 AppKit；不会写系统设置或访问 M05/M06。
    @MainActor public static func run(path: String) -> Int32 {
        let app = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "MacTheater"
        window.isReleasedWhenClosed = false
        let video = NSView(frame: window.contentView?.bounds ?? .zero)
        window.contentView = video
        window.center()
        let handle = Int64(Int(bitPattern: Unmanaged.passUnretained(video).toOpaque()))
        let player = PlayerService(windowID: handle)
        let coordinator = LocalPlaybackWindow(player: player)
        window.delegate = coordinator
        app.delegate = coordinator
        app.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        app.activate()

        let url = URL(fileURLWithPath: path)
        let item = MTMediaItem(id: UUID().uuidString, title: "", kind: .other, sizeBytes: 0,
                               provider: .local, uri: url.absoluteString,
                               fingerprint: MTFingerprint(size: 0, headSha256: "", tailSha256: ""))
        let source = player.updates()
        Task {
            guard !coordinator.isFinishing else { return }
            do {
                try await player.open(item: item, startAtMs: 0)
                var logged = false
                for await snapshot in source {
                    if coordinator.isFinishing { return }
                    if !logged, snapshot.phase == .playing {
                        logged = true
                        let selected = await player.outputDiagnostics()
                        let info = selected.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                        coordinator.report("m07.local.playing \(info)")
                    }
                    if snapshot.phase == .ended { await coordinator.finish(0); return }
                    if let error = snapshot.error {
                        coordinator.report("m07.local.failed \(error.code) \(error.message) \(error.detail ?? "")")
                        await coordinator.finish(1); return
                    }
                }
            } catch {
                coordinator.report("m07.local.failed \(error.localizedDescription)")
                await coordinator.finish(1)
            }
        }
        withExtendedLifetime((coordinator, window, video)) { app.run() }
        window.delegate = nil
        app.delegate = nil
        window.orderOut(nil)
        return coordinator.status
    }
}

@MainActor private final class LocalPlaybackWindow: NSObject, NSWindowDelegate, NSApplicationDelegate {
    let player: PlayerService
    var status: Int32 = 0
    var isFinishing = false

    init(player: PlayerService) { self.player = player }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { await finish(0) }
        // 先终止 libmpv；嵌入视图仍须存活和可用。
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { await finish(0) }
        return .terminateCancel
    }

    func report(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    func finish(_ code: Int32) async {
        guard !isFinishing else { return }
        isFinishing = true
        status = code
        await player.stop()
        let app = NSApplication.shared
        app.stop(nil)
        // stop() 只在 AppKit 消化下一事件时结束 run()。
        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                         timestamp: 0, windowNumber: 0, context: nil, subtype: 0,
                                         data1: 0, data2: 0) { app.postEvent(wake, atStart: true) }
    }
}
#endif
