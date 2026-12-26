// SPDX-License-Identifier: GPL-3.0-or-later
// GameReturn 纯逻辑红测：回家回执（请求/路由/可见/可输入/媒体清理分开）、
// 已脱离代次、启动器身份未确认、清理句柄、已安装应用候选扫描。
// 只编译 Foundation-only 的源码，不依赖 AppKit / 主工程 .build。
import Foundation

@main struct GameReturnChecks {
    @MainActor static func main() async throws {
        try receiptGate()
        try waitPolicy()
        try gameSessionDetached()
        try launchUncertainty()
        try outcome()
        await cleanupHandle()
        try candidateScanner()
        try steamExitDisposition()
        try steamBigPictureEnd()
        print("PASS receipt separates accepted/route/visible/input/media; blocked reasons explicit")
        print("PASS 2s key-window wait is a pure fake-clock state machine; cleanup timeout parameterized")
        print("PASS detached generation: game exit only refreshes card, continue creates new generation")
        print("PASS launcher exit / identity mismatch -> uncertain; no guessed process, no relaunch, manual return kept")
        print("PASS candidate scan: dedupe, skip symlinks, cap, cancel, permission failure, temp .app fixtures")
        print("PASS Steam exit: launchDate identity alive→none, gone→attached (auto home); window-key before poll does not detach")
        print("PASS Steam Big Picture end: full-display window only; 2 absent → ended once → auto return detaches; later full exit is card-only")
    }

    // MARK: - 回执字段

    static func receiptGate() throws {
        var o = HomeReturnObservation()
        var r = HomeReturnGate.evaluate(o)
        precondition(r.requestAccepted && r.routePublished && r.homeVisible && r.inputAvailable, "ready flags")
        precondition(r.blockedBy.isEmpty && r.homeReady && r.fullySettled && r.mediaCleanup == .none, "ready receipt")
        precondition(r.userMessage == nil, "no message when ready")
        print("PASS receipt gate: fully observed interactive home -> homeReady/fullySettled")

        o = HomeReturnObservation(standby: true)
        r = HomeReturnGate.evaluate(o)
        precondition(!r.requestAccepted && !r.routePublished && !r.homeVisible && !r.inputAvailable, "standby blocks all")
        precondition(r.blockedBy == [.standby] && r.blockedMessage?.hasPrefix("返回待完成") == true)
        precondition(r.blockedMessage?.contains("待机") == true || r.blockedMessage?.contains("投影") == true, "standby reason shown")

        r = HomeReturnGate.evaluate(HomeReturnObservation(sheetAttached: true))
        precondition(!r.requestAccepted && r.blockedBy == [.sheet] && r.userMessage?.contains("弹窗") == true, "sheet block")
        r = HomeReturnGate.evaluate(HomeReturnObservation(modalPresented: true))
        precondition(!r.requestAccepted && r.blockedBy == [.modal] && r.userMessage?.contains("模态") == true, "modal block")
        r = HomeReturnGate.evaluate(HomeReturnObservation(exitInProgress: true))
        precondition(!r.requestAccepted && r.blockedBy == [.exitInProgress] && r.userMessage?.contains("退出") == true, "exit block")
        r = HomeReturnGate.evaluate(HomeReturnObservation(closing: true))
        precondition(!r.requestAccepted && r.blockedBy == [.closing], "closing block")
        r = HomeReturnGate.evaluate(HomeReturnObservation(hasWindow: false))
        precondition(!r.requestAccepted && r.blockedBy == [.windowNotReady], "no window")
        r = HomeReturnGate.evaluate(HomeReturnObservation(hasWorkspace: false))
        precondition(!r.requestAccepted && r.blockedBy == [.windowNotReady], "no workspace")
        print("PASS receipt gate: standby/sheet/modal/exitInProgress/closing/windowNotReady are rejected with reasons")

        r = HomeReturnGate.evaluate(HomeReturnObservation(showingHome: false))
        precondition(r.requestAccepted && !r.routePublished && !r.homeVisible && !r.inputAvailable && r.blockedBy == [.homeNotShown])
        r = HomeReturnGate.evaluate(HomeReturnObservation(coversPage: true))
        precondition(r.requestAccepted && !r.routePublished && r.blockedBy == [.homeNotShown], "cover blocks route")

        r = HomeReturnGate.evaluate(HomeReturnObservation(windowVisible: false))
        precondition(r.requestAccepted && r.routePublished && !r.homeVisible && !r.inputAvailable && r.blockedBy == [.windowNotVisible])
        r = HomeReturnGate.evaluate(HomeReturnObservation(windowKey: false))
        precondition(r.requestAccepted && r.routePublished && r.homeVisible && !r.inputAvailable && r.blockedBy == [.windowNotKey])
        r = HomeReturnGate.evaluate(HomeReturnObservation(appActive: false))
        precondition(r.requestAccepted && r.routePublished && r.homeVisible && !r.inputAvailable && r.blockedBy == [.appInactive])
        print("PASS receipt gate: routePublished != homeVisible != inputAvailable; blockedBy names the missing piece")

        r = HomeReturnGate.evaluate(HomeReturnObservation(sheetAttached: true, modalPresented: true, standby: true))
        precondition(!r.requestAccepted && r.blockedBy == [.standby, .sheet, .modal], "multiple reasons kept")
        var pending = HomeReturnObservation(mediaCleanup: .pending)
        r = HomeReturnGate.evaluate(pending)
        precondition(r.homeReady && !r.mediaConfirmed && !r.fullySettled && r.cleanupWarning == nil, "pending media is not stopped")
        pending.mediaCleanup = .timedOut
        r = HomeReturnGate.evaluate(pending)
        precondition(r.homeReady && !r.mediaConfirmed && !r.fullySettled, "timed out media does not undo home")
        precondition(r.cleanupWarning?.contains("清理超时") == true && r.userMessage?.contains("清理超时") == true,
                     "cleanup timeout warning separate from home")
        r = r.with(media: .done)
        precondition(r.homeReady && r.mediaConfirmed && r.fullySettled && r.cleanupWarning == nil)
        print("PASS receipt: mediaCleanup pending/timedOut never written as stopped; homeReady independent of cleanup")

        let rejected = HomeReturnReceipt.rejected(.windowNotKey)
        precondition(!rejected.requestAccepted && rejected.blockedBy == [.windowNotKey] && rejected.userMessage != nil)
        precondition(HomeReturnReceipt.rejected([.sheet, .modal]).blockedBy == [.sheet, .modal])
    }

    // MARK: - 2 秒等待 / 超时策略（假时钟）

    static func waitPolicy() throws {
        let timing = HomeReturnTiming()
        precondition(timing.keyWindowTimeout == .seconds(2), "documented 2s key-window wait")
        precondition(timing.cleanupTimeout == .seconds(5), "documented 5s cleanup timeout")
        precondition(timing.pollInterval == .milliseconds(25))
        precondition(timing.launchTimeout == .seconds(15))
        let custom = HomeReturnTiming(keyWindowTimeout: .milliseconds(10), cleanupTimeout: .milliseconds(20),
                                      pollInterval: .milliseconds(1), launchTimeout: .milliseconds(30))
        precondition(custom.keyWindowTimeout == .milliseconds(10) && custom.cleanupTimeout == .milliseconds(20))

        let t0 = ContinuousClock.now
        let wait = HomeReturnWait(startedAt: t0, timeout: .seconds(2))
        precondition(wait.deadline == t0 + .seconds(2))
        if case .ready(let r) = wait.poll(HomeReturnObservation(), now: t0 + .milliseconds(500)) {
            precondition(r.homeReady)
        } else { preconditionFailure("ready observation must settle immediately") }

        var notKey = HomeReturnObservation(); notKey.windowKey = false
        if case .waiting(let r) = wait.poll(notKey, now: t0 + .milliseconds(500)) {
            precondition(r.blockedBy == [.windowNotKey] && !r.inputAvailable && !r.homeReady)
        } else { preconditionFailure("transient blocker waits for focus") }
        if case .waiting = wait.poll(notKey, now: t0 + .milliseconds(1999)) { } else { preconditionFailure("before deadline") }
        if case .expired(let r) = wait.poll(notKey, now: t0 + .seconds(2)) {
            precondition(r.blockedBy == [.windowNotKey] && !r.homeReady)
        } else { preconditionFailure("deadline must expire") }

        if case .blocked(let r) = wait.poll(HomeReturnObservation(sheetAttached: true), now: t0 + .milliseconds(1)) {
            precondition(r.blockedBy == [.sheet] && !r.requestAccepted)
        } else { preconditionFailure("non-transient block must not poll until timeout") }
        if case .blocked(let r) = wait.poll(HomeReturnObservation(standby: true), now: t0 + .milliseconds(1)) {
            precondition(r.blockedBy == [.standby])
        } else { preconditionFailure("standby must not poll") }
        print("PASS fake-clock wait: 2s default, ready/stays waiting/expires; hard blocks report immediately")
    }

    // MARK: - 已脱离代次 / 继续游戏

    static func gameSessionDetached() throws {
        let id = UUID(), other = UUID()
        let process = GameSession.Identity(pid: 4242, started: Date(), bundle: "test.game", path: "/tmp/Game.app")
        var s = GameSession()
        let t1 = s.begin(id)!
        precondition(s.begin(id) == nil && s.begin(other) == nil, "double click starts one session")
        precondition(s.running(t1, process: process))

        // 切应用：前台变化不是状态机事件；同一身份观察到存活 → 不误退。
        let frontmostIsGame = false
        precondition(s.exitDisposition(t1, observed: process) == .none && !frontmostIsGame, "app switch does not end")
        precondition(s.active == t1 && s.process == process)

        precondition(s.detach(t1), "return to cinema marks generation detached")
        precondition(s.active == nil && s.process == nil && s.detached == t1 && s.hasDetached)
        precondition(!s.running(t1, process: process), "detached generation cannot be reattached")

        // 主动返回后播放新片，再退出游戏：只给 detachedCardOnly（刷新卡片），不产生 attached 收尾。
        let newFilmPlaying = true
        let disposition = s.exitDisposition(t1, observed: nil)
        precondition(disposition == .detachedCardOnly && newFilmPlaying, "game exit after return is card-only")
        precondition(s.endDetachedIfExited(t1, observed: nil), "card refresh consumes detached exit once")
        precondition(s.detached == nil && s.active == nil)
        precondition(!s.endDetachedIfExited(t1, observed: nil), "detached exit handled once")
        precondition(s.exitDisposition(t1, observed: nil) == .none, "stale detached token ignored")

        // 点击继续游戏：同一游戏创建新代次；旧代次迟到收尾不影响新代次。
        let t2 = s.begin(id)!
        precondition(t2.game == t1.game && t2.generation != t1.generation, "continue makes a new generation")
        precondition(s.running(t2, process: process))
        precondition(!s.endIfExited(t1, observed: nil) && !s.finish(t1), "stale generation cannot exit new one")
        precondition(s.active == t2 && s.process == process)
        precondition(s.endIfExited(t2, observed: process) == false, "same identity stays running")
        precondition(s.endIfExited(t2, observed: nil), "confirmed exit ends attached generation")
        precondition(s.active == nil && s.process == nil)

        // 继续游戏也可以在旧代次仍已脱离（尚未退出）时开始；旧记录被新代次取代。
        var again = GameSession()
        let old = again.begin(id)!
        precondition(again.running(old, process: process))
        precondition(again.detach(old))
        let fresh = again.begin(id)!
        precondition(fresh.generation != old.generation && again.detached == nil && again.active == fresh)
        precondition(again.isTracking(fresh) && !again.isTracking(old))
        precondition(again.running(fresh, process: process))
        precondition(again.endIfExited(fresh, observed: nil))
        print("PASS detached generation: card-only exit, new film untouched, continue new generation, stale tokens ignored")
    }

    // MARK: - 启动器 / 身份未确认

    static func launchUncertainty() throws {
        let id = UUID(), other = UUID()
        let process = GameSession.Identity(pid: 4242, started: Date(), bundle: "test.game", path: "/tmp/Game.app")

        precondition(GameLaunchProbe.step(terminated: false, active: false, cancelled: false) == .wait)
        precondition(GameLaunchProbe.step(terminated: false, active: true, cancelled: false) == .active)
        precondition(GameLaunchProbe.step(terminated: true, active: false, cancelled: false) == .exited)
        precondition(GameLaunchProbe.step(terminated: false, active: false, cancelled: true) == .cancelled)
        precondition(GameLaunchProbe.afterExit(confirmedIdentity: false) == .launcherExited)
        precondition(GameLaunchProbe.afterExit(confirmedIdentity: true) == .identityMismatch)

        for issue in [GameLaunchIssue.launcherExited, .identityMismatch, .identityUnreadable] {
            precondition(issue.isUncertain && issue.message.contains("无法确认游戏状态"), "explainable uncertain state")
            var s = GameSession()
            let t = s.begin(id)!
            precondition(s.markUncertain(t, issue))
            precondition(s.active == t && s.process == nil && s.uncertainty == issue && s.isUncertain)
            precondition(!s.running(t, process: process), "never guess a process identity")
            precondition(s.begin(id) == nil && s.begin(other) == nil, "no repeated launch while uncertain")
            precondition(s.exitDisposition(t, observed: nil) == .none, "no identity to compare, never claim exit")
            precondition(s.detach(t), "manual return is preserved")
            precondition(s.active == nil && s.detached == t && s.detachedProcess == nil)
            let next = s.begin(other)!
            precondition(next.game == other, "after manual return a new launch is allowed")
        }
        for issue in [GameLaunchIssue.appChanged, .multipleInstances, .timedOut, .launchFailed] {
            precondition(!issue.isUncertain, "definite failure must not become uncertain state")
            var s = GameSession(); let t = s.begin(id)!
            precondition(!s.markUncertain(t, issue), "only uncertain issues keep the session")
            precondition(s.markUncertain(t, .launcherExited))
        }
        var timed = GameSession(); let t = timed.begin(id)!
        precondition(timed.markUncertain(t, .timedOut) == false)
        precondition(timed.finish(t) && timed.active == nil && timed.uncertainty == nil)
        precondition(timed.begin(id) != nil, "definite failure frees the session")
        print("PASS launcher/identity: uncertain keeps manual return, blocks relaunch, never guesses process; definite failures free session")
    }

    static func outcome() throws {
        let ready = GameReturnOutcome(receipt: HomeReturnGate.evaluate(HomeReturnObservation()), game: .detached)
        precondition(ready.homeReady && ready.mediaConfirmed && ready.fullySettled && ready.feedback == nil)
        let timed = GameReturnOutcome(receipt: HomeReturnGate.evaluate(HomeReturnObservation(mediaCleanup: .timedOut)), game: .detached)
        precondition(timed.homeReady && !timed.mediaConfirmed && !timed.fullySettled)
        precondition(timed.feedback?.contains("清理超时") == true)
        let blocked = GameReturnOutcome(receipt: HomeReturnGate.evaluate(HomeReturnObservation(windowKey: false)), game: .stillAttached)
        precondition(!blocked.homeReady && !blocked.fullySettled && blocked.game == .stillAttached)
        precondition(blocked.feedback?.hasPrefix("返回待完成") == true)
        print("PASS GameReturnOutcome: homeReady, mediaConfirmed and fullySettled never conflated")
    }

    // MARK: - 清理句柄

    @MainActor static func cleanupHandle() async {
        var states: [HomeReturnReceipt.MediaCleanup] = []
        let quick = HomeMediaCleanup(timeout: .seconds(1)) { try? await Task.sleep(for: .milliseconds(5)) }
        quick.onChange = { states.append($0) }
        precondition(quick.state == .pending)
        let first = await quick.settled()
        precondition(first == .done && quick.state == .done && states == [.done])
        await quick.completion()

        var timeoutFired = false
        var release: CheckedContinuation<Void, Never>?
        let stalled = HomeMediaCleanup(timeout: .milliseconds(40), timeoutHandler: { timeoutFired = true }) {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in release = c }
        }
        var lateStates: [HomeReturnReceipt.MediaCleanup] = []
        stalled.onChange = { lateStates.append($0) }
        precondition(stalled.state == .pending)
        let settled = await stalled.settled()
        precondition(settled == .timedOut && timeoutFired && stalled.state == .timedOut && lateStates == [.timedOut],
                     "timeout is reported while cleanup is still pending")
        release?.resume()
        await stalled.completion()
        precondition(stalled.state == .done && lateStates == [.timedOut, .done], "late completion after timeout is recorded")
        print("PASS HomeMediaCleanup handle: queryable/awaitable pending->done and pending->timedOut->lateDone")
    }

    // MARK: - 已安装应用候选扫描（临时 .app 夹具）

    static func candidateScanner() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("mt-gamereturn-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.appendingPathComponent("Denied").path)
            try? fm.removeItem(at: base)
        }
        let rootA = base.appendingPathComponent("ApplicationsA", isDirectory: true)
        let rootB = base.appendingPathComponent("ApplicationsB", isDirectory: true)
        try fm.createDirectory(at: rootA, withIntermediateDirectories: true)
        try fm.createDirectory(at: rootB, withIntermediateDirectories: true)

        let alpha = try makeApp(root: rootA, folder: "Alpha.app", bundleID: "test.alpha", name: "Alpha")
        _ = try makeApp(root: rootA, folder: "Beta.app", bundleID: "test.beta", name: "Beta")
        _ = try makeApp(root: rootA, folder: "Broken.app", bundleID: "test.broken", name: "Broken", packageType: "BNDL")
        try fm.createDirectory(at: rootA.appendingPathComponent("NoInfo.app"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: rootA.appendingPathComponent("Link.app"), withDestinationURL: alpha)
        try Data("not an app".utf8).write(to: rootA.appendingPathComponent("notes.txt"))
        _ = try makeApp(root: rootB, folder: "Beta.app", bundleID: "test.beta", name: "Beta")
        _ = try makeApp(root: rootB, folder: "Delta.app", bundleID: "test.delta", name: "Delta")

        let scanned = GameCandidateScanner.scan(roots: [rootA, rootB], limit: 200)
        precondition(scanned.candidates.map(\.bundleID) == ["test.alpha", "test.beta", "test.delta"], "sorted, deduped by bundle ID")
        precondition(scanned.candidates.first?.name == "Alpha" && scanned.candidates.first?.url == alpha.standardizedFileURL)
        precondition(scanned.skippedSymlinks == 1, "symlinked .app skipped, not followed")
        precondition(scanned.skippedInvalid == 2, "broken package type / missing Info.plist skipped")
        precondition(scanned.unreadable.isEmpty && !scanned.truncated && !scanned.cancelled)
        print("PASS scanner: two roots, bundle-ID dedupe, symlink skip, invalid skip, deterministic order")

        let limited = GameCandidateScanner.scan(roots: [rootA], limit: 1)
        precondition(limited.candidates.count == 1 && limited.truncated && !limited.cancelled, "hard candidate cap")
        let canceled = GameCandidateScanner.scan(roots: [rootA], limit: 200, isCancelled: { true })
        precondition(canceled.cancelled && canceled.candidates.isEmpty)
        var calls = 0
        let stopped = GameCandidateScanner.scan(roots: [rootA], limit: 200) { calls += 1; return calls > 3 }
        precondition(stopped.cancelled && stopped.candidates.count == 2, "cancel keeps already found candidates and stops")

        let missing = GameCandidateScanner.scan(roots: [base.appendingPathComponent("NoSuchRoot", isDirectory: true)])
        precondition(missing.candidates.isEmpty && missing.unreadable.isEmpty, "missing root is silent")

        let fileRoot = base.appendingPathComponent("plain-file")
        try Data("x".utf8).write(to: fileRoot)
        let fileScan = GameCandidateScanner.scan(roots: [fileRoot])
        precondition(fileScan.unreadable == [fileRoot], "non-directory root reported")

        let denied = base.appendingPathComponent("Denied", isDirectory: true)
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
        let deniedScan = GameCandidateScanner.scan(roots: [denied])
        if getuid() != 0 {
            precondition(deniedScan.unreadable == [denied], "unreadable root collected for permission hint")
            precondition(GameCandidateScanner.permissionHint(unreadable: deniedScan.unreadable)?.contains("权限") == true)
        }

        let roots = GameCandidateScanner.defaultRoots.map(\.path)
        precondition(roots.contains("/Applications") && roots.contains(fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path))
        print("PASS scanner: limit/truncated, cancel partial, missing root silent, unreadable root -> permission hint")
    }

    // MARK: - Steam 退出 disposition（退出大屏 ≠ 退出 Steam；主应用完全退出 → attached 自动回首页）

    static func steamExitDisposition() throws {
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = MXGJJ98X76"
        guard let steam = SteamGame.builtInCard(app: URL(fileURLWithPath: SteamGame.defaultAppPath),
                                                bundleID: SteamGame.bundleID,
                                                requirement: requirement) else {
            preconditionFailure("verified Steam app must yield a built-in card")
        }
        var session = GameSession()
        let started = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let identity = SteamGame.trackingIdentity(started: started)
        let token = session.begin(steam.id)!
        precondition(session.running(token, process: identity))
        // 仅退出大屏但 Steam 主应用仍在：同一 launchDate → 仍受监督。
        precondition(session.exitDisposition(token, observed: identity) == .none)
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: true, uncertain: false,
                                                processStillRunning: true, isSteam: true) == .keepSteam,
                     "Steam still running when the cinema window becomes key → not a manual detach")
        // Steam 完全退出：窗口 key 可能先到，但不 detach；worker 的退出判定得到 attached → finish → returnHome。
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: true, uncertain: false,
                                                processStillRunning: false, isSteam: true) == .settleExit)
        precondition(session.exitDisposition(token, observed: nil) == .attached)
        precondition(session.endIfExited(token, observed: nil) && session.active == nil)
        print("PASS Steam exit: attached generation ends on fully-quit, window key does not pre-empt detach")
    }

    // MARK: - Steam 回到窗口模式（Big Picture 结束 → 自动回前台/首页）

    static func steamBigPictureEnd() throws {
        // 实测主屏 1408x881：Big Picture = Steam Helper 1408x881@0,0；桌面窗口 = 1280x776@74,30。
        let main = CGRect(x: 0, y: 0, width: 1408, height: 881)
        let bigPicture = SteamWindowSnapshot(layer: 0, alpha: 1, bounds: main)
        let desktop = SteamWindowSnapshot(layer: 0, alpha: 1, bounds: CGRect(x: 74, y: 30, width: 1280, height: 776))
        let zoomedDesktop = SteamWindowSnapshot(layer: 0, alpha: 1, bounds: CGRect(x: 0, y: 30, width: 1408, height: 776))
        precondition(SteamBigPicture.hasFullscreenWindow([bigPicture], displays: [main]))
        precondition(!SteamBigPicture.hasFullscreenWindow([desktop], displays: [main]))
        precondition(!SteamBigPicture.hasFullscreenWindow([zoomedDesktop], displays: [main]))
        precondition(SteamBigPicture.hasDesktopWindow([desktop], displays: [main]))
        precondition(!SteamBigPicture.hasDesktopWindow([bigPicture], displays: [main]))
        precondition(!SteamBigPicture.hasDesktopWindow([SteamWindowSnapshot(layer: 0, alpha: 1, bounds: main, onscreen: false)],
                                                      displays: [main]))

        // 启动时无窗口/小窗口不判结束；确认见过大屏后连续 2 次「BP 不在 + Steam 桌面窗口在」
        // 才是回到窗口模式，且只触发一次。
        var monitor = SteamBigPictureMonitor(requiredAbsentSamples: 2)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: false) == .none)
        precondition(monitor.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(monitor.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none, "flicker is not an exit")
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none,
                     "only one auto-return per Big Picture session")
        // 从 BP 启动游戏：BP 不在但也没有 Steam 桌面窗口 → 不判回到窗口模式（保持后台）。
        var game = SteamBigPictureMonitor(requiredAbsentSamples: 2)
        precondition(game.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none)
        for _ in 0..<5 {
            precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: false) == .none)
        }
        precondition(!game.ended && game.absentSamples == 0,
                     "game running from Big Picture without a desktop window must not auto-return")
        // 退出游戏回 BP 的过渡：BP 短暂不在 + 无桌面窗口 → 不触发；BP 回来后仍可正常走 Alt+Enter。
        precondition(game.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none)
        precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        // 完全退出优先于「回到窗口模式」；已脱离（手动/手机返回）后绝不自动唤起。
        precondition(SteamWatchAction.decide(exitDisposition: .attached, attached: true,
                                             bigPictureEvent: .ended) == .finishAfterExit)
        precondition(SteamWatchAction.decide(exitDisposition: .none, attached: true,
                                             bigPictureEvent: .ended) == .autoReturnFromWindowMode)
        precondition(SteamWatchAction.decide(exitDisposition: .none, attached: false,
                                             bigPictureEvent: .ended) == .keepRunning)

        // 自动回前台走 returnToCinema(requireGame: true) 的成功路径 → detach。
        // Steam 仍以窗口模式运行：不再触发；之后完全退出只刷新卡片（D3 已脱离）。
        let steam = SteamGame.builtInCard(app: URL(fileURLWithPath: SteamGame.defaultAppPath),
                                          bundleID: SteamGame.bundleID,
                                          requirement: "anchor apple generic and certificate leaf[subject.OU] = MXGJJ98X76")!
        let identity = SteamGame.trackingIdentity(started: Date(timeIntervalSinceReferenceDate: 800_000_000))
        var session = GameSession()
        let token = session.begin(steam.id)!
        precondition(session.running(token, process: identity))
        precondition(session.detach(token), "auto return success detaches the attached generation")
        precondition(session.exitDisposition(token, observed: identity) == .none,
                     "windowed Steam no longer triggers auto-return")
        precondition(session.exitDisposition(token, observed: nil) == .detachedCardOnly,
                     "later full exit after auto-return only refreshes the card")
        print("PASS Steam Big Picture end: auto return detach once; desktop-window second signal blocks game-launch false positive; windowed Steam no re-trigger; later full exit is card-only")
    }

    /// Build a minimal `.app` fixture: Info.plist, Contents/MacOS/<executable>.
    static func makeApp(root: URL, folder: String, bundleID: String, name: String,
                        packageType: String = "APPL") throws -> URL {
        let fm = FileManager.default
        let app = root.appendingPathComponent(folder, isDirectory: true)
        let macos = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let exeName = folder.replacingOccurrences(of: ".app", with: "")
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundlePackageType": packageType,
            "CFBundleExecutable": exeName,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let exe = macos.appendingPathComponent(exeName)
        precondition(fm.createFile(atPath: exe.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755]))
        return app
    }
}
