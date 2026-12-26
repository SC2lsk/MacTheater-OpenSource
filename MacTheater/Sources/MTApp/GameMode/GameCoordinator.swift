// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import Darwin
import M13Shell

/// Single-application games only. G1 leaves the cinema window available behind
/// the game so that switching back is always possible without the controller.
@MainActor final class GameCoordinator {
    let library: GameLibrary
    /// ShellApp 注入的回家入口：返回完整回执（首页可见/可输入 + 媒体清理分开）。
    var returnHome: HomeReturnHandler?
    /// 可测试参数：2 秒 key-window 等待、5 秒清理超时、25 ms 轮询、15 秒启动身份确认。
    var timing = HomeReturnTiming()
    private let suspend: (Bool) -> Void
    private var session = GameSession()
    private var worker: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var activation: NSObjectProtocol?
    private var returning = false
    /// 当前会话是否为 Steam 卡：决定窗口 key 是否算手动脱离、退出如何观察。
    private var activeIsSteam = false
    private let companion = GameCompanion()

    func emergencyReturn() {
        guard !returning, session.active != nil || NSApp.isActive else { return }
        Task { @MainActor [weak self] in _ = await self?.returnToCinema(requireGame: false) }
    }

    /// 返回影院。`homeReady` 只代表首页可见且可输入；`mediaCleanup` 是独立字段（pending/
    /// timedOut 绝不写成已停）。没有把两者混在一起的裸 `success`：窗口不可见、被 sheet/modal/
    /// 管理窗口挡住或媒体清理超时时，调用方都拿不到「已全部收尾」。
    /// 只有 `homeReady` 才把当前这一代标为已脱离（D3：游戏继续跑，退出只更新卡片）。
    func returnToCinema(requireGame: Bool) async -> GameReturnOutcome {
        let token = session.active
        let before: GameReturnGameState = token == nil ? .noGame : .stillAttached
        guard !returning else { return .init(receipt: .rejected(.returning), game: before) }
        guard !requireGame || token != nil else { return .init(receipt: .rejected(.noGame), game: .noGame) }
        guard let returnHome, library.window != nil else {
            return .init(receipt: .rejected(.windowNotReady), game: before)
        }
        returning = true
        defer { returning = false }
        let receipt = await returnHome(timing)
        guard receipt.homeReady else {
            // 请求未确认：保留原游戏会话（仍可重试/手动返回），把「返回待完成」原因交给管理窗口与手机。
            library.message = receipt.userMessage
            return .init(receipt: receipt, game: before)
        }
        library.message = receipt.userMessage
        guard let token else { return .init(receipt: receipt, game: .noGame) }
        guard session.detach(token) else {
            // 等待期间这一代已自行退出/被收尾：不把「已脱离」写给不存在的代次，也不声称成功接管。
            return .init(receipt: receipt, game: session.active == nil ? .noGame : .stillAttached)
        }
        afterDetach()
        return .init(receipt: receipt, game: .detached)
    }

    init(file: URL, suspend: @escaping (Bool) -> Void) {
        library = GameLibrary(file: file)
        self.suspend = suspend
        library.launch = { [weak self] card in self?.requestLaunch(card) }
    }

    func bind(_ window: NSWindow) {
        library.window = window
        activation = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
            object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.returning, let token = self.session.active else { return }
                    // 用户切回影院窗口（或从「无法确认游戏状态」提示回到影院）：普通游戏仍视作手动脱离。
                    // 但 Steam 进入/退出大屏、自更新都会短暂把焦点还回影院窗口；2 秒轮询发现 Steam
                    // 完全退出前窗口可能先变 key。此时不能 detach（会错过自动回首页），交给 worker 的
                    // 退出判定走 finish → returnHome。若进程已退出，也让 worker 收尾。
                    let decision = GameWindowKeyPolicy.decide(
                        hasActiveToken: true,
                        processConfirmed: self.session.process != nil,
                        uncertain: self.session.uncertainty != nil,
                        processStillRunning: self.trackedProcessStillRunning(),
                        isSteam: self.activeIsSteam)
                    switch decision {
                    case .detach, .detachUncertain:
                        self.detachToCinema(token)
                    case .ignore, .keepSteam, .settleExit:
                        break
                    }
                }
            }
    }

    func stop() {
        if let activation { NotificationCenter.default.removeObserver(activation); self.activation = nil }
        if let token = session.active { finish(token, activate: false) }
        worker?.cancel(); timeout?.cancel()
    }

    private func identity(_ app: NSRunningApplication) -> GameSession.Identity? {
        guard !app.isTerminated, let date = app.launchDate, let bundle = app.bundleIdentifier,
              let url = app.bundleURL else { return nil }
        return .init(pid: app.processIdentifier, started: date, bundle: bundle, path: url.standardizedFileURL.path)
    }

    /// User-added applications still require the local sheet because legacy remote buttons are
    /// indistinguishable from local selection in the shell. The built-in Steam card is different:
    /// selecting it is already a deliberate local choice, and its fixed, signature-verified Big
    /// Picture target must not hide behind a keyboard/mouse-only NSAlert sheet (a gamepad-only
    /// user could never confirm it).
    private func requestLaunch(_ card: GameCard) {
        if !GameLaunchStrategy.forCard(card).requiresLocalConfirmation {
            begin(card)
            return
        }
        confirmLaunch(card)
    }

    private func confirmLaunch(_ card: GameCard) {
        if session.isUncertain {
            library.message = session.uncertainty?.message
            return
        }
        guard !returning, session.active == nil, let window = library.window, window.isKeyWindow,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        let steam = SteamGame.isSteam(card)
        let alert = NSAlert()
        alert.messageText = steam ? "打开 Steam 大屏幕模式？" : "打开“\(card.name)”？"
        alert.informativeText = steam
            ? "\(card.app.path)\n游戏期间暂停投屏；Steam 完全退出后自动回到影院首页。可用手柄长按返回键或手机「返回影院」提前返回。"
            : "\(card.app.path)\n游戏期间暂停投屏。切回影院窗口即可返回，不会退出游戏。"
        alert.addButton(withTitle: "打开"); alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn else { return }
            Task { @MainActor in self?.begin(card) }
        }
    }

    private func begin(_ card: GameCard) {
        guard let window = library.window, window.isKeyWindow, window.attachedSheet == nil,
              NSApp.modalWindow == nil, let token = session.begin(card.id) else { return }
        let strategy = GameLaunchStrategy.forCard(card)
        activeIsSteam = strategy == .steamBigPicture
        library.activeGame = card.id; library.uncertainGame = nil; library.message = nil; library.refreshTiles()
        suspend(true)
        let launchTimeout = strategy.launchTimeout(standard: timing.launchTimeout)
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: launchTimeout) } catch { return }
            guard let self, self.session.active == token else { return }
            self.failLaunch(token, .timedOut)
        }
        worker = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let checked = try await Task.detached(priority: .userInitiated) { try RegisteredGame(card.app) }.value
                guard self.session.active == token, !Task.isCancelled else { return }
                guard checked.matches(card), self.library.contains(card), window.isKeyWindow,
                      window.attachedSheet == nil else { throw GameLaunchIssue.appChanged }
                switch strategy {
                case .application:
                    try await self.launchApplication(card, checked: checked, token: token)
                case .steamBigPicture:
                    try await self.launchSteam(card, token: token)
                }
            } catch is CancellationError { return }
            catch let issue as GameLaunchIssue { self.failLaunch(token, issue) }
            catch { self.failLaunch(token, .launchFailed) }
        }
    }

    /// 普通游戏既有启动路径（行为不变）：已运行实例 activate / NSWorkspace.openApplication →
    /// 等前台 → 身份确认 → 2 秒退出轮询。
    private func launchApplication(_ card: GameCard, checked: RegisteredGame,
                                   token: GameSession.Token) async throws {
        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: card.bundleID)
            .filter { !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == card.app.path }
        guard matches.count <= 1 else { throw GameLaunchIssue.multipleInstances }
        let app: NSRunningApplication
        if let existing = matches.first {
            app = existing
            _ = existing.activate(options: [])
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true; config.createsNewApplicationInstance = false
            do { app = try await NSWorkspace.shared.openApplication(at: checked.url, configuration: config) }
            catch { throw GameLaunchIssue.launchFailed }
        }
        // 等前台。先看是否已退出：启动器可能把主游戏交接给另一个进程——不猜进程名。
        var becameActive = false
        while !becameActive {
            switch GameLaunchProbe.step(terminated: app.isTerminated, active: app.isActive, cancelled: Task.isCancelled) {
            case .cancelled: return
            case .active: becameActive = true
            case .exited:
                markUncertain(token, GameLaunchProbe.afterExit(confirmedIdentity: false)); return
            case .wait:
                guard session.active == token else { return }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard session.active == token, !Task.isCancelled else { return }
        guard let process = identity(app) else {
            markUncertain(token, .identityUnreadable); return
        }
        guard process.path == card.app.path, process.bundle == card.bundleID,
              session.running(token, process: process) else {
            markUncertain(token, .identityMismatch); return
        }
        try await watch(app, token: token, process: process)
    }

    /// 已确认身份的一代：2 秒轮询退出。`observed == nil` 表示身份不再可读/进程已退出。
    private func watch(_ app: NSRunningApplication, token: GameSession.Token,
                       process: GameSession.Identity) async throws {
        timeout?.cancel(); timeout = nil
        if DevelopmentChannel.enabled && UserDefaults.standard.bool(forKey: "game.recoverAfterCrash") {
            do { try companion.start(token, game: process) }
            catch { library.message = "独立监督未启动，本次仅支持影院运行期间返回。" }
        }
        // The retained application tracks this instance even after PID reuse.
        // 受监督的一代退出 → 收尾回首页；已脱离的旧代次退出 → 只刷新卡片，不打断新播放。
        while !Task.isCancelled, session.isTracking(token) {
            try await Task.sleep(for: .seconds(2))
            let observed = app.isTerminated ? nil : identity(app)
            switch session.exitDisposition(token, observed: observed) {
            case .attached:
                finish(token, activate: true); return
            case .detachedCardOnly:
                if session.endDetachedIfExited(token, observed: observed) { library.refreshTiles() }
                return
            case .none:
                continue
            }
        }
    }

    /// Steam 启动路径：打开 steam://open/bigpicture（未运行则冷启动，桌面模式运行中则切到大屏），
    /// 再按 bundleID 找主应用并核验运行 bundle 的签名要求。不能沿用普通流程：Steam 启动中会重执行到
    /// ~/Library/Application Support/Steam/Steam.AppBundle/Steam（bundleURL 改变、processIdentifier
    /// 变成 -1、isTerminated 不再可靠）。
    private func launchSteam(_ card: GameCard, token: GameSession.Token) async throws {
        let before = NSRunningApplication.runningApplications(withBundleIdentifier: SteamGame.bundleID)
            .filter { !$0.isTerminated }
        guard before.count <= 1 else { throw GameLaunchIssue.multipleInstances }
        guard NSWorkspace.shared.open(SteamGame.bigPictureURL) else { throw GameLaunchIssue.launchFailed }
        var confirmed: GameSession.Identity?
        var sawSteam = false
        var missing = 0
        while confirmed == nil {
            guard !Task.isCancelled, session.active == token else { return }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: SteamGame.bundleID)
                .filter { !$0.isTerminated }
            guard running.count <= 1 else { throw GameLaunchIssue.multipleInstances }
            if running.isEmpty {
                // 冷启动最初几秒可能还没出现；已经见过主应用后连续 3 秒消失才当作启动器退出。
                if sawSteam {
                    missing += 1
                    if missing >= 30 { markUncertain(token, .launcherExited); return }
                }
            } else {
                sawSteam = true; missing = 0
                if let app = running.first, app.isActive {
                    guard let process = steamIdentity(app, card: card) else {
                        markUncertain(token, .identityMismatch); return
                    }
                    confirmed = process
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let process = confirmed, session.running(token, process: process) else {
            markUncertain(token, .identityMismatch); return
        }
        timeout?.cancel(); timeout = nil
        // 独立监督按 GameSession.Identity.pid 复核进程；Steam 的规范身份 pid=0 不适用，跳过。
        // 每 1 秒：先看 Steam 是否完全退出；仍存活且会话仍 attached 时，再看 Big Picture 全屏
        // 窗口是否结束（回到桌面窗口模式）。只有曾确认出现过全屏大屏窗口，且连续 2 次
        // （约 1–2 秒）看不到它，才判「回到窗口模式」→ returnToCinema(requireGame: true)
        // 自动回前台/首页（只触发一次；返回被阻塞时不反复抢前台，再次进入大屏才重新布防）。
        var bigPicture = SteamBigPictureMonitor(requiredAbsentSamples: 2)
        while !Task.isCancelled, session.isTracking(token) {
            try await Task.sleep(for: .seconds(1))
            let observed = steamObservation(started: process.started)
            let disposition = session.exitDisposition(token, observed: observed)
            let attached = session.active == token
            // 先看完全退出：退出优先于「回到窗口模式」；已脱离后不再读大屏窗口、不再自动唤起。
            var event: SteamBigPictureMonitor.Event = .none
            if disposition == .none, attached {
                let signals = steamWindowSignals()
                // 「回到窗口模式」= 大屏窗口不在 + Steam 桌面窗口在（连续 2 次）。从 BP 拉起游戏时
                // 即使 BP 窗口消失、也没有桌面窗口 → 不判结束，保持后台。
                event = bigPicture.observe(bigPicturePresent: signals.bigPicture,
                                           desktopWindowPresent: signals.desktop)
            }
            switch SteamWatchAction.decide(exitDisposition: disposition, attached: attached,
                                           bigPictureEvent: event) {
            case .finishAfterExit:
                finish(token, activate: true); return
            case .refreshDetachedCard:
                if session.endDetachedIfExited(token, observed: observed) { library.refreshTiles() }
                return
            case .autoReturnFromWindowMode:
                restoreCinemaPresentation()
                _ = await returnToCinema(requireGame: true)
            case .keepRunning:
                break
            }
        }
    }

    /// 运行中 Steam 主应用的签名/路径核验 → 稳定跟踪身份。不只信 bundleID：必须位于登记路径
    /// 或 Steam 自更新副本位置，且指定要求（Valve 团队锚点）与 RegisteredGame 核验过的登记要求一致。
    private func steamIdentity(_ app: NSRunningApplication, card: GameCard) -> GameSession.Identity? {
        guard !app.isTerminated, let started = app.launchDate, let bundleID = app.bundleIdentifier,
              let bundleURL = app.bundleURL,
              SteamGame.runtimeVerified(card: card, bundleID: bundleID, runtimePath: bundleURL.path,
                                        requirement: SteamGame.designatedRequirement(at: bundleURL)) else { return nil }
        return SteamGame.trackingIdentity(started: started)
    }

    /// Steam 退出轮询：只看「同一 launchDate 的 Steam 主应用是否仍存在」。Steam 重执行后
    /// NSRunningApplication.isTerminated 不可靠（-1 的陈旧记录一直为 false）；主应用完全退出后
    /// runningApplications(withBundleIdentifier:) 变空。仅退出大屏但 Steam 仍在 → 仍算运行中。
    private func steamObservation(started: Date) -> GameSession.Identity? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: SteamGame.bundleID)
        guard running.contains(where: {
            !$0.isTerminated && SteamGame.sameInstance(observed: $0.launchDate, expected: started)
        }) else { return nil }
        return SteamGame.trackingIdentity(started: started)
    }

    /// 读取一轮 Steam 窗口信号：`bigPicture` = 存在覆盖整块显示器的 Steam 全屏大屏窗口；
    /// `desktop` = 存在 on-screen 的 Steam 桌面窗口（普通窗口尺寸，不是全屏）。
    /// 用 `.optionAll`：其它 Space 的窗口也算（用户临时切到别的 App/桌面时，大屏窗口可能不在
    /// 「当前屏上」；只读 on-screen 会误判为「回到窗口模式」而把影院自动拉出来）。
    /// 只有 Steam 进程自己的窗口参与判定；实测边界见 SteamBigPicture 注释。
    private func steamWindowSignals() -> (bigPicture: Bool, desktop: Bool) {
        let displays = Self.activeDisplayBounds()
        guard !displays.isEmpty,
              let info = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return (false, false) }
        var steamByPid: [Int32: Bool] = [:]
        var windows: [SteamWindowSnapshot] = []
        for entry in info {
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid > 0 else { continue }
            let isSteam: Bool
            if let cached = steamByPid[pid] { isSteam = cached }
            else {
                isSteam = SteamGame.isSteamProcessPath(Self.processPath(pid) ?? "")
                steamByPid[pid] = isSteam
            }
            guard isSteam,
                  let b = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = b["X"] as? Double, let y = b["Y"] as? Double,
                  let w = b["Width"] as? Double, let h = b["Height"] as? Double else { continue }
            windows.append(SteamWindowSnapshot(
                number: entry[kCGWindowNumber as String] as? Int ?? 0,
                layer: entry[kCGWindowLayer as String] as? Int ?? -1,
                alpha: entry[kCGWindowAlpha as String] as? Double ?? 0,
                bounds: CGRect(x: x, y: y, width: w, height: h),
                onscreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false))
        }
        return (SteamBigPicture.hasFullscreenWindow(windows, displays: displays),
                SteamBigPicture.hasDesktopWindow(windows, displays: displays))
    }

    /// 所有活动显示器的 CG 坐标 bounds（与 CGWindowList 的 kCGWindowBounds 同一坐标空间）。
    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            let main = CGDisplayBounds(CGMainDisplayID())
            return main.width > 0 && main.height > 0 ? [main] : []
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    private static func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// 自动回前台前兜底恢复被隐藏/最小化的影院窗口（goHome 内部会 NSApp.activate +
    /// makeKeyAndOrderFront；hidden/最小化状态在这里先恢复，避免只激活不显示）。
    private func restoreCinemaPresentation() {
        if NSApp.isHidden { NSApp.unhide(nil) }
        if let window = library.window, window.isMiniaturized { window.deminiaturize(nil) }
    }

    /// 当前已确认会话的进程是否仍存活且身份一致（窗口 key 判定用：已退出就交给 worker 收尾）。
    private func trackedProcessStillRunning() -> Bool {
        guard let process = session.process else { return false }
        if activeIsSteam { return steamObservation(started: process.started) != nil }
        guard let app = NSRunningApplication(processIdentifier: process.pid), !app.isTerminated,
              let observed = identity(app) else { return false }
        return observed == process
    }

    /// 用户已回到影院（强制返回成功 / 切回影院窗口）：把这一代标为已脱离，不结束游戏。
    /// worker 保留继续观察退出；之后退出只调用 refreshTiles（不 returnHome、不 suspend、不动新代次）。
    @discardableResult
    private func detachToCinema(_ token: GameSession.Token) -> Bool {
        guard session.detach(token) else { return false }
        afterDetach()
        return true
    }

    private func afterDetach() {
        activeIsSteam = false
        companion.detach()
        timeout?.cancel(); timeout = nil
        library.activeGame = nil; library.uncertainGame = nil; library.refreshTiles()
        suspend(false)
    }

    /// 启动后无法确认主游戏身份（启动器退出/身份读不到/身份不符）：
    /// 保留这一代会话用于手动返回（切回窗口、手机、手柄长按），不猜进程、不重复拉起、不自动结束进程。
    private func markUncertain(_ token: GameSession.Token, _ issue: GameLaunchIssue) {
        guard session.markUncertain(token, issue) else { return }
        timeout?.cancel(); timeout = nil
        worker = nil
        library.activeGame = nil
        library.uncertainGame = token.game
        library.message = issue.message
        library.refreshTiles()
        // 保留 suspend(true)/game mode：主游戏可能确实在运行；由用户手动返回后恢复。
        if let window = library.window, window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil {
            let alert = NSAlert()
            alert.messageText = issue.title
            alert.informativeText = issue.message
            alert.beginSheetModal(for: window)
        }
    }

    /// 确定性启动失败（应用变化/多实例/超时/启动调用失败）：结束这一代并恢复首页（超时）。
    private func failLaunch(_ token: GameSession.Token, _ issue: GameLaunchIssue) {
        guard session.active == token else { return }
        library.uncertainGame = nil
        library.message = issue.message
        finish(token, activate: issue.restoresCinema, error: "\(issue.title)：\(issue.message)")
    }

    private func finish(_ token: GameSession.Token, activate: Bool, error: String? = nil) {
        guard session.finish(token) else { return }
        activeIsSteam = false
        companion.detach()
        timeout?.cancel(); timeout = nil; worker?.cancel(); worker = nil
        library.activeGame = nil; library.uncertainGame = nil; library.refreshTiles()
        suspend(false)
        if let error { library.message = error }
        if let error, let window = library.window, window.attachedSheet == nil, window.isKeyWindow {
            let alert = NSAlert(); alert.messageText = error; alert.beginSheetModal(for: window)
        }
        if activate, let returnHome {
            Task { @MainActor [weak self] in
                guard let self, !self.returning, self.session.active == nil else { return }
                // 旧实现还要求 window.isKeyWindow == false：Steam/游戏退出时 macOS 往往已把影院窗口
                // 变 key（didBecomeKey 早于 2 秒轮询到达），那样会跳过 returnHome、停在原页面。
                // 这一代是 attached 结束（不是手动 detach），所以仍发回家请求；窗口已 key 时
                // returnHome 会正常通过 windowKey/inputAvailable 检查，sheet/modal 阻塞会如实报回。
                self.returning = true
                defer { self.returning = false }
                self.restoreCinemaPresentation()
                let receipt = await returnHome(self.timing)
                if !receipt.homeReady { self.library.message = receipt.userMessage }
            }
        }
    }
}
