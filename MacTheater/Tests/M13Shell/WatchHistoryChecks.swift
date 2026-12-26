// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: WatchHistoryChecks.swift · 责任: 观看记录：设置开关控制首页卡片、按文件夹去重、打开所在文件夹并定位但不播放
import AppKit
import SwiftUI
import ContractKit
import CoreKit

@MainActor enum WatchHistoryChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func require(_ ok: Bool, _ text: String) throws { if !ok { throw Failure(description: text) } }
    private static func until(_ text: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            if ContinuousClock.now > deadline { throw Failure(description: "timeout: " + text) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// MT_WATCH_HISTORY_RENDER=<dir>: also write offscreen PNGs of the home card and history page for review.
    private static func render(_ session: ShellPageSession, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["MT_WATCH_HISTORY_RENDER"] else { return }
        let r = ImageRenderer(content: ShellSessionView(session: session).frame(width: 1920, height: 1080)); r.scale = 1
        guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { throw Failure(description: "render \(name)") }
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    static let root = "smb://nas/films", show = "smb://nas/films/%E5%89%A7%E9%9B%86"
    private static func entry(_ name: String, in dir: String, dir isDir: Bool = false) -> MTBrowseEntry {
        let path = dir + "/" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? name)
        return .init(name: name, path: path, localPath: "", sizeBytes: 10, mtime: Date(timeIntervalSince1970: 1_700_000_000),
                     isDir: isDir, readable: true, writable: false)
    }
    private static let tree: [String: [MTBrowseEntry]] = [
        root: [entry("剧集", in: root, dir: true), entry("movie.mkv", in: root)],
        show: [entry("E01.mkv", in: show), entry("E02.mkv", in: show), entry("E03.mkv", in: show)],
    ]
    private static func makePage() -> MTFilePage {
        MTFilePage(rootURI: root, shareName: "films", videoView: NSView(), player: NullPlayback(),
                   browse: { tree[$0] ?? [] },
                   resolve: { uri, size, _ in .init(id: uri, title: uri, kind: .movie, durationMs: 60_000, sizeBytes: size, provider: .nas, uri: uri,
                                                     fingerprint: .init(size: size, headSha256: "a", tailSha256: "b")) },
                   save: { _ in }, pauseAndCapture: { nil }, stopAndCapture: { nil },
                   subscribe: { AsyncThrowingStream { _ in } }, confirm: { ["films"] }, forward: { _ in })
    }

    static func run() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mt-watch-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = CinemaWatchHistory(fileURL: file)
        var opened = 0
        let s = ShellPageSession(makeRoot: { _ in
            MTServerRootPage(title: "smb://nas/", shares: ["films"], historyIdentifier: { $0 }, existingGrantLabel: { $0 }) { _ in opened += 1; return makePage() }
        }, webLinks: CinemaWebLinks(fileURL: nil), watchHistory: store, makeFiles: { _ in nil })
        s.openNAS = {}
        let settings = T18ShellModel(defaults: nil); settings.watchHistory = store
        let workspace = CinemaWorkspace(settings: settings, exit: T19ExitFlow {}); s.installWorkspace(workspace)

        // 1. 默认关闭：首页没有卡片；在正式设置 → 显示里打开后出现，关闭后消失。
        try require(!store.enabled && !s.homeSlots.contains(.history), "default off, no card")
        settings.openSettings()
        settings.choices.first { $0.id == "section-\(T18Section.display.rawValue)" }?.action()
        guard let toggle = settings.choices.first(where: { $0.id == "watch-history" }) else { throw Failure(description: "toggle missing in Settings → Display") }
        try require(toggle.title.hasSuffix("关"), "toggle shows off")
        toggle.action()
        try require(store.enabled && s.homeSlots == [.nas, .browser, .localFiles, .downloads, .phone, .history], "card shown when on: \(s.homeSlots)")
        try require(settings.choices.first { $0.id == "watch-history" }?.title.hasSuffix("开") == true, "toggle shows on")
        settings.choices.first { $0.id == "watch-history" }?.action()
        try require(!store.enabled && !s.homeSlots.contains(.history), "card hidden when off")
        store.record(share: "films", chain: [.init(id: root, title: "films")], fileID: root + "/x", fileTitle: "x")
        try require(store.entries.isEmpty, "nothing recorded while off")
        settings.choices.first { $0.id == "watch-history" }?.action()
        settings.goBack(); settings.goBack(); try require(settings.page == .none, "settings closed")
        print("PASS settings toggle shows/hides the home card; off records nothing")

        // 2. 真实文件页播放：同一文件夹连续观看只保留最近一集，不同文件夹各一条。
        s.activateHome(0)
        try require(s.serverRoot != nil, "server root")
        s.chooseShare(0); try await until("share opened") { s.files != nil }
        guard let page = s.files else { return }
        let slice = page.slice
        try await until("root rows") { slice.canChoose(slice.browser.selected) }
        slice.choose(rowID: entry("剧集", in: root, dir: true).path)
        try await until("show rows") { slice.browser.directoryID == show && slice.canChoose(slice.browser.selected) }
        for name in ["E01.mkv", "E02.mkv"] {
            slice.choose(rowID: entry(name, in: show).path)
            try await until("playing \(name)") { slice.presented != nil }
            await slice.leavePlayer()
        }
        try require(store.entries.count == 1 && store.entries[0].fileTitle == "E02.mkv" && store.entries[0].folderID == show,
                    "same folder keeps latest only: \(store.entries.map(\.fileTitle))")
        slice.browser.back(); try await until("root again") { slice.browser.directoryID == root && slice.canChoose(slice.browser.selected) }
        slice.choose(rowID: entry("movie.mkv", in: root).path)
        try await until("playing movie") { slice.presented != nil }
        await slice.leavePlayer()
        try require(store.entries.map(\.fileTitle) == ["movie.mkv", "E02.mkv"], "per-folder, newest first: \(store.entries.map(\.fileTitle))")
        try require(store.entries[1].chain.count == 2 && store.entries[1].chain.last?.title == "剧集", "chain recorded")
        try require(store.entries[1].share == "films" && store.entries[1].location == "films / 剧集", "location \(store.entries[1].location)")
        print("PASS records per folder; consecutive episodes in one folder keep only the latest")

        // 3. 观看记录页：选中后打开所在文件夹，焦点在那一集，不播放；返回上一级时焦点在该文件夹。
        await s.returnHome(); try require(s.showingHome && s.files == nil, "home")
        s.focusHome(5); try render(s, "home-with-history-card")
        s.activateHome(5); try require(s.history != nil && !s.showingHome, "history page opened")
        try render(s, "history-page")
        try require(workspace.guideItems.contains { $0.1 == "打开所在文件夹" }, "guide bar")
        _ = await s.handle(.move(.down)); try require(s.history?.selection == 1, "move down")
        let opensBefore = opened
        _ = await s.handle(.confirm)
        try await until("folder restored") { s.files != nil }
        guard let restored = s.files else { return }
        try require(s.history == nil && opened == opensBefore + 1, "history replaced by file page")
        try await until("focused episode") { restored.slice.browser.directoryID == show && restored.slice.browser.selected?.title == "E02.mkv" }
        try require(restored.slice.presented == nil, "located, not playing")
        _ = await s.handle(.back)
        try await until("parent focus") { restored.slice.browser.directoryID == root && restored.slice.browser.selected?.title == "剧集" }
        print("PASS history opens the containing folder and focuses the episode without playing")

        // 4. 返回键离开观看记录页；记录写盘后可重新读回。
        await s.returnHome(); s.activateHome(2); _ = await s.handle(.back)
        try require(s.history == nil && s.showingHome, "back leaves history page")
        let reloaded = CinemaWatchHistory(fileURL: file)
        try require(reloaded.enabled && reloaded.entries.map(\.fileTitle) == ["movie.mkv", "E02.mkv"], "persisted")
        await s.finish()
        print("PASS history page back returns home; records persist across launches")
    }
}
