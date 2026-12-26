// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: LocalDownloadChecks.swift · 责任: 首页新增卡片、快捷授权动作与下载页输入路由的隔离检查
import AppKit
import ContractKit
import CoreKit
import Foundation
import SwiftUI

@MainActor enum LocalDownloadChecks {
    private struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }
    private static func require(_ ok: Bool, _ text: String) throws { if !ok { throw Failure(description: text) } }
    private static func until(_ text: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            if ContinuousClock.now > deadline { throw Failure(description: "timeout: " + text) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor private final class FakeAccess: MTLocalFileAccessControlling {
        var grants: [MTLocalFileGrant] = []
        var allCalls: [MTLocalFileMode] = []
        func grantAll(_ mode: MTLocalFileMode) throws {
            allCalls.append(mode)
            grants = [.init(path: "/", mode: mode, grantedAt: Date())]
        }
        func grant(path: String, mode: MTLocalFileMode) throws {
            grants = [.init(path: path, mode: mode, grantedAt: Date())]
        }
        func revoke(path: String) throws { grants.removeAll { $0.path == path } }
        func canRead(_ path: String) -> Bool {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return grants.contains {
                let granted = URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path
                return granted == "/" || resolved == granted || resolved.hasPrefix(granted + "/")
            }
        }
        func canWrite(_ path: String) -> Bool { grants.contains { $0.mode == .readWrite } }
        func reload() {}
    }

    @MainActor private final class FakeDownloads: MTDownloadControlling {
        var onChange: (() -> Void)?
        var downloadDirectory = "/tmp/MacTheater-Test"
        var rows: [MTDownloadTaskView] = []
        var calls: [String] = []
        var imported: [Data] = []
        var failImport = false
        var removeCompletedSeedFiles = false
        var managedRoot: URL?
        func setRemoveCompletedSeedFiles(_ enabled: Bool) {
            calls.append("cleanup:" + String(enabled))
            removeCompletedSeedFiles = enabled
        }
        func addManagedTorrentFile(_ url: URL) async throws {
            guard url.deletingLastPathComponent().path == managedRoot?.path else { throw Failure(description: "not managed") }
            if failImport { throw Failure(description: "invalid seed") }
            calls.append("managed:" + url.lastPathComponent)
        }
        func setDownloadDirectory(_ path: String) async throws { calls.append("dir:" + path); downloadDirectory = path }
        func snapshot() -> [MTDownloadTaskView] { rows }
        func start() async { calls.append("start") }
        func stop() async { calls.append("stop") }
        func refresh() async {}
        func pause(id: String) async { calls.append("pause:" + id) }
        func resume(id: String) async { calls.append("resume:" + id) }
        func remove(id: String, deleteFiles: Bool) async { calls.append("remove:" + id + ":" + String(deleteFiles)) }
        func addTorrentFile(_ url: URL) async throws { calls.append("file:" + url.lastPathComponent) }
        func addTorrentData(_ data: Data, name: String) async throws {
            if failImport { throw Failure(description: "invalid seed") }
            calls.append("data:" + name); imported.append(data)
        }
        func addMagnet(_ text: String) async throws { calls.append("magnet:" + text) }
        func setPausedAll(_ paused: Bool) async { calls.append("all:" + String(paused)) }
    }

    private static func makePage() -> MTFilePage {
        MTFilePage(rootURI: "local://", shareName: "", videoView: NSView(), player: NullPlayback(),
                   browse: { _ in [] }, resolve: { _, _, _ in
                       .init(id: "local.test", title: "test", kind: .movie, sizeBytes: 1,
                             provider: .local, uri: "file:///tmp/test.mkv",
                             fingerprint: .init(size: 1, headSha256: "", tailSha256: ""))
                   }, save: { _ in }, pauseAndCapture: { nil }, stopAndCapture: { nil },
                   subscribe: { AsyncThrowingStream { _ in } }, confirm: { [] }, forward: { _ in },
                   local: true, title: "本地文件", localPermit: { _ in true })
    }

    static func run() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mt-local-download-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let links = CinemaWebLinks(fileURL: nil), history = CinemaWatchHistory(fileURL: file)
        let access = FakeAccess()
        let fm = FileManager.default
        // macOS Foundation preserves the /var alias; the no-link browser root uses the real path.
        let temp = fm.temporaryDirectory.path
        let physicalTemp = URL(fileURLWithPath: temp.hasPrefix("/var/") ? "/private" + temp : temp, isDirectory: true)
        let pickerRoot = physicalTemp.appendingPathComponent("mt-seed-picker-\(UUID().uuidString)", isDirectory: true)
        let granted = pickerRoot.appendingPathComponent("granted", isDirectory: true)
        let nested = granted.appendingPathComponent("nested", isDirectory: true)
        let browser = pickerRoot.appendingPathComponent("browser", isDirectory: true)
        let browserNested = browser.appendingPathComponent("private-subfolder", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: pickerRoot) }
        try fm.createDirectory(at: browserNested, withIntermediateDirectories: true)
        let seed = Data("synthetic seed".utf8)
        let outside = pickerRoot.appendingPathComponent("outside.torrent")
        let browserSeed = browser.appendingPathComponent("web.torrent")
        try seed.write(to: outside)
        try seed.write(to: browserSeed)
        let tied = browser.appendingPathComponent("A-seed.TORRENT")
        let older = browser.appendingPathComponent("0-old.torrent")
        let newest = browser.appendingPathComponent("Z-newest.torrent")
        for url in [tied, older, newest] { try seed.write(to: url) }
        for (url, time) in [(older, 100.0), (tied, 200.0), (browserSeed, 200.0), (newest, 300.0)] {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
        }
        try seed.write(to: browser.appendingPathComponent("movie.mp4"))
        try seed.write(to: nested.appendingPathComponent("valid.TORRENT"))
        try seed.write(to: granted.appendingPathComponent(".hidden.torrent"))
        try fm.createSymbolicLink(at: granted.appendingPathComponent("escape.torrent"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: browser.appendingPathComponent("escape.torrent"), withDestinationURL: outside)
        try fm.linkItem(at: outside, to: browser.appendingPathComponent("hardlink.torrent"))
        try access.grant(path: granted.path, mode: .readOnly)
        let downloads = FakeDownloads()
        downloads.managedRoot = browser
        downloads.rows = [.init(id: "t1", name: "测试任务", progress: 0.25, sizeBytes: 4_000,
                                downloadedBytes: 1_000, rateBytesPerSecond: 500, stateText: "下载中",
                                isActive: true, isPaused: false, isSeeding: false, isFinished: false)]
        var browserEvents: [String] = []
        let session = ShellPageSession(webLinks: links, watchHistory: history,
                                       makeLocalFiles: { _ in makePage() },
                                       makeDownloads: { CinemaDownloadsPage(control: downloads, torrentAccess: access, browserDirectory: browser) },
                                       makeFiles: { _ in nil })
        let settings = T18ShellModel(defaults: nil)
        settings.localFiles = access
        let workspace = CinemaWorkspace(settings: settings, exit: T19ExitFlow {})
        session.installWorkspace(workspace)
        try require(Array(session.homeSlots.prefix(5)) == [.nas, .browser, .localFiles, .downloads, .phone],
                    "home cards: \(session.homeSlots)")

        session.makeBrowser = { _, onExit in
            MTBrowserPage(view: AnyView(EmptyView()), handle: { event in
                if case .confirm = event { browserEvents.append("confirm") }
                if case .back = event { onExit() }
                return true
            }, shutdown: {})
        }
        session.activateHome(1)
        try require(session.browser != nil, "browser route opened")
        _ = await workspace.input(.confirmDown)
        try require(browserEvents.count == 1, "browser confirms on down")
        _ = await workspace.input(.confirmDown)
        _ = await workspace.input(.confirmUp)
        try require(browserEvents.count == 1, "duplicate down and release do not repeat confirmation")
        _ = await workspace.input(.confirmDown)
        _ = await workspace.input(.confirmUp)
        try require(browserEvents.count == 2, "second press remains independent")
        _ = await session.handle(.back)
        try await until("browser closed") { session.browser == nil && session.showingHome }
        print("PASS browser confirms on press, not release; no held-button repeat")

        // 1006.28: 浏览器快捷菜单「禁用 B 键后退」是会话内临时开关；M13 只负责显示状态并把
        // 切换命令转给浏览器页，真正的 B 键拦截在 M08。
        var backLocked = false
        var backLockCommands = 0
        session.makeBrowser = { _, onExit in
            backLocked = false // 新打开的浏览器会话默认允许 B 后退
            return MTBrowserPage(view: AnyView(EmptyView()), handle: { event in
                if case .back = event {
                    if backLocked { return true }
                    onExit()
                }
                return true
            }, command: { command in
                if command == .toggleBackButton {
                    backLockCommands += 1
                    backLocked.toggle()
                }
            }, canGoBack: { true }, isBackButtonDisabled: { backLocked }, shutdown: {})
        }
        session.activateHome(1)
        try require(session.browser != nil, "browser route reopened for B-back lock check")
        _ = workspace.toggleQuickMenu()
        // 一级：第一行是「打开网址/搜索」，下一行是浏览器场景卡片。
        _ = await session.handle(.move(.down))
        _ = await session.handle(.confirm)
        try require(workspace.quickLevel == .browser, "quick level: \(workspace.quickLevel)")
        // 浏览器二级：上一页（有历史所以可用）→「禁用 B 键后退」。
        _ = await session.handle(.move(.down))
        try require(workspace.quickSelection == .item(.webBackLock),
                    "selection: \(String(describing: workspace.quickSelection))")
        let enabledRow = workspace.quickMenuRows.first { $0.row == .item(.webBackLock) }
        try require(enabledRow?.icon == "lock.open", "B back enabled shows open lock")
        _ = await session.handle(.confirm)
        try require(backLockCommands == 1 && backLocked, "toggle command reached the browser page")
        let disabledRow = workspace.quickMenuRows.first { $0.row == .item(.webBackLock) }
        try require(disabledRow?.icon == "lock.fill", "B back disabled shows closed lock")
        try require(disabledRow?.title != enabledRow?.title, "row title reflects the session state")
        try require(!workspace.quickMenuNotes.isEmpty, "menu explains the temporary lock")
        _ = await session.handle(.confirm)
        try require(backLockCommands == 2 && !backLocked, "choosing the row again restores B back")
        _ = workspace.toggleQuickMenu()
        _ = await session.handle(.back)
        try await until("browser closed after re-enabling B back") { session.browser == nil && session.showingHome }
        session.activateHome(1)
        try require(session.browser?.isBackButtonDisabled() == false,
                    "reopened browser starts with B back enabled")
        _ = workspace.toggleQuickMenu()
        _ = await session.handle(.menu)
        // Leave the browser route (B back is enabled again) so the following home-card checks
        // start from the home screen.
        _ = await session.handle(.back)
        try await until("browser closed after re-enabling B back") { session.browser == nil && session.showingHome }
        print("PASS browser quick menu disables B back for this session only and resets on reopen")

        // Local file card opens the injected page; back returns to home.
        session.activateHome(2)
        try require(session.files != nil && !session.showingHome, "local page opened")
        _ = await session.handle(.back)
        try await until("local page closed") { session.files == nil && session.showingHome }
        print("PASS local file home card opens an injected local page and returns home")

        // Download card opens the task page; confirm toggles pause; left/right changes action; back closes.
        session.activateHome(3)
        try require(session.downloads != nil && !session.showingHome, "downloads page opened")
        try await until("downloads start") { downloads.calls.contains("start") }
        let earlier = downloads.rows[0]
        let fresh = MTDownloadTaskView(id: "new", name: "最新", progress: 0, sizeBytes: 1, downloadedBytes: 0,
                                       rateBytesPerSecond: 0, stateText: "等待", isActive: false, isPaused: false,
                                       isSeeding: false, isFinished: false)
        downloads.rows = [fresh, earlier]
        downloads.onChange?()
        try require(session.downloads?.selection == 1 && session.downloads?.selectedRow?.id == earlier.id,
                    "a newer task inserting above selection must not retarget destructive actions")
        _ = await session.handle(.confirm)
        try await until("pause call") { downloads.calls.contains("pause:t1") }
        _ = await session.handle(.move(.right))
        _ = await session.handle(.confirm)
        try await until("remove call") { downloads.calls.contains("remove:t1:false") }
        _ = await session.handle(.move(.right))
        _ = await session.handle(.confirm)
        guard let page = session.downloads else { throw Failure(description: "missing downloads page") }
        try require(page.torrentPicker?.directory?.url.path == browser.path && page.torrentPicker?.directory?.managed == true,
                    "default lands in the managed Torrents folder")
        try require(page.torrentPicker?.rows.map(\.title) == ["Z-newest.torrent", "A-seed.TORRENT", "web.torrent", "0-old.torrent"],
                    "newest-first with stable filename tie break, excluding subfolder/ordinary/bad links")
        try require(page.torrentPicker?.selected?.title == "Z-newest.torrent", "first focus selects newest seed")
        _ = await session.handle(.back)
        try require(page.torrentPicker?.rows.map(\.title) == ["浏览器种子 · Torrents", "granted"], "B opens authorized source list")
        _ = await session.handle(.move(.down))
        _ = await session.handle(.confirm)
        try require(page.torrentPicker?.rows.map(\.title) == ["nested"], "ignore hidden, non-seed and escaping links")
        _ = await session.handle(.confirm)
        try require(page.torrentPicker?.rows.map(\.title) == ["valid.TORRENT"], "case-insensitive suffix")
        _ = await session.handle(.back)
        try require(page.torrentPicker?.selected?.title == "nested", "back restores parent focus")
        _ = await session.handle(.back)
        try require(page.torrentPicker?.selected?.title == "granted", "back restores source focus")
        _ = await session.handle(.back)
        try require(page.torrentPicker == nil && session.downloads != nil && downloads.imported.isEmpty,
                    "back cancels selection without exiting or adding")

        _ = await session.handle(.confirm)
        downloads.failImport = true
        _ = await session.handle(.confirm)
        try require(page.message?.contains("invalid seed") == true && page.torrentPicker != nil && downloads.imported.isEmpty,
                    "failed managed import stays in picker")
        downloads.failImport = false
        _ = await session.handle(.confirm)
        try require(page.torrentPicker == nil && downloads.imported.isEmpty && downloads.calls.contains("managed:Z-newest.torrent"),
                    "managed confirm uses tracked import and returns to tasks")
        try require(fm.fileExists(atPath: newest.path), "adding a task does not delete the seed")

        _ = await session.handle(.confirm)
        _ = await session.handle(.back)
        _ = await session.handle(.move(.down))
        _ = await session.handle(.confirm)
        _ = await session.handle(.confirm)
        // Replace a manually authorized entry after enumeration: descriptor read must refuse it.
        let manualSeed = nested.appendingPathComponent("valid.TORRENT")
        let saved = nested.appendingPathComponent("saved")
        try fm.moveItem(at: manualSeed, to: saved)
        try fm.createSymbolicLink(at: manualSeed, withDestinationURL: outside)
        _ = await session.handle(.confirm)
        try require(page.message?.hasPrefix("未完成") == true && page.torrentPicker != nil && downloads.imported.isEmpty,
                    "changed-to-symlink seed rejected and picker remains open")
        try fm.removeItem(at: manualSeed)
        try fm.moveItem(at: saved, to: manualSeed)
        _ = await session.handle(.confirm)
        try require(page.torrentPicker == nil && downloads.imported == [seed] && downloads.calls.contains("data:valid.TORRENT"),
                    "authorized external seed retains safe Data import instead of managed cleanup")

        _ = await session.handle(.move(.right))
        _ = await session.handle(.confirm)
        try require(page.settingsOpen && !page.removeCompletedSeedFiles, "settings starts with cleanup off")
        _ = await session.handle(.confirm)
        try require(page.settingsOpen && page.removeCompletedSeedFiles && downloads.calls.contains("cleanup:true"), "A toggles persisted adapter value")
        _ = await session.handle(.move(.down))
        _ = await session.handle(.confirm)
        try require(!page.settingsOpen && session.downloads != nil, "settings return row keeps task page open")
        _ = await session.handle(.confirm)
        try require(page.settingsOpen && page.removeCompletedSeedFiles, "reopening reflects persisted setting")
        _ = await session.handle(.back)
        try require(!page.settingsOpen && session.downloads != nil, "B exits settings only")
        _ = await session.handle(.back)
        try await until("downloads closed") { session.downloads == nil && session.showingHome }
        try await until("downloads stop") { downloads.calls.contains("stop") }
        print("PASS BT controller defaults to newest managed seeds, backs out to authorized sources, and persists cleanup settings")

        let missing = pickerRoot.appendingPathComponent("never-created", isDirectory: true)
        let isolated = CinemaDownloadsPage(control: downloads, torrentAccess: FakeAccess(), browserDirectory: missing)
        _ = await isolated.handle(.move(.right))
        _ = await isolated.handle(.move(.right))
        _ = await isolated.handle(.confirm)
        try require(isolated.torrentPicker?.directory?.url == missing && isolated.torrentPicker?.rows.isEmpty == true,
                    "first use still lands in the empty managed directory; does not create anything")
        try require(!fm.fileExists(atPath: missing.path), "picker never creates directories")
        _ = await isolated.handle(.back)
        try require(isolated.torrentPicker?.directory == nil && isolated.torrentPicker?.rows.count == 1,
                    "empty fixed folder can return to sources without broad authorization")
        _ = await isolated.handle(.back)
        try require(isolated.torrentPicker == nil, "empty picker is not a dead end")

        // Quick menu: local-file grants moved to normal settings.
        _ = workspace.toggleQuickMenu()
        try require(workspace.quickOpen, "quick menu open")
        let titles = workspace.quickMenuRows.map(\.title)
        try require(!titles.contains(where: { $0.contains("一键授权全部本地文件") }), "local grants removed from quick menu: \(titles)")

        workspace.quickBack()

        // Normal settings: local-file section owns the read-only/read-write actions.
        settings.openSettings()
        try require(settings.page == .settings && settings.section == nil, "settings root")
        for _ in 0..<3 { _ = settings.handle(.move(.down)) }
        _ = settings.handle(.confirm)
        try require(settings.section == T18Section.local, "local settings section")
        let localTitles = settings.choices.map(\.title)
        try require(localTitles.contains("全部本地文件：只读"), "settings read-only: \(localTitles)")
        try require(localTitles.contains("全部本地文件：读写"), "settings read-write: \(localTitles)")
        _ = settings.handle(.confirm)
        try require(access.allCalls == [.readOnly], "settings read-only grant: \(access.allCalls)")
        _ = settings.handle(.move(.down))
        _ = settings.handle(.confirm)
        try require(access.allCalls == [.readOnly, .readWrite], "settings read-write grant: \(access.allCalls)")
        print("PASS settings local-file section grants read-only and read-write")

        await session.finish()
    }
}
