// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct GameChecks {
    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = dir.appendingPathComponent("games.json")
        var store = try GameCatalog(file: file)
        precondition(store.cards.isEmpty)
        let a = try store.add(name: "  First  ", bundleID: "test.first", app: dir.appendingPathComponent("A.app"))
        let b = try store.add(name: "Second", bundleID: "test.second", app: dir.appendingPathComponent("B.app"))
        precondition(store.cards.first?.name == "First" && !a.isInstalled)
        try store.move(b.id, to: 0)
        try store.rename(a.id, to: "Renamed")
        let restored = try GameCatalog(file: file)
        precondition(restored.cards.map(\.id) == [b.id, a.id] && restored.cards.last?.name == "Renamed")
        print("PASS order, rename, stable IDs, missing app retained")
        do { _ = try store.add(name: "Other", bundleID: "test.first", app: a.app); fatalError() }
        catch GameCatalog.Issue.duplicate { }
        do { _ = try store.add(name: "Bad", bundleID: "test.bad", app: dir.appendingPathComponent("bad.command")); fatalError() }
        catch GameCatalog.Issue.invalid { }
        do { try store.rename(a.id, to: "\n"); fatalError() } catch GameCatalog.Issue.invalid { }
        do { try store.move(a.id, to: 4); fatalError() } catch GameCatalog.Issue.invalid { }
        precondition(store.cards == restored.cards)
        try store.remove(a.id)
        precondition(store.cards == [b])
        var stale = restored
        do { try stale.remove(b.id); fatalError() } catch GameCatalog.Issue.changed { }
        let fresh = try GameCatalog(file: file)
        precondition(fresh.cards == [b] && stale.cards == restored.cards)
        print("PASS stale store cannot overwrite a newer catalog")
        print("PASS invalid mutations rejected, remove only changes catalog")
        try JSONEncoder().encode([a]).write(to: file)
        let legacy = try GameCatalog(file: file)
        precondition(legacy.cards == [a])
        let future = Data(#"{"version":99,"cards":[]}"#.utf8)
        try future.write(to: file)
        do { _ = try GameCatalog(file: file); fatalError() } catch GameCatalog.Issue.unsupported { }
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == future)
        print("PASS unversioned card array and unsupported version preserved")
        var session = GameSession()
        let one = session.begin(a.id)!
        precondition(session.begin(a.id) == nil && session.begin(b.id) == nil)
        let process = GameSession.Identity(pid: 42, started: Date(), bundle: a.bundleID, path: a.app.path)
        precondition(session.running(one, process: process))
        precondition(!session.endIfExited(one, observed: process))
        let recycled = GameSession.Identity(pid: 42, started: process.started.addingTimeInterval(10), bundle: a.bundleID, path: a.app.path)
        precondition(session.endIfExited(one, observed: recycled))
        precondition(!session.endIfExited(one, observed: nil))
        print("PASS duplicate launches suppressed, same identity retained, recycled PID ended once")
        let two = session.begin(a.id)!
        precondition(session.running(two, process: process))
        precondition(session.finish(two))
        let three = session.begin(b.id)!
        precondition(!session.endIfExited(two, observed: nil) && !session.finish(two))
        precondition(session.active == three && session.finish(three))
        precondition(!session.running(three, process: process))
        print("PASS manual return and stale completion cannot exit a new game")
        try steamCardAndLaunch(dir)
        try steamBigPictureEnd()
    }

    // MARK: - Steam 内置卡 / 大屏幕启动 / 退出判定

    static func steamCardAndLaunch(_ dir: URL) throws {
        let app = URL(fileURLWithPath: SteamGame.defaultAppPath)
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = MXGJJ98X76"

        // RegisteredGame 已核验过的 Steam.app → 固定内置卡（固定 ID/名称/大屏幕模式语义）。
        guard let steam = SteamGame.builtInCard(app: app, bundleID: SteamGame.bundleID,
                                                requirement: requirement) else {
            preconditionFailure("verified Steam app must yield a built-in card")
        }
        precondition(steam.id == SteamGame.cardID && steam.name == "Steam" && steam.bundleID == SteamGame.bundleID)
        precondition(steam.app.path == SteamGame.defaultAppPath && steam.signingRequirement == requirement)
        precondition(SteamGame.isSteam(steam))
        precondition(SteamGame.builtInCard(app: app, bundleID: SteamGame.bundleID, requirement: requirement) == steam,
                     "fixed card identity is stable across reloads")
        // 只认固定路径 + Valve bundle ID + 非空指定要求；其余一律不生成卡片（不伪造安装）。
        precondition(SteamGame.builtInCard(app: URL(fileURLWithPath: "/Applications/Other.app"),
                                           bundleID: SteamGame.bundleID, requirement: requirement) == nil)
        precondition(SteamGame.builtInCard(app: app, bundleID: "com.example.other", requirement: requirement) == nil)
        precondition(SteamGame.builtInCard(app: app, bundleID: SteamGame.bundleID, requirement: "") == nil)
        print("PASS Steam built-in card: fixed identity; only fixed /Applications/Steam.app + Valve bundle ID + non-empty requirement")

        // Steam 启动后重执行到 AppBundle 副本：路径/指定要求核验必须同时接受登记路径与副本位置。
        let home = "/Users/tester"
        let relocated = home + SteamGame.relocatedBundleSuffix
        precondition(SteamGame.runtimePathMatches(registeredPath: SteamGame.defaultAppPath,
                                                  runtimePath: SteamGame.defaultAppPath, home: home))
        precondition(SteamGame.runtimePathMatches(registeredPath: SteamGame.defaultAppPath,
                                                  runtimePath: relocated, home: home))
        precondition(!SteamGame.runtimePathMatches(registeredPath: SteamGame.defaultAppPath,
                                                   runtimePath: "/Applications/Other.app", home: home))
        precondition(!SteamGame.runtimePathMatches(registeredPath: SteamGame.defaultAppPath,
                                                   runtimePath: "/tmp" + SteamGame.relocatedBundleSuffix, home: home),
                     "only this user's Steam AppBundle copy, not any path with the same suffix")
        precondition(SteamGame.runtimeVerified(card: steam, bundleID: SteamGame.bundleID,
                                               runtimePath: SteamGame.defaultAppPath,
                                               requirement: requirement, home: home))
        precondition(SteamGame.runtimeVerified(card: steam, bundleID: SteamGame.bundleID,
                                               runtimePath: relocated, requirement: requirement, home: home))
        precondition(!SteamGame.runtimeVerified(card: steam, bundleID: SteamGame.bundleID,
                                                runtimePath: relocated, requirement: requirement + " ",
                                                home: home), "designated requirement mismatch is rejected")
        precondition(!SteamGame.runtimeVerified(card: steam, bundleID: "com.example.other",
                                                runtimePath: relocated, requirement: requirement, home: home))
        precondition(!SteamGame.runtimeVerified(card: steam, bundleID: SteamGame.bundleID,
                                                runtimePath: "/tmp/Steam", requirement: requirement, home: home))
        precondition(!SteamGame.runtimeVerified(card: steam, bundleID: SteamGame.bundleID,
                                                runtimePath: relocated, requirement: nil, home: home))
        print("PASS Steam runtime verification: registered path or own Steam.AppBundle copy + matching designated requirement")

        let regular = GameCard(id: UUID(), name: "Regular", bundleID: "test.regular",
                               app: dir.appendingPathComponent("Regular.app"), signingRequirement: nil)
        precondition(GameLaunchStrategy.forCard(steam) == .steamBigPicture)
        precondition(GameLaunchStrategy.forCard(regular) == .application)
        precondition(SteamGame.bigPictureURL.absoluteString == "steam://open/bigpicture")
        precondition(SteamGame.launchTimeout == .seconds(60))
        precondition(GameLaunchStrategy.steamBigPicture.launchTimeout(standard: .seconds(15)) == .seconds(60))
        precondition(GameLaunchStrategy.application.launchTimeout(standard: .seconds(15)) == .seconds(15),
                     "regular game launch timeout unchanged")
        precondition(!GameLaunchStrategy.steamBigPicture.requiresLocalConfirmation,
                     "Steam card must launch directly (no NSAlert sheet) for gamepad-only users")
        precondition(GameLaunchStrategy.application.requiresLocalConfirmation,
                     "user-added games keep the local confirmation sheet")
        print("PASS Steam card confirmation: built-in Steam launches directly without a keyboard-only sheet; regular games still require local confirmation")
        print("PASS Steam launch strategy: only Steam uses big-picture URL with a 60s cold-start budget; regular games unchanged")

        let started = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let identity = SteamGame.trackingIdentity(started: started)
        precondition(identity.bundle == SteamGame.bundleID && identity.path == SteamGame.trackingPath && identity.pid == 0)
        precondition(SteamGame.sameInstance(observed: started.addingTimeInterval(0.002), expected: started))
        precondition(!SteamGame.sameInstance(observed: started.addingTimeInterval(0.2), expected: started),
                     "a relaunched Steam has a new launchDate")
        precondition(!SteamGame.sameInstance(observed: nil, expected: started))

        var steamSession = GameSession()
        let token = steamSession.begin(steam.id)!
        precondition(steamSession.running(token, process: identity))
        precondition(steamSession.exitDisposition(token, observed: identity) == .none,
                     "same launchDate = same running Steam instance")
        precondition(steamSession.exitDisposition(token, observed: nil) == .attached,
                     "Steam fully gone → attached exit → finish → returnHome")
        precondition(steamSession.endIfExited(token, observed: nil))
        let detachedToken = steamSession.begin(steam.id)!
        precondition(steamSession.running(detachedToken, process: identity) && steamSession.detach(detachedToken))
        precondition(steamSession.exitDisposition(detachedToken, observed: nil) == .detachedCardOnly,
                     "detached generation keeps card-only refresh")
        print("PASS Steam exit disposition: launchDate identity; alive→none, fully gone→attached home return, detached→card only")

        precondition(GameWindowKeyPolicy.decide(hasActiveToken: false, processConfirmed: false, uncertain: false,
                                                processStillRunning: false, isSteam: false) == .ignore)
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: false, uncertain: false,
                                                processStillRunning: true, isSteam: true) == .ignore,
                     "launch in flight: window key does not detach")
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: false, uncertain: true,
                                                processStillRunning: false, isSteam: true) == .detachUncertain,
                     "uncertain keeps the manual return hatch")
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: true, uncertain: false,
                                                processStillRunning: true, isSteam: true) == .keepSteam,
                     "Steam startup/exit focus wobble must not detach")
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: true, uncertain: false,
                                                processStillRunning: true, isSteam: false) == .detach,
                     "ordinary game: switching to cinema window remains manual detach")
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: true, uncertain: false,
                                                processStillRunning: false, isSteam: true) == .settleExit,
                     "Steam exited → let worker finish → returnHome")
        precondition(GameWindowKeyPolicy.decide(hasActiveToken: true, processConfirmed: true, uncertain: false,
                                                processStillRunning: false, isSteam: false) == .settleExit,
                     "game exited → let worker finish → returnHome")
        print("PASS window-key policy: Steam focus wobble ignored, exit handed to worker, regular detach preserved, uncertain escape kept")
    }

    // MARK: - Steam Big Picture 结束检测（回到窗口模式 → 自动回前台/首页）

    static func steamBigPictureEnd() throws {
        // 实测（CG 坐标）：主屏 0,0 1408x881 + 副屏 1408,0 1920x1080。
        let main = CGRect(x: 0, y: 0, width: 1408, height: 881)
        let second = CGRect(x: 1408, y: 0, width: 1920, height: 1080)
        let displays = [main, second]
        func win(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                 layer: Int = 0, alpha: Double = 1, onscreen: Bool = true) -> SteamWindowSnapshot {
            SteamWindowSnapshot(layer: layer, alpha: alpha, bounds: CGRect(x: x, y: y, width: w, height: h),
                                onscreen: onscreen)
        }

        // Big Picture 窗口（Steam Helper，1408x881@0,0，layer 0 / alpha 1）→ 是。
        precondition(SteamBigPicture.hasFullscreenWindow([win(0, 0, 1408, 881)], displays: displays))
        // 副屏上的 Big Picture（1920x1080@1408,0）也算。
        precondition(SteamBigPicture.hasFullscreenWindow([win(1408, 0, 1920, 1080)], displays: displays))
        // 桌面窗口 1280x776@74,30（80% 主屏）不是大屏。
        precondition(!SteamBigPicture.hasFullscreenWindow([win(74, 30, 1280, 776)], displays: displays))
        // 桌面窗口缩到可见区域（菜单栏 30pt 留空）1408x776 也不是大屏。
        precondition(!SteamBigPicture.hasFullscreenWindow([win(0, 30, 1408, 776)], displays: displays))
        // 启动/退出动画里的小窗口与瞬态 1408x881@1333,0（不覆盖任何显示器）不算。
        precondition(!SteamBigPicture.hasFullscreenWindow(
            [win(-15000, 15880, 1, 1), win(0, 0, 1, 1), win(1333, 0, 1408, 881)], displays: displays))
        // layer / alpha 不对不算；空列表、无显示器不算。
        precondition(!SteamBigPicture.hasFullscreenWindow([win(0, 0, 1408, 881, layer: 1)], displays: displays))
        precondition(!SteamBigPicture.hasFullscreenWindow([win(0, 0, 1408, 881, alpha: 0.0)], displays: displays))
        precondition(!SteamBigPicture.hasFullscreenWindow([], displays: displays))
        precondition(!SteamBigPicture.hasFullscreenWindow([win(0, 0, 1408, 881)], displays: []))
        // 0.5pt 取整误差仍算覆盖（交集面积 ≥97%）。
        precondition(SteamBigPicture.coversDisplay(CGRect(x: 0.5, y: 0, width: 1408, height: 881), main))
        print("PASS Steam Big Picture geometry: only a full-display Steam layer-0 window counts; 80%/88% window, 1x1, wrong layer/alpha and 1408@1333 transition rejected")

        // 第二信号：Steam 桌面主窗口（on-screen、1280x776@74,30）→ 是；
        // 全屏 BP、与显示器同尺寸的滑动过渡窗、Toast、1x1/200x198 小窗、其它 Space 窗口不算。
        precondition(SteamBigPicture.hasDesktopWindow([win(74, 30, 1280, 776)], displays: displays))
        precondition(SteamBigPicture.hasDesktopWindow([win(74, 30, 1280, 776), win(0, 0, 1408, 881)], displays: displays),
                     "desktop window is detected alongside BP (only used when BP is absent)")
        precondition(SteamBigPicture.hasDesktopWindow([win(0, 30, 1408, 776)], displays: displays),
                     "zoomed desktop window (menu bar gap) still counts as a desktop window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(0, 0, 1408, 881)], displays: displays),
                     "fullscreen BP is not a desktop window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(0, 0, 1408, 881, onscreen: false)], displays: displays))
        precondition(!SteamBigPicture.hasDesktopWindow([win(74, 30, 1280, 776, onscreen: false)], displays: displays),
                     "hidden/other-space window is not an on-screen desktop window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(0, 0, 1408, 32, alpha: 0)], displays: displays))
        precondition(!SteamBigPicture.hasDesktopWindow([win(1125, 30, 283, 70, layer: 3)], displays: displays),
                     "toast is not a desktop window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(0, 0, 1, 1)], displays: displays))
        precondition(!SteamBigPicture.hasDesktopWindow([win(0, 381, 200, 198)], displays: displays),
                     "small popup is not the main window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(1333, 0, 1408, 881)], displays: displays),
                     "sliding display-sized BP transition window is not a desktop window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(-1299, 0, 1408, 881)], displays: displays),
                     "sliding BP window at -1299 during game launch is not a desktop window")
        precondition(!SteamBigPicture.hasDesktopWindow([win(0, 0, 1920, 1080, onscreen: false)], displays: displays))
        print("PASS Steam desktop-window signal: on-screen windowed Steam main window only; BP, display-sized sliding windows, toast and popups rejected")

        // 窗口 owner 的进程路径（不依赖本地化名字/标题）。
        let home = "/Users/tester"
        precondition(SteamGame.isSteamProcessPath("/Applications/Steam.app/Contents/MacOS/steam_osx", home: home))
        precondition(SteamGame.isSteamProcessPath(home + SteamGame.relocatedBundleSuffix + "/Contents/MacOS/steam_osx", home: home))
        precondition(SteamGame.isSteamProcessPath(
            home + SteamGame.relocatedBundleSuffix + "/Contents/Frameworks/Steam Helper.app/Contents/MacOS/Steam Helper",
            home: home))
        precondition(!SteamGame.isSteamProcessPath("/Applications/Other.app/Contents/MacOS/steam_osx", home: home))
        precondition(!SteamGame.isSteamProcessPath("/tmp" + SteamGame.relocatedBundleSuffix + "/Contents/MacOS/steam_osx", home: home))
        precondition(!SteamGame.isSteamProcessPath("/Users/tester/SteamHelper", home: home))
        precondition(!SteamGame.isSteamProcessPath("", home: home))
        print("PASS Steam window owner path: /Applications/Steam.app or own Steam.AppBundle (main + Steam Helper) only")

        var monitor = SteamBigPictureMonitor(requiredAbsentSamples: 2)
        // 启动阶段没看到全屏大屏窗口（无窗口/小窗口/桌面窗口）→ 永不判结束。
        for _ in 0..<5 {
            precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: false) == .none)
        }
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(!monitor.hasSeenBigPicture && !monitor.ended)
        // 首次看到 Big Picture 全屏窗口 → 布防。
        precondition(monitor.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none
            && monitor.hasSeenBigPicture)
        // 单次短暂缺窗（flicker）不算结束；再次看到后清零缺窗计数。
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(monitor.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none
            && monitor.absentSamples == 0)
        // 连续 2 次「BP 不在 + Steam 桌面窗口在」→ 回到窗口模式，只触发一次。
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        precondition(monitor.ended && monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none,
                     "ended must trigger exactly once")
        // 再次进入大屏 → reentered 重新布防；再次连续缺窗才会再次 ended。
        precondition(monitor.observe(bigPicturePresent: true, desktopWindowPresent: false) == .reentered && !monitor.ended)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(monitor.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        var single = SteamBigPictureMonitor(requiredAbsentSamples: 1)
        precondition(single.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none)
        precondition(single.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        print("PASS Steam Big Picture monitor: unarmed before first full-screen window; 2 BP-absent+desktop samples → ended once; flicker/reenter re-arm")

        // 从 Big Picture 启动 Steam 游戏（本机实测 东方夜雀食堂）：BP 窗口通常仍在 optionAll
        // （onscreen=false）→ 第一信号 true；即使某版本把 BP 窗口销毁，也没有 Steam 桌面窗口
        // → 第二信号 false，必须保持后台不唤起。退出游戏回 BP 的过渡（BP 约 2.5s 不在）同样不触发。
        var game = SteamBigPictureMonitor(requiredAbsentSamples: 2)
        precondition(game.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none)
        for _ in 0..<6 {
            precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: false) == .none)
            precondition(game.absentSamples == 0 && !game.ended,
                         "BP gone with no desktop window (Steam game running): keep background")
        }
        // 退出游戏回 BP 的过渡：BP 短暂不在、无桌面窗口 → 不误触发；BP 回来重置。
        precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: false) == .none && !game.ended)
        precondition(game.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none && !game.ended)
        // 真正 Alt+Enter 回到窗口模式：BP 不在 + Steam 桌面窗口在 → 连续 2 次 → ended。
        precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(game.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        // 中途桌面窗口也消失 → 缺窗计数清零，不结束。
        var mixed = SteamBigPictureMonitor(requiredAbsentSamples: 2)
        precondition(mixed.observe(bigPicturePresent: true, desktopWindowPresent: false) == .none)
        precondition(mixed.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none && mixed.absentSamples == 1)
        precondition(mixed.observe(bigPicturePresent: false, desktopWindowPresent: false) == .none
            && mixed.absentSamples == 0 && !mixed.ended)
        precondition(mixed.observe(bigPicturePresent: false, desktopWindowPresent: true) == .none)
        precondition(mixed.observe(bigPicturePresent: false, desktopWindowPresent: true) == .ended)
        print("PASS Steam Big Picture second signal: BP-absent without desktop window (game launch / game-exit gap) never auto-returns; desktop window still triggers Alt+Enter path")

        // 收尾优先级：完全退出 > 回到窗口模式 > 不动作；已脱离的会话绝不自动唤起。
        precondition(SteamWatchAction.decide(exitDisposition: .attached, attached: true,
                                             bigPictureEvent: .ended) == .finishAfterExit,
                     "full exit wins over Big Picture end even in the same poll")
        precondition(SteamWatchAction.decide(exitDisposition: .attached, attached: true,
                                             bigPictureEvent: .none) == .finishAfterExit)
        precondition(SteamWatchAction.decide(exitDisposition: .none, attached: true,
                                             bigPictureEvent: .ended) == .autoReturnFromWindowMode)
        precondition(SteamWatchAction.decide(exitDisposition: .none, attached: false,
                                             bigPictureEvent: .ended) == .keepRunning,
                     "detached (manual/phone return) is never auto-returned again")
        precondition(SteamWatchAction.decide(exitDisposition: .detachedCardOnly, attached: false,
                                             bigPictureEvent: .none) == .refreshDetachedCard)
        precondition(SteamWatchAction.decide(exitDisposition: .none, attached: true,
                                             bigPictureEvent: .none) == .keepRunning)
        precondition(SteamWatchAction.decide(exitDisposition: .none, attached: true,
                                             bigPictureEvent: .reentered) == .keepRunning)
        print("PASS Steam watch action priority: full exit beats Big Picture end; attached BP-end auto-returns; detached never auto-returns")

        // 回到窗口模式 → 自动回前台走 returnToCinema(requireGame: true) 的 detach 语义：
        // 会话脱离后 Steam 仍运行不再触发；之后完全退出只刷新卡片。
        let steam = SteamGame.builtInCard(app: URL(fileURLWithPath: SteamGame.defaultAppPath),
                                          bundleID: SteamGame.bundleID, requirement: "REQ")!
        let identity = SteamGame.trackingIdentity(started: Date(timeIntervalSinceReferenceDate: 900_000_000))
        var session = GameSession()
        let token = session.begin(steam.id)!
        precondition(session.running(token, process: identity))
        precondition(session.detach(token), "BP ended → returnToCinema success → detached")
        precondition(session.exitDisposition(token, observed: identity) == .none,
                     "Steam still in windowed mode: no second auto-return")
        precondition(session.exitDisposition(token, observed: nil) == .detachedCardOnly,
                     "later full Steam exit after auto-return only refreshes the card")
        print("PASS Steam Big Picture auto return: ended → returnToCinema detach; windowed Steam no re-trigger; later full exit is card-only")
    }
}
