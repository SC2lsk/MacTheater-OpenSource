// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0 AI 工具补齐：CinemaAutomation 的状态详情脱敏、seek 回读/换片失败、下载匿名序号与回读确认。
// 使用真实 ShellPageSession + 真实 PlaybackCoordinator（NullPlayback 夹具）+ CinemaAutomation。
import AppKit
import ContractKit
import CoreKit
import Foundation
import SwiftUI

/// A real `MTPlaybackControlling` fixture that accepts seek but never reports a new position.
/// Used to prove that a dispatched-but-unconfirmed seek is not reported as success.
private final class StubbornSeekPlayback: MTPlaybackControlling, MTPlaybackObserving, @unchecked Sendable {
    let inner = NullPlayback()
    private let lock = NSLock()
    private var calls = 0
    var seekCalls: Int { lock.withLock { calls } }
    var phase: MTPlaybackPhase { inner.phase }
    var isPlaying: Bool { inner.isPlaying }
    var bufferAheadMs: Int64 { inner.bufferAheadMs }
    func updates() -> AsyncStream<MTPlaybackSnapshot> { inner.updates() }
    func open(item: MTMediaItem, startAtMs: Int64) async throws { try await inner.open(item: item, startAtMs: startAtMs) }
    func play() async { await inner.play() }
    func pause() async { await inner.pause() }
    func seek(toMs: Int64) async { lock.withLock { calls += 1 } }
    func seek(byMs delta: Int64) async { lock.withLock { calls += 1 } }
    func setVolume(_ v: Double) async {}
    func selectAudioTrack(index: Int) async {}
    func selectSubtitle(index: Int?) async {}
    func stop() async { await inner.stop() }
}

@MainActor private final class FakeDownloadControl: MTDownloadControlling {
    var onChange: (() -> Void)?
    var downloadDirectory = "/tmp/mt-aitools"
    var removeCompletedSeedFiles = false
    var rows: [MTDownloadTaskView] = []
    var calls: [String] = []
    var mutation: ((String) -> Void)?
    func snapshot() -> [MTDownloadTaskView] { rows }
    func start() async {}
    func stop() async {}
    func refresh() async {}
    func pause(id: String) async { calls.append("pause:" + id); mutation?(id) }
    func resume(id: String) async { calls.append("resume:" + id); mutation?(id) }
    func remove(id: String, deleteFiles: Bool) async { calls.append("remove:" + id) }
    func addTorrentFile(_ url: URL) async throws { calls.append("addFile") }
    func addManagedTorrentFile(_ url: URL) async throws { calls.append("addManaged") }
    func addTorrentData(_ data: Data, name: String) async throws { calls.append("addData") }
    func addMagnet(_ text: String) async throws { calls.append("addMagnet") }
    func setPausedAll(_ paused: Bool) async { calls.append("all:\(paused)") }
    func setRemoveCompletedSeedFiles(_ enabled: Bool) { removeCompletedSeedFiles = enabled }
    func setDownloadDirectory(_ path: String) async throws { downloadDirectory = path }
}

@MainActor enum AIToolChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func require(_ ok: Bool, _ text: String) throws { if !ok { throw Failure(description: text) } }
    private static func until(_ text: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            if ContinuousClock.now > deadline { throw Failure(description: "timeout: " + text) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private static func expectIssue(_ expected: CinemaAutomation.Issue,
                                    _ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            throw Failure(description: "expected \(expected), got success")
        } catch let issue as CinemaAutomation.Issue {
            if issue != expected { throw Failure(description: "expected \(expected), got \(issue)") }
        }
    }

    // The local file page's permit check requires real file URLs; nothing is opened by the
    // NullPlayback fixture, so these paths never touch disk.
    private static let aURI = "file:///tmp/mt-aitools-movie-a.mkv"
    private static let bURI = "file:///tmp/mt-aitools-movie-b.mkv"
    private static let entries: [MTBrowseEntry] = [aURI, bURI].enumerated().map { index, uri in
        MTBrowseEntry(name: "Movie \(index + 1).mkv", path: uri, localPath: "", sizeBytes: 1_000,
                      mtime: Date(timeIntervalSince1970: 1_700_000_000), isDir: false, readable: true, writable: false)
    }

    private static func makePage(playback: any MTPlaybackControlling & MTPlaybackObserving) -> MTFilePage {
        MTFilePage(rootURI: "local://", shareName: "", videoView: NSView(), player: playback,
                   browse: { _ in entries },
                   resolve: { uri, size, _ in
                       MTMediaItem(id: uri, title: uri, kind: .movie, durationMs: 60_000, sizeBytes: size,
                                   provider: .local, uri: uri,
                                   fingerprint: .init(size: size, headSha256: "a", tailSha256: "b"))
                   },
                   save: { _ in }, pauseAndCapture: { nil }, stopAndCapture: { nil },
                   subscribe: { AsyncThrowingStream { _ in } }, confirm: { [] }, forward: { _ in },
                   local: true, title: "本地文件", localPermit: { _ in true })
    }

    private static func makeSession(_ page: MTFilePage) -> ShellPageSession {
        ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeLocalFiles: { _ in page }, makeFiles: { _ in nil })
    }

    /// Enter the local file page and start the real PlaybackCoordinator with the NullPlayback fixture.
    private static func open(_ session: ShellPageSession, _ page: MTFilePage, index: Int = 0) async throws -> FilePlayerSlice {
        guard let slot = session.homeSlots.firstIndex(of: .localFiles) else { throw Failure(description: "no local-files slot") }
        session.activateHome(slot)
        try await until("local file page opened") { session.files === page }
        let slice = page.slice
        try await until("rows loaded") {
            guard let row = slice.browser.rows.first(where: { $0.id == entries[index].path }) else { return false }
            return slice.canChoose(row)
        }
        slice.choose(rowID: entries[index].path)
        try await until("player playing") {
            slice.presented != nil && slice.playback.mediaID == entries[index].path && slice.playback.phase == .playing
        }
        return slice
    }

    private static func row(_ id: String, paused: Bool = false, active: Bool = true,
                            finished: Bool = false, state: String? = nil) -> MTDownloadTaskView {
        .init(id: id, name: id + "-name", progress: 0.5, sizeBytes: 1_000, downloadedBytes: 500,
              rateBytesPerSecond: active ? 100 : 0, stateText: state ?? (paused ? "已暂停" : "下载中"),
              isActive: active, isPaused: paused, isSeeding: false, isFinished: finished)
    }

    // MARK: - get_app_state details

    static func stateDetailsUseWhitelistAndReportUnknown() async throws {
        let bridge = CinemaAutomation()
        let offline = bridge.appState()
        try require(offline.route == "offline" && !offline.sampled && offline.windowVisible == nil
                    && offline.inputAvailable == nil && offline.keyboardOpen == nil && offline.mediaCleanup == nil,
                    "no session/provider must be unknown: \(offline)")
        let offlineText = bridge.appStateSummary()
        for expected in ["影院页面：offline", "窗口可见：未知", "可输入：未知", "键盘打开：未知", "采样不可用"] {
            try require(offlineText.contains(expected), "offline summary missing \(expected): \(offlineText)")
        }
        let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeFiles: { _ in nil })
        bridge.attach(session)
        try require(bridge.route == "home", "attached route")
        // Mirrors ShellApp's `/api/state` payload plus deliberately sensitive extra keys.
        bridge.setStateProvider {
            #"{"route":"home","windowVisible":true,"inputAvailable":false,"keyboardOpen":true,"mediaCleanup":"done","playing":true,"imageBrowser":false,"positionMs":42000,"path":"/Users/alice/私密/片名.mkv","title":"私密片名","userName":"alice","fileName":"片名.mkv","token":"secret"}"#
        }
        let state = bridge.appState()
        try require(state.route == "home", "route from session")
        try require(state.windowVisible == true && state.inputAvailable == false && state.keyboardOpen == true
                    && state.mediaCleanup == "done" && state.sampled, "whitelisted fields: \(state)")
        let text = bridge.appStateSummary()
        for expected in ["影院页面：home", "窗口可见：是", "可输入：否", "键盘打开：是", "媒体清理：已完成"] {
            try require(text.contains(expected), "summary missing \(expected): \(text)")
        }
        for leaked in ["alice", "私密", "片名", "movie", "/Users", "token", "secret", "path", "title", "positionMs"] {
            try require(!text.contains(leaked), "state summary leaked \(leaked): \(text)")
        }
        // Wrong JSON types are unknown, never truthy numbers or strings.
        bridge.setStateProvider { #"{"windowVisible":1,"inputAvailable":"true","keyboardOpen":true,"mediaCleanup":"bogus","extra":"ignored"}"# }
        let partial = bridge.appState()
        try require(partial.windowVisible == nil && partial.inputAvailable == nil && partial.keyboardOpen == true
                    && partial.mediaCleanup == nil && partial.sampled, "strict boolean types: \(partial)")
        let partialText = bridge.appStateSummary()
        try require(partialText.contains("窗口可见：未知") && partialText.contains("可输入：未知")
                    && partialText.contains("键盘打开：是"), "partial unknown: \(partialText)")
        // Malformed or empty provider payloads stay unknown; the session-derived route is still honest.
        for raw in ["not json", "{}", "[]", "null", "true", "42"] {
            bridge.setStateProvider { raw }
            let unknown = bridge.appState()
            try require(unknown.route == "home" && !unknown.sampled && unknown.windowVisible == nil
                        && unknown.inputAvailable == nil && unknown.keyboardOpen == nil && unknown.mediaCleanup == nil,
                        "malformed state \(raw) must be unknown: \(unknown)")
        }
        await session.finish()
        print("PASS get_app_state: whitelisted route/window/input/keyboard/mediaCleanup, strict bools, unknown without provider, zero path/title/user leak")
    }

    // MARK: - get_playback_state details

    static func playbackDetailsReportVolumeAndMute() async throws {
        let playback = NullPlayback()
        let page = makePage(playback: playback)
        let session = makeSession(page)
        let bridge = CinemaAutomation()
        bridge.attach(session)
        try require(bridge.playback == nil, "no player at home")
        let none = await bridge.playbackSummary()
        try require(none == nil, "no player summary must be nil so the caller keeps its wording")
        _ = try await open(session, page)
        guard let info = bridge.playback, let detail = await bridge.playbackDetail() else { throw Failure(description: "player detail missing") }
        try require(detail.generation == info.generation && detail.phase == "playing" && detail.durationMs == 60_000,
                    "detail baseline: \(detail)")
        try require(detail.volumePercent == nil && detail.muted == nil, "no providers => unknown, not 0/false")
        let unknown = await bridge.playbackSummary() ?? ""
        try require(unknown.contains("播放器：playing，进度 0 / 60 秒") && unknown.contains("音量：未知")
                    && unknown.contains("静音：未知"), "unknown summary: \(unknown)")
        bridge.setPlaybackEnvironment(volume: { 37 }, muted: { true })
        let known = await bridge.playbackSummary() ?? ""
        try require(known.contains("音量：37%") && known.contains("静音：是"), "known summary: \(known)")
        // Out-of-range volume is unknown; a known false mute is still "否" (not missing).
        bridge.setPlaybackEnvironment(volume: { 120 }, muted: { false })
        let clamped = await bridge.playbackSummary() ?? ""
        try require(clamped.contains("音量：未知") && clamped.contains("静音：否"), "invalid volume: \(clamped)")
        bridge.setPlaybackEnvironment(volume: { nil }, muted: { nil })
        let bothUnknown = await bridge.playbackSummary() ?? ""
        try require(bothUnknown.contains("音量：未知") && bothUnknown.contains("静音：未知"), "nil providers: \(bothUnknown)")
        // Summary is built from a fresh readback, not cached state.
        _ = try await bridge.seek(bySeconds: 10, expected: info.generation)
        let after = await bridge.playbackSummary() ?? ""
        try require(after.contains("进度 10 / 60 秒"), "fresh position readback: \(after)")
        await session.finish()
        print("PASS get_playback_state: phase/position/duration plus injected volume percent/mute; absent or invalid reads stay unknown")
    }

    // MARK: - seek_playback

    static func seekUsesBoundGenerationAndReadback() async throws {
        let playback = NullPlayback()
        let page = makePage(playback: playback)
        let session = makeSession(page)
        let bridge = CinemaAutomation()
        bridge.attach(session)
        let slice = try await open(session, page)
        guard let info = bridge.playback else { throw Failure(description: "player missing") }
        let generation = info.generation

        // A different generation is refused before dispatch and never touches the player.
        try await expectIssue(.changed) { _ = try await bridge.seek(bySeconds: 10, expected: UUID()) }
        try require(bridge.playback?.positionMs == 0, "wrong generation must not seek")
        // Runtime bounds are enforced even though CinemaCommand.parse also rejects them.
        try await expectIssue(.unavailable) { _ = try await bridge.seek(bySeconds: 0, expected: generation) }
        try await expectIssue(.unavailable) { _ = try await bridge.seek(bySeconds: 61, expected: generation) }
        try require(bridge.playback?.positionMs == 0, "invalid delta must not seek")

        let receipt = try await bridge.seek(bySeconds: 10, expected: generation)
        try require(receipt.fromMs == 0 && receipt.targetMs == 10_000 && receipt.readbackMs == 10_000
                    && receipt.toleranceMs == 1_000 && receipt.deltaSeconds == 10, "receipt: \(receipt)")
        try require(bridge.playback?.positionMs == 10_000, "position after seek")
        let back = try await bridge.seek(bySeconds: -60, expected: generation)
        try require(back.targetMs == 0 && back.readbackMs == 0, "clamped backward seek: \(back)")
        // At 0 a negative delta clamps to the same position: refused before dispatch, position stays 0.
        try await expectIssue(.unavailable) { _ = try await bridge.seek(bySeconds: -1, expected: generation) }
        try require(bridge.playback?.positionMs == 0, "no-op seek must not move")
        let end = try await bridge.seek(bySeconds: 60, expected: generation)
        try require(end.targetMs == 60_000 && end.readbackMs == 60_000, "clamped forward seek: \(end)")
        try await expectIssue(.unavailable) { _ = try await bridge.seek(bySeconds: 1, expected: generation) }

        // Exit invalidates the bound generation.
        await slice.leavePlayer()
        try await until("player exited") { slice.presented == nil && bridge.playback == nil }
        try await expectIssue(.changed) { _ = try await bridge.seek(bySeconds: 5, expected: generation) }
        // Swap to a second file: same page, new generation; the old generation cannot touch it.
        try await until("rows selectable again") {
            guard let row = slice.browser.rows.first(where: { $0.id == entries[1].path }) else { return false }
            return slice.canChoose(row)
        }
        slice.choose(rowID: entries[1].path)
        try await until("second file playing") {
            slice.playback.mediaID == entries[1].path && slice.playback.phase == .playing
        }
        guard let second = bridge.playback else { throw Failure(description: "second player missing") }
        try require(second.generation != generation, "new file must have a new generation")
        try await expectIssue(.changed) { _ = try await bridge.seek(bySeconds: 5, expected: generation) }
        try require(bridge.playback?.positionMs == 0, "old generation cannot seek the new file")
        await session.finish()
        print("PASS seek_playback: ±60 integer bounds, clamp/no-op, bound generation across exit/swap, readback receipt")
    }

    static func seekReadbackFailureIsNotSuccess() async throws {
        let stubborn = StubbornSeekPlayback()
        let page = makePage(playback: stubborn)
        let session = makeSession(page)
        let bridge = CinemaAutomation(seekTimeout: .milliseconds(250))
        bridge.attach(session)
        _ = try await open(session, page)
        guard let generation = bridge.playback?.generation else { throw Failure(description: "player missing") }
        let started = ContinuousClock.now
        try await expectIssue(.unconfirmed) { _ = try await bridge.seek(bySeconds: 10, expected: generation) }
        try require(ContinuousClock.now - started >= .milliseconds(200), "must wait for the bounded readback window")
        try require(stubborn.seekCalls == 1, "seek dispatched exactly once, got \(stubborn.seekCalls)")
        try require(bridge.playback?.positionMs == 0, "unconfirmed seek must not report or change position")
        // Cancellation during the readback window propagates and is never converted to success.
        let task = Task { try await bridge.seek(bySeconds: 10, expected: generation) }
        try await Task.sleep(for: .milliseconds(60))
        task.cancel()
        do {
            _ = try await task.value
            throw Failure(description: "cancelled seek reported success")
        } catch is CancellationError { }
        try require(stubborn.seekCalls == 2, "second seek dispatched once before cancellation")
        await session.finish()
        print("PASS seek_playback: missing readback times out as unconfirmed; task cancellation propagates without success")
    }

    // MARK: - download_action

    static func downloadControlUsesAnonymousIndexAndReadback() async throws {
        let fake = FakeDownloadControl()
        fake.rows = (1...25).map { row("task-\($0)") }
        let bridge = CinemaAutomation()
        let targets = bridge.downloadTargets(control: fake)
        try require(targets.count == 20 && targets.first?.index == 1 && targets.first?.id == "task-1"
                    && targets.last?.index == 20 && targets.last?.id == "task-20",
                    "anonymous prefix 20: \(targets.count)")
        try require(targets.allSatisfy { $0.index >= 1 && $0.index <= 20 && !$0.id.isEmpty }, "anonymous numbering")
        try await expectIssue(.outOfRange) { _ = try bridge.downloadTarget(index: 0, control: fake) }
        try await expectIssue(.outOfRange) { _ = try bridge.downloadTarget(index: 21, control: fake) }
        try await expectIssue(.outOfRange) { _ = try bridge.downloadTarget(index: 26, control: fake) }
        // Index is against the current list: a shorter snapshot makes an otherwise-valid index out of range.
        fake.rows = [row("a"), row("b")]
        try await expectIssue(.outOfRange) { _ = try bridge.downloadTarget(index: 3, control: fake) }
        try require(try bridge.downloadTarget(index: 2, control: fake).id == "b", "index maps to current snapshot")

        fake.rows = [row("a"), row("b"), row("c")]
        fake.mutation = { id in
            guard let i = fake.rows.firstIndex(where: { $0.id == id }) else { return }
            let old = fake.rows[i]
            fake.rows[i] = AIToolChecks.row(old.id, paused: true, active: false, state: "已暂停")
        }
        let first = try bridge.downloadTarget(index: 1, control: fake)
        let paused = try await bridge.controlDownload(first, pause: true, control: fake)
        try require(paused.changed && paused.paused && paused.stateText == "已暂停", "pause receipt: \(paused)")
        try require(fake.calls == ["pause:a"], "called pause(id:) once: \(fake.calls)")
        // Already paused: a confirmed no-op, not another pause call.
        fake.mutation = nil
        let pausedTarget = try bridge.downloadTarget(index: 1, control: fake)
        try require(pausedTarget.paused, "target now paused")
        let noop = try await bridge.controlDownload(pausedTarget, pause: true, control: fake)
        try require(!noop.changed && noop.paused, "no-op receipt: \(noop)")
        try require(fake.calls == ["pause:a"], "no-op must not call pause again: \(fake.calls)")
        // Resume: snapshot must show not-paused and not-finished.
        fake.mutation = { id in
            guard let i = fake.rows.firstIndex(where: { $0.id == id }) else { return }
            fake.rows[i] = AIToolChecks.row(id, paused: false, active: true, state: "下载中")
        }
        let resumed = try await bridge.controlDownload(pausedTarget, pause: false, control: fake)
        try require(resumed.changed && !resumed.paused && resumed.stateText == "下载中", "resume receipt: \(resumed)")
        try require(fake.calls == ["pause:a", "resume:a"], "called resume(id:) once: \(fake.calls)")

        // A reordered snapshot invalidates a previously selected target: no pause is dispatched.
        fake.calls.removeAll(); fake.mutation = nil
        fake.rows = [row("a"), row("b"), row("c")]
        let listed = try bridge.downloadTarget(index: 2, control: fake)
        fake.rows.insert(row("new"), at: 0)
        try await expectIssue(.changed) { _ = try await bridge.controlDownload(listed, pause: true, control: fake) }
        try require(fake.calls.isEmpty, "changed list refused before dispatch: \(fake.calls)")

        // Task disappears during pause: dispatched, unconfirmed -> not success.
        fake.rows = [row("b"), row("c")]
        fake.mutation = { id in fake.rows.removeAll { $0.id == id } }
        let disappeared = try bridge.downloadTarget(index: 1, control: fake)
        try await expectIssue(.unconfirmed) { _ = try await bridge.controlDownload(disappeared, pause: true, control: fake) }
        try require(fake.calls == ["pause:b"], "pause attempted once: \(fake.calls)")
        // Pause call leaves the state unchanged -> unconfirmed.
        fake.calls.removeAll(); fake.mutation = nil
        fake.rows = [row("d")]
        let unchanged = try bridge.downloadTarget(index: 1, control: fake)
        try await expectIssue(.unconfirmed) { _ = try await bridge.controlDownload(unchanged, pause: true, control: fake) }
        try require(fake.calls == ["pause:d"], "pause attempted for unchanged state: \(fake.calls)")
        // Resume that actually ends finished must not be reported as resumed.
        fake.calls.removeAll()
        fake.rows = [row("e", paused: true, active: false, state: "已暂停")]
        fake.mutation = { id in fake.rows = [AIToolChecks.row(id, paused: false, active: false, finished: true, state: "已完成")] }
        let finished = try bridge.downloadTarget(index: 1, control: fake)
        try await expectIssue(.unconfirmed) { _ = try await bridge.controlDownload(finished, pause: false, control: fake) }
        try require(fake.calls == ["resume:e"], "resume attempted once: \(fake.calls)")
        // No ID- or path-shaped API exists on this adapter; indices are bounded 1...20.
        print("PASS download_action: anonymous index 1…20, out-of-range, reordered list, disappeared task, unchanged state and finished-resume all refused/unconfirmed")
    }

    /// 1.5.0.16：AI keyboard press 在浏览器内必须走网页专用通道，不能被 KeyboardInputSource
    /// 当成外壳 `.back`（Escape 无历史 → exitRequested → leaveBrowser 回主界面）。
    @MainActor private static func browserKeyboardPressGoesToWebpageAndNeverExits() async throws {
        _ = NSApplication.shared
        var handled: [MTInputEvent] = []
        var webKeys: [(UInt16, String)] = []
        var inserted: [(String, Int, Bool)] = []
        var shutDown = 0
        var deliverWebKey = true
        let page = MTBrowserPage(view: AnyView(EmptyView()),
            handle: { event in handled.append(event); return true },
            insertRemoteText: { text, backspaces, submit in
                inserted.append((text, backspaces, submit)); return true
            },
            pressWebKey: { code, characters in
                webKeys.append((code, characters)); return deliverWebKey
            },
            shutdown: { shutDown += 1 })
        let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil)) { _ in nil }
        session.makeBrowser = { _, _ in page }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let bridge = CinemaAutomation()
        bridge.attach(session, window: window)
        session.openBrowser(URL(string: "https://search.bilibili.com/all?keyword=test"))
        try require(session.browser === page && bridge.route == "browser",
                    "fixture: browser route expected, got \(bridge.route)")

        // AI Escape：只送网页；不进入 session.handle(.back) → exitRequested → leaveBrowser。
        let escape = try await bridge.keyboardAction("press", text: "", key: "escape")
        try require(escape == "已按键：escape。", "escape receipt: \(escape)")
        try require(webKeys.count == 1 && webKeys[0].0 == 53 && webKeys[0].1 == "\u{1b}",
                    "escape must go to the webpage key path: \(webKeys)")
        try require(handled.isEmpty, "browser press must not enter MTInputEvent/shell back path: \(handled)")
        try require(session.browser === page && !session.showingHome, "browser must stay open after AI escape")
        try require(shutDown == 0, "browser page must not shut down: \(shutDown)")

        // 方向键/Tab 同样送网页，并带正确的 AppKit 功能键字符（DOM key 才会是 ArrowUp/Tab）。
        _ = try await bridge.keyboardAction("press", text: "", key: "up")
        _ = try await bridge.keyboardAction("press", text: "", key: "tab")
        try require(webKeys.count == 3, "arrow/tab must go to webpage: \(webKeys.count)")
        try require(webKeys[1].0 == 126 && webKeys[1].1 == "\u{F700}", "up arrow spec: \(webKeys[1])")
        try require(webKeys[2].0 == 48 && webKeys[2].1 == "\t", "tab spec: \(webKeys[2])")

        // Enter 仍走既有 insertRemoteText(submit: true)，不退回，也不走网页按键。
        _ = try await bridge.keyboardAction("press", text: "", key: "enter")
        try require(inserted.count == 1 && inserted[0] == ("", 0, true),
                    "enter must use insertRemoteText: \(inserted)")
        try require(webKeys.count == 3, "enter must not go through pressWebKey: \(webKeys.count)")

        // 网页通道送不到时明确失败，也不能回退 postKey / 外壳退出。
        deliverWebKey = false
        do {
            _ = try await bridge.keyboardAction("press", text: "", key: "escape")
            throw Failure(description: "unavailable web key path must throw")
        } catch let issue as CinemaAutomation.Issue {
            try require(issue == .unavailable, "expected .unavailable, got \(issue)")
        }
        try require(session.browser === page && !session.showingHome && handled.isEmpty && shutDown == 0,
                    "failed web delivery must not close the browser or enter shell back")

        // 旧行为保留：未标记的物理键盘 Escape 仍由 KeyboardInputSource 映射成 .back。
        let keyboard = KeyboardInputSource()
        let stream = keyboard.events()
        guard let physical = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: 0, windowNumber: 0, context: nil,
                                              characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                              isARepeat: false, keyCode: 53), keyboard.handle(physical) else {
            throw Failure(description: "physical escape must remain a shell navigation key")
        }
        var iterator = stream.makeAsyncIterator()
        guard let physicalInput = await iterator.next(), case .back = physicalInput else {
            throw Failure(description: "physical escape must still yield .back")
        }
        keyboard.finish()

        await session.finish()
        try require(shutDown == 1, "session.finish must shut the browser page down: \(shutDown)")
        window.close()
        print("PASS browser keyboard: AI escape/arrow/tab go to webpage (not shell .back), enter keeps insertRemoteText, delivery failure keeps browser open; physical Escape still maps .back")
    }

    /// 1.5.0.18：AI 浏览器优先流程的底层能力：browser_search 百分号编码直达 B 站搜索 URL；
    /// get_browser_state 只读白名单快照（含加载中/可后退/视频全屏）；browser_control fullscreen
    /// 走现有 MTBrowserPage.toggleFullscreen（进入/退出网页视频全屏）。
    @MainActor private static func browserSearchStateAndFullscreen() async throws {
        _ = NSApplication.shared
        var openedURLs: [URL?] = []
        var navigatedURLs: [URL] = []
        var toggledFullscreen = 0
        var commands: [MTBrowserCommand] = []
        var state = MTBrowserPageState(url: nil, title: "", isLoading: true, canGoBack: false)
        let page = MTBrowserPage(view: AnyView(EmptyView()),
            handle: { _ in true },
            toggleFullscreen: { toggledFullscreen += 1 },
            command: { commands.append($0) },
            pageState: { state },
            openLink: { url in
                navigatedURLs.append(url)
                state = MTBrowserPageState(url: url.absoluteString, title: "navigated",
                                           isLoading: true, canGoBack: true)
            },
            shutdown: {})
        let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil)) { _ in nil }
        session.makeBrowser = { url, _ in openedURLs.append(url); return page }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let bridge = CinemaAutomation()
        bridge.attach(session, window: window)

        // 没有浏览器时 get_browser_state 给可读说明，不抛错、不泄漏。
        let none = bridge.browserState()
        try require(none.contains("没有打开内置浏览器页面"), "no-browser state: \(none)")
        // 空关键词的 browser_search 被拒绝（不打开浏览器）。
        do {
            _ = try await bridge.browserSearch("   ")
            throw Failure(description: "blank browser_search must be refused")
        } catch CinemaAutomation.Issue.changed { }
        try require(openedURLs.isEmpty && session.browser == nil, "blank search must not open a browser")

        // browser_search：关键词百分号编码直达 B 站搜索 URL，并在内置浏览器打开。
        let query = "败犬女主太多了"
        let expected = "https://search.bilibili.com/all?keyword=%E8%B4%A5%E7%8A%AC%E5%A5%B3%E4%B8%BB%E5%A4%AA%E5%A4%9A%E4%BA%86"
        state = MTBrowserPageState(url: expected, title: "败犬女主太多了-哔哩哔哩_bilibili",
                                   isLoading: true, canGoBack: false)
        let searchTask = Task { try await bridge.browserSearch(query) }
        try await Task.sleep(for: .milliseconds(150))
        state = MTBrowserPageState(url: expected, title: "败犬女主太多了-哔哩哔哩_bilibili",
                                   isLoading: false, canGoBack: false)
        let receipt = try await searchTask.value
        try require(receipt.contains("B 站搜索") && receipt.contains("网页加载完成")
                    && receipt.contains("screenshot") && receipt.contains("视频全屏：是")
                    && receipt.contains("不算完成"), "search receipt: \(receipt)")
        try require(session.browser === page && bridge.route == "browser", "browser route after browser_search")
        try require(openedURLs.count == 1 && openedURLs[0]?.absoluteString == expected,
                    "browser_search must open encoded bilibili search URL, got \(String(describing: openedURLs))")

        // 浏览器已打开时再次搜索：必须在当前页导航，不能回家拆掉 WKWebView 再重建。
        let again = "败犬女主太多了 第二季 06"
        guard let againURL = CinemaAutomation.bilibiliSearchURL(again) else {
            throw Failure(description: "second search URL")
        }
        let reuseTask = Task { try await bridge.browserSearch(again) }
        try await Task.sleep(for: .milliseconds(80))
        state = MTBrowserPageState(url: againURL.absoluteString, title: "navigated",
                                   isLoading: false, canGoBack: true)
        let reuseReceipt = try await reuseTask.value
        try require(reuseReceipt.contains("B 站搜索"), "reuse search receipt: \(reuseReceipt)")
        try require(openedURLs.count == 1, "second browser_search must not recreate the browser: \(openedURLs.count)")
        try require(navigatedURLs.last?.absoluteString == againURL.absoluteString,
                    "second search must navigate in place: \(navigatedURLs)")
        try require(session.browser === page && bridge.route == "browser", "browser stays open after in-place search")
        try require(CinemaAutomation.browserURLMatches(againURL.absoluteString + "&vt=1", expecting: againURL),
                    "landed bilibili URL may add tracking params")
        try require(!CinemaAutomation.browserURLMatches(expected, expecting: againURL),
                    "old search URL must not count as the new navigation")

        // 编码边界：空格、&、=、#、中文都只作为 keyword 值，不注入到 query 其它部分。
        let tricky = "A&B=C #1 故事"
        guard let trickyURL = CinemaAutomation.bilibiliSearchURL(tricky) else {
            throw Failure(description: "tricky search URL")
        }
        try require(trickyURL.absoluteString
            == "https://search.bilibili.com/all?keyword=A%26B%3DC%20%231%20%E6%95%85%E4%BA%8B",
            "percent encoding: \(trickyURL.absoluteString)")
        guard let components = URLComponents(url: trickyURL, resolvingAgainstBaseURL: false) else {
            throw Failure(description: "components")
        }
        try require(components.scheme == "https" && components.host == "search.bilibili.com"
                    && components.path == "/all", "bilibili search origin/path")
        try require(components.queryItems == [URLQueryItem(name: "keyword", value: tricky)],
                    "query must be a single encoded keyword item: \(components.queryItems ?? [])")
        try require(CinemaAutomation.bilibiliSearchURL("") == nil && CinemaAutomation.bilibiliSearchURL("  ") == nil
                    && CinemaAutomation.bilibiliSearchURL(String(repeating: "a", count: 301)) == nil,
                    "blank/too-long keyword must not build a URL")

        // get_browser_state：加载中 / 可后退 / 视频全屏都是只读白名单字段。
        state = MTBrowserPageState(url: expected, title: "败犬女主太多了-哔哩哔哩_bilibili",
                                   isLoading: true, canGoBack: false)
        let loading = bridge.browserState()
        try require(loading.contains("网址：\(expected)") && loading.contains("标题：败犬女主太多了-哔哩哔哩_bilibili")
                    && loading.contains("加载中：是") && loading.contains("可后退：否")
                    && loading.contains("视频全屏：否"), "loading state: \(loading)")
        state = MTBrowserPageState(url: expected, title: "败犬女主太多了-哔哩哔哩_bilibili",
                                   isLoading: false, canGoBack: true)
        page.onVideoFullscreenChange?(true)
        let fullscreen = bridge.browserState()
        try require(fullscreen.contains("加载中：否") && fullscreen.contains("可后退：是")
                    && fullscreen.contains("视频全屏：是"), "fullscreen state: \(fullscreen)")
        page.onVideoFullscreenChange?(false)
        try require(bridge.browserState().contains("视频全屏：否"), "fullscreen exit visible in state")

        // 1.5.0.31：B 站视频任务完成度——搜索结果页不算完成，视频页未全屏不算完成，
        // 视频页 + 视频全屏才标已完成；用户明确只要搜索结果时由提示词放行。
        try require(CinemaAutomation.isBilibiliVideoPage("https://www.bilibili.com/video/BV1a9U9z1EJH/"),
                    "bilibili /video/ must be a video page")
        try require(CinemaAutomation.isBilibiliVideoPage("https://www.bilibili.com/bangumi/play/ss48011"),
                    "bilibili /bangumi/play/ must be a video page")
        try require(CinemaAutomation.isBilibiliVideoPage("https://www.bilibili.com/medialist/play/123"),
                    "bilibili /medialist/play/ must be a video page")
        try require(CinemaAutomation.isBilibiliVideoPage("https://www.bilibili.com/cheese/play/ep1"),
                    "bilibili /cheese/play/ must be a video page")
        try require(!CinemaAutomation.isBilibiliVideoPage(expected),
                    "bilibili search URL must not be a video page")
        try require(!CinemaAutomation.isBilibiliVideoPage("https://example.com/video/BV1"),
                    "non-bilibili URL must not be a bilibili video page")
        state = MTBrowserPageState(url: expected, title: "搜索结果", isLoading: false, canGoBack: true)
        let searchState = bridge.browserState()
        try require(searchState.contains("视频页：否")
                    && searchState.contains("只是 B 站搜索/结果页")
                    && searchState.contains("若用户只是要搜索结果，可直接汇报")
                    && !searchState.contains("B 站视频任务：未完成"),
                    "search state must allow search-only tasks without declaring video task incomplete: \(searchState)")
        state = MTBrowserPageState(url: "https://www.bilibili.com/video/BV1a9U9z1EJH/", title: "视频",
                                   isLoading: false, canGoBack: true)
        let videoNotFull = bridge.browserState()
        try require(videoNotFull.contains("视频页：是") && videoNotFull.contains("视频全屏：否")
                    && videoNotFull.contains("B 站视频任务：未完成"), "video not-full state: \(videoNotFull)")
        page.onVideoFullscreenChange?(true)
        let videoDone = bridge.browserState()
        try require(videoDone.contains("视频页：是") && videoDone.contains("视频全屏：是")
                    && videoDone.contains("B 站视频任务：已完成"), "video done state: \(videoDone)")
        page.onVideoFullscreenChange?(false)

        // browser_control fullscreen 调用现有 toggleFullscreen（进入/退出 B 站页内全屏）；
        // 既有 back 动作没有被改坏。
        _ = try await bridge.browserAction("fullscreen")
        try require(toggledFullscreen == 1, "fullscreen must call toggleFullscreen once: \(toggledFullscreen)")
        _ = try await bridge.browserAction("back")
        try require(commands == [.back], "back must still use MTBrowserCommand.back: \(commands)")

        await session.finish()
        window.close()
        print("PASS browser AI tools: browser_search encodes keyword into bilibili search URL; second search navigates in place; get_browser_state whitelist; fullscreen; back unchanged")
    }

    /// 1.5.0.31：截图必须按 displayID 选到影院所在屏（不能拿 NSScreen.frame 对比 SCDisplay.frame，
    /// 副屏上 AppKit frame y=-199 与 SC frame y=0 永远不等 → 旧实现 fallback 到内置屏，AI 看不到浏览器）；
    /// run_command 不能把 MacTheater 自身交给 shell/osascript 启动（会解析到旧版客户端）。
    @MainActor private static func screenshotDisplayAndSelfControlGuards() async throws {
        let ids: [UInt32] = [1, 2]
        try require(ScreenCaptureDisplayPicker.displayID(of: nil) == nil, "nil screen must have no id")
        // 实测：display 2 在 NSScreen 是 (1408,-199,1920,1080)，在 SCDisplay 是 (1408,0,1920,1080)。
        // 按 frame 等值会失败；按 displayID 必须选中 window 的 screen id=2。
        try require(ScreenCaptureDisplayPicker.choose(ids: ids, screenID: 2) == 2,
                    "must pick the window screen by displayID, not the first display")
        try require(ScreenCaptureDisplayPicker.choose(ids: ids, screenID: 1) == 1, "main display id")
        try require(ScreenCaptureDisplayPicker.choose(ids: ids, screenID: nil) == 1, "nil screen fallback")
        try require(ScreenCaptureDisplayPicker.choose(ids: ids, screenID: 99) == 1, "unknown id fallback")
        // 1.5.0.33：window.screen 为 nil 的二级回退：窗口 frame 中心点落在哪块 NSScreen 的 AppKit frame。
        let boxes: [ScreenCaptureDisplayPicker.DisplayBox] = [
            .init(id: 1, frame: CGRect(x: 0, y: 0, width: 1408, height: 881)),
            .init(id: 2, frame: CGRect(x: 1408, y: -199, width: 1920, height: 1080)),
        ]
        try require(ScreenCaptureDisplayPicker.displayID(containing: CGPoint(x: 2368, y: 341), in: boxes) == 2,
                    "window-frame center fallback must map to the external screen")
        try require(ScreenCaptureDisplayPicker.displayID(containing: CGPoint(x: 704, y: 440), in: boxes) == 1,
                    "window-frame center fallback must map to the built-in screen")
        try require(ScreenCaptureDisplayPicker.displayID(containing: CGPoint(x: -10, y: -10), in: boxes) == nil,
                    "a point outside every screen has no displayID")
        if let screen = NSScreen.screens.first,
           let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
            try require(ScreenCaptureDisplayPicker.displayID(of: screen) == id, "NSScreenNumber → displayID")
        }

        for command in ["osascript -e 'tell application \"MacTheater\" to activate'",
                        "open -a MacTheater",
                        "open -b com.mactheater.cinema",
                        "killall MacTheater"] {
            try require(CinemaAutomation.selfControlRefusal(for: command) != nil,
                        "self-control command must be refused: \(command)")
        }
        for command in ["sw_vers", "ls -l /tmp", "echo hello"] {
            try require(CinemaAutomation.selfControlRefusal(for: command) == nil,
                        "ordinary command must stay allowed: \(command)")
        }
        let bridge = CinemaAutomation()
        let refused = try await bridge.runCommand("osascript -e 'tell application \"MacTheater\" to activate'")
        try require(refused.hasPrefix("未执行：") && refused.contains("内置工具"),
                    "runCommand refusal text: \(refused)")
        print("PASS screenshot display + self-control guard: displayID (not frame) picks the cinema screen; MacTheater self-launch via run_command refused")
    }

    /// 1.5.1：两个新 AI 工具——把指定链接固定到主屏幕卡片；模拟手柄按键。
    @MainActor private static func homePinAndGamepadSimulation() async throws {
        let links = CinemaWebLinks(fileURL: nil)
        let session = ShellPageSession(webLinks: links, makeFiles: { _ in nil })
        let bridge = CinemaAutomation()
        bridge.attach(session)

        // pin_home_card 走浏览器同一份 CinemaWebLinks.setPinned：主屏 homeSlots 立刻出现 .site 卡片。
        let url = "https://www.bilibili.com/video/BV1a9U9z1EJH/"
        let receipt = try await bridge.pinHomeCard(urlString: url, title: " 测试视频 ")
        try require(links.isPinned(URL(string: url)!) && links.pinnedSites.count == 1 && links.pinnedSites[0].title == "测试视频",
                    "pin must use the browser's pinned store: \(receipt)")
        try require(session.homeSlots.contains { item in
            if case .site(let link)? = item { return link.url.absoluteString == url && link.title == "测试视频" }
            return false
        }, "pinned link must become a home screen card: \(session.homeSlots)")

        // 空标题 → 域名；相同 URL 再次添加只更新标题，不重复建卡。
        _ = try await bridge.pinHomeCard(urlString: "https://example.com/x", title: "")
        try require(links.pinnedSites.contains { $0.url.absoluteString == "https://example.com/x" && $0.title == "example.com" },
                    "empty title falls back to host")
        _ = try await bridge.pinHomeCard(urlString: url, title: "新标题")
        try require(links.pinnedSites.count == 2 && links.pinnedSites.first(where: { $0.url.absoluteString == url })?.title == "新标题",
                    "same URL updates title without duplicating")

        // 非 http(s)/带凭据链接拒绝（与浏览器固定同一校验）。
        for bad in ["ftp://example.com/x", "https://u:p@example.com/x", "javascript:alert(1)"] {
            do {
                _ = try await bridge.pinHomeCard(urlString: bad, title: "")
                throw Failure(description: "invalid pin URL accepted: \(bad)")
            } catch let issue as CinemaAutomation.Issue {
                try require(issue == .changed, "invalid pin URL issue: \(issue)")
            }
        }

        // gamepad：走宿主注入的模拟通道，返回回执；按键名只用契约枚举（dpad.up 等不是 "up"）。
        var sent: [String] = []
        bridge.setGamepadSimulator { name in sent.append(name); return name == "a" }
        let padReceipt = try await bridge.gamepadButton("a")
        try require(sent == ["a"] && padReceipt.contains("a")
                    && padReceipt.contains("get_app_state"), "gamepad receipt: \(padReceipt)")
        do {
            _ = try await bridge.gamepadButton("b")
            throw Failure(description: "false simulator result must fail")
        } catch let issue as CinemaAutomation.Issue {
            try require(issue == .unavailable, "false simulator result issue: \(issue)")
        }
        do {
            _ = try await bridge.gamepadButton("up")
            throw Failure(description: "non-raw gamepad button accepted")
        } catch let issue as CinemaAutomation.Issue {
            try require(issue == .changed, "invalid gamepad button issue: \(issue)")
        }
        let unwired = CinemaAutomation()
        do {
            _ = try await unwired.gamepadButton("a")
            throw Failure(description: "unwired gamepad simulator accepted")
        } catch let issue as CinemaAutomation.Issue {
            try require(issue == .unavailable, "unwired gamepad simulator issue: \(issue)")
        }
        print("PASS AI new tools: pin_home_card uses browser pinnedSites/home card (dedupe+title) ; gamepad simulated button uses injected host channel")
    }

    static func run() async throws {
        try await stateDetailsUseWhitelistAndReportUnknown()
        try await playbackDetailsReportVolumeAndMute()
        try await seekUsesBoundGenerationAndReadback()
        try await seekReadbackFailureIsNotSuccess()
        try await downloadControlUsesAnonymousIndexAndReadback()
        try await browserKeyboardPressGoesToWebpageAndNeverExits()
        try await browserSearchStateAndFullscreen()
        try await screenshotDisplayAndSelfControlGuards()
        try await homePinAndGamepadSimulation()
    }
}
