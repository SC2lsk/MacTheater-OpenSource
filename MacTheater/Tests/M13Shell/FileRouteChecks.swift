// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FileRouteChecks.swift · 责任: 验证首页条件路由与返回原入口
import AppKit
import ContractKit
import CoreKit

@MainActor enum FileRouteChecks {
    private enum Issue: Error { case mismatch }
    static func run() async throws {
        var calls = [Int]()
        let s = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil)) { index in
            calls.append(index)
            guard index == 1 else { return nil }
            return MTFilePage(rootURI: "smb://fixture/library", shareName: "lab", videoView: NSView(), player: NullPlayback(),
                              browse: { _ in [] }, resolve: { _,_,_ in throw Issue.mismatch }, save: { _ in },
                              pauseAndCapture: { nil }, stopAndCapture: { nil }, subscribe: { AsyncThrowingStream { _ in } },
                              confirm: { [] }, forward: { _ in })
        }
        guard calls.isEmpty, s.showingHome else { throw Issue.mismatch }
        _ = await s.handle(.key(.enter)); guard calls == [0], s.files == nil, s.router.page == .list(category: 0) else { throw Issue.mismatch }
        _ = await s.handle(.back); _ = await s.handle(.move(.right))
        let original = s.router.focusedID
        _ = await s.handle(.confirm); guard calls == [0,1], s.files != nil, !s.showingHome else { throw Issue.mismatch }
        _ = await s.handle(.back)
        guard s.files == nil, s.showingHome, original == s.router.focusedID else { throw Issue.mismatch }
        let r = Router(); _ = r.handle(.move(.right)); let focus = r.focusedID
        _ = r.present(MTAlert(id: "toast", severity: .warn, code: "test", title: "notice", detail: "", surface: .toast, dedupeKey: "test.notice", ttlSec: 3))
        _ = r.present(MTAlert(id: "overlay", severity: .warn, code: "test", title: "notice", detail: "", surface: .overlay, dedupeKey: "test.overlay", ttlSec: 3))
        guard r.overlay != nil else {throw Issue.mismatch}; r.clearTransientChromeForWake()
        guard r.overlay == nil, r.toast == nil, r.focusedID == focus, r.page == .home else {throw Issue.mismatch}
        _ = r.present(MTAlert(id: "critical", severity: .critical, code: "test", title: "critical", detail: "", surface: .overlay, dedupeKey: "critical")); r.clearTransientChromeForWake()
        guard r.overlay == "critical" else {throw Issue.mismatch}
        print("PASS edge dismisses only shell informational chrome; focus and navigation unchanged")
        var opens = 0
        s.openNAS = { opens += 1 }
        let keyboard = KeyboardInputSource(); let stream = keyboard.events()
        func route(_ code: UInt16, _ text: String) async throws {
            var iterator = stream.makeAsyncIterator()
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code), keyboard.handle(e) else { throw Issue.mismatch }
            guard let input = await iterator.next() else { throw Issue.mismatch }
            _ = await s.handle(input)
        }
        try await route(36,"\r")
        guard opens == 1, s.files == nil, s.showingHome else { throw Issue.mismatch }
        _ = await s.handle(.menu)
        guard opens == 2 else { throw Issue.mismatch }
        try await route(124,"\u{f703}"); _ = await s.handle(.menu); try await route(36,"\r")
        guard opens == 2, s.homeSelection == 1, s.homeNotice?.contains("无法打开") == true else { throw Issue.mismatch }
        _ = await s.handle(.back); _ = await s.handle(.move(.up)); _ = await s.handle(.confirm)
        guard s.homeSelection == CinemaHomeLayout.settings, s.homeNotice != nil else { throw Issue.mismatch }; _ = await s.handle(.back)
        guard s.homeSlots == [.nas, .browser, .localFiles, .downloads, .phone, .add] else { throw Issue.mismatch }
        _ = await s.handle(.move(.down)); guard s.homeSelection == 2 else { throw Issue.mismatch }
        _ = await s.handle(.move(.down)); guard s.homeSelection == 5 else { throw Issue.mismatch }
        _ = await s.handle(.move(.left)); guard s.homeSelection == 4 else { throw Issue.mismatch }
        _ = await s.handle(.move(.left)); guard s.homeSelection == 3 else { throw Issue.mismatch }
        _ = await s.handle(.move(.up)); guard s.homeSelection == 0 else { throw Issue.mismatch }
        guard s.showingHome, s.homeNotice == nil else { throw Issue.mismatch }; keyboard.finish()
        print("PASS six-slot home: no inactive placeholder focus; navigable settings and add action")
        let first = CinemaGameTile(id: UUID(), name: "First", status: "就绪", icon: nil)
        let other = CinemaGameTile(id: UUID(), name: "Other", status: "就绪", icon: nil)
        var choices: [UUID?] = []
        let games = CinemaGameShelf { choices.append($0) }
        s.installGames(games)
        guard s.homeSlots[5] == .add, s.changeHomePage(1), s.homeSlots[0] == .manageGames else { throw Issue.mismatch }
        s.activateHome(0)
        games.update([first, other])
        s.activateHome(0)
        guard choices == [nil, first.id] else { throw Issue.mismatch }
        games.update([other, first])
        guard s.resolvedHomeSelection == 1 else { throw Issue.mismatch }
        games.update([])
        guard s.homeSlots[s.resolvedHomeSelection] == .manageGames else { throw Issue.mismatch }
        print("PASS games preserve website entry, dispatch stable IDs, follow reorder and recover focus on removal")
        let bridge = CinemaAutomation()
        bridge.attach(s)
        guard bridge.route == "home", bridge.playback == nil else { throw Issue.mismatch }
        do { try await bridge.setPaused(true, expected: UUID()); throw Issue.mismatch }
        catch CinemaAutomation.Issue.changed { }
        print("PASS automation only exposes a live file player; absent player rejects writes")
        let fallback = ShellPageSession { i in
            guard i == 0 else { throw Issue.mismatch }; return MTFilePage(rootURI: "smb://fixture/library", shareName: "lab", videoView: NSView(), player: NullPlayback(), browse: { _ in [] }, resolve: { _,_,_ in throw Issue.mismatch }, save: { _ in }, pauseAndCapture: { nil }, stopAndCapture: { nil }, subscribe: { AsyncThrowingStream { _ in } }, confirm: { [] }, forward: { _ in })
        }; fallback.openNAS = { preconditionFailure("configured file root should open directly") }
        var routeChanges: [Bool] = []; fallback.onRouteChange = { [weak fallback] in routeChanges.append(fallback?.showingHome == true) }
        fallback.activateHome(0); guard fallback.files != nil else { throw Issue.mismatch }; _ = await fallback.handle(.back)
        guard fallback.showingHome, routeChanges == [false, true] else { throw Issue.mismatch }
        print("PASS pointer activation opens configured file route and notifies home lease on entry/return")
        fallback.activateHome(0)
        guard let old = fallback.files else { throw Issue.mismatch }
        var stalled: CheckedContinuation<Void, Never>?
        var timedOut = false
        let cleanup = fallback.detachForHome(timeout: .milliseconds(50), onTimeout: { timedOut = true }) { page in
            precondition(page === old)
            await withCheckedContinuation { stalled = $0 }
            await page.slice.close()
        }
        guard fallback.showingHome, fallback.files == nil, let cleanup else { throw Issue.mismatch }
        guard cleanup.state == .pending, fallback.mediaCleanup == .pending else { throw Issue.mismatch }
        fallback.activateHome(0)
        guard let next = fallback.files, next !== old else { throw Issue.mismatch }
        let deadline = ContinuousClock.now + .seconds(3)
        while (stalled == nil || !timedOut) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let stalled, timedOut, fallback.files === next else { throw Issue.mismatch }
        // 超时是独立事实：mediaCleanup 为 timedOut，但首页与新页仍可用（未被清理阻塞）。
        guard cleanup.state == .timedOut, fallback.mediaCleanup == .timedOut else { throw Issue.mismatch }
        stalled.resume(); await cleanup.completion()
        guard fallback.files === next, !fallback.showingHome else { throw Issue.mismatch }
        guard cleanup.state == .done, fallback.mediaCleanup == .done else { throw Issue.mismatch }
        await fallback.finish()
        // 会话层回执只填 requestAccepted/routePublished/mediaCleanup；窗口字段在 ShellApp 确认前必须为 false。
        let plain = ShellPageSession { _ in nil }
        let routeReceipt = await plain.returnHome()
        guard routeReceipt.requestAccepted, routeReceipt.routePublished,
              !routeReceipt.homeVisible, !routeReceipt.inputAvailable,
              routeReceipt.mediaCleanup == .none, routeReceipt.homeReady == false else { throw Issue.mismatch }
        await plain.finish()
        print("PASS home accepts input before stalled cleanup; timeout and late completion leave new files intact")
        await s.finish()
        var attempts = 0
        let unavailable = ShellPageSession { _ in attempts += 1; throw Issue.mismatch }
        _ = await unavailable.handle(.confirm)
        guard attempts == 1, unavailable.files == nil, unavailable.showingHome,
              unavailable.router.overlay != nil else { throw Issue.mismatch }
        _ = await unavailable.handle(.confirm) // dismiss, do not retry behind the alert
        guard attempts == 1, unavailable.router.overlay == nil else { throw Issue.mismatch }
        _ = await unavailable.handle(.confirm)
        guard attempts == 2, unavailable.router.overlay != nil else { throw Issue.mismatch }
        print("PASS cinema initialization failure stays home; dismiss then explicitly retry")
        print("PASS home.confirm -> nil factory keeps T09; configured entry -> file root -> back restores same home target; home.back exits")
    }
}
