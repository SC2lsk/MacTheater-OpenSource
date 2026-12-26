// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: ShellApp.swift · 责任: 可退出的模拟首页窗口
import AppKit
import Combine
import ContractKit
import CoreKit
import SwiftUI
import QuartzCore

/// 现场 VX 专用选择：同时校验记录器授权、唯一型号和当代 display ID。不使用数组顺序作为后备。
struct VXScreenCandidate {
    let id: UInt32?
    let name: String
    let builtin: Bool
    let mirrored: Bool

    func isVX() -> Bool {
        let model = name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        // 接受 VX2771 及带连字符后缀的系列名，如 VX2771-4K-MHDU。
        return model == "VX2771" || model.hasPrefix("VX2771-")
    }

    static func selectedIndex(_ raw: String, hasFieldSink: Bool, among screens: [Self]) -> Int? {
        guard hasFieldSink, !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = UInt32(raw), id != 0 else { return nil }
        let matches = screens.indices.filter { !screens[$0].builtin && screens[$0].isVX() }
        guard matches.count == 1, let i = matches.first, screens[i].id == id, !screens[i].mirrored,
              screens.filter({ $0.id == id }).count == 1 else { return nil }
        return i
    }
}

/// 1.5.0「启动先管理窗口」时，首页可见类行为的放行闸门（纯逻辑，可离屏测试）。
///
/// - 正常启动（`startInManagement == false`，默认）：`ordersCinemaOnLaunch == true`。ShellApp 在
///   `window.makeKeyAndOrderFront(nil)` 之后调用 `launchDidShowCinema()`，此后首页可见类通知才放行
///   （与 1.5.0 之前 `backgroundAllowed = true` 的时点一致）。
/// - 先管理启动：影院窗口只创建、不 orderFront；`ordersCinemaOnLaunch == false`，
///   `allowsHomeNotifications` / `allowsHardwareForeground` 保持 false，直到
///   `bindManagementHome` 返回 `homeReady` 回执后 `homeReadyObserved()` 才放行一次。
///   这样 `onHomeReady` / `onBackgroundNASReady` / HDMI 抢前台都不会在用户确认进入前弹出主界面。
@MainActor final class HomeLaunchPresentationGate {
    let startInManagement: Bool
    private(set) var allowsHomeEntry = false

    init(startInManagement: Bool) { self.startInManagement = startInManagement }

    /// 启动阶段是否应由 ShellApp 立刻把影院窗口 `makeKeyAndOrderFront`。
    var ordersCinemaOnLaunch: Bool { !startInManagement }
    /// 是否允许 `onHomeReady` / `onBackgroundNASReady` 等假定首页可见的通知。
    var allowsHomeNotifications: Bool { allowsHomeEntry }
    /// 是否允许 HDMI 边沿抢前台（`foregroundRequests` → `raiseForHardware`）。
    var allowsHardwareForeground: Bool { allowsHomeEntry }

    /// 正常启动：影院窗口已 `makeKeyAndOrderFront`（原 `backgroundAllowed = true` 时点）。
    func launchDidShowCinema() {
        guard !startInManagement else { return }
        allowsHomeEntry = true
    }

    /// 1.5.0：从管理窗口确认进入、`goToCinemaHome` 回执 homeReady 后调用；返回是否由本次放行。
    @discardableResult
    func homeReadyObserved() -> Bool {
        guard startInManagement, !allowsHomeEntry else { return false }
        allowsHomeEntry = true
        return true
    }
}

/// T08 前台窗口的集成入口，无实例状态或后台服务。
@MainActor
public enum ShellApp {
    static func metrics(_ screen: NSScreen) -> CinemaScreenMetrics {
        CinemaScreenMetrics(name: screen.localizedName,
                            logicalWidth: Int(screen.frame.width.rounded()),
                            logicalHeight: Int(screen.frame.height.rounded()),
                            backingScale: screen.backingScaleFactor)
    }
    /// 在当前屏幕展示静态模拟首页，仅由前台 UI 角色调用。
    /// - Returns: 无；事件循环在前台运行至退出。
    /// - Throws: 无可用屏幕时抛出 MT-00-002。
    /// - Note: 在主线程运行，不修改系统偏好，不禁止应用切换。
    /// - Parameter onHomeForegroundVisible: 发布首页前台且可见的边沿变化。由注入端持续结合 AC 状态，管理首页专属租约及失败重试；默认不申请断言。
    public static func runMock(makeFilePage: @escaping @MainActor (Int) throws -> MTFilePage? = { _ in nil },
                               onHomeForegroundVisible: @escaping @MainActor (Bool) -> Void = { _ in }) throws {
        try runMock(makeFilePage: makeFilePage, onHomeForegroundVisible: onHomeForegroundVisible, observeLease: { _ in },
                    stopLease: {}, leaseIsHeld: { false })
    }

    /// Wire a success-only observer to this session's existing private writer, not another file.
    /// 首页第 0…5 个入口按当前焦点调用工厂。返回 nil 保留原模拟导航，不预创建播放器或文件页。
    public static func runMock(targetDisplayID: UInt32? = nil,
                               makeFilePage: @escaping @MainActor (Int) throws -> MTFilePage? = { _ in nil },
                               makeBrowser: MTBrowserFactory? = nil,
                               gameShelf: CinemaGameShelf? = nil,
                               automation: CinemaAutomation? = nil,
                               makeLocalFiles: @escaping MTLocalFilePageFactory = { _ in nil },
                               makeDownloads: (@MainActor () -> CinemaDownloadsPage?)? = nil,
                               localFileAccess: (any MTLocalFileAccessControlling)? = nil,
                               makeServerRoot: @escaping @MainActor (Int) -> MTServerRootPage? = { _ in nil },
                               serverRootRequests: AsyncStream<Void>? = nil,
                               onNASSetup: (@MainActor (NSWindow) -> Void)? = nil,
                               onNASSetupInContext: (@MainActor (NSWindow, (@MainActor () -> Void)?, (@MainActor (Bool) -> Void)?) -> Void)? = nil,
                               onNASActivate: (@MainActor (NSWindow) -> Void)? = nil,
                               onBackgroundNASReady: (@MainActor () -> Void)? = nil,
                               onHomeReady: (@MainActor (NSWindow) -> Void)? = nil,
                               onUserClosedUI: (@MainActor () -> Void)? = nil,
                               onCinemaWindowCreated: (@MainActor (NSWindow) -> Void)? = nil,
                               modulePanel: MTModulePanel? = nil,
                               openManagement: (@MainActor () -> Void)? = nil,
                               openManagementOverview: (@MainActor () -> Void)? = nil,
                               openModuleFile: (@MainActor (URL) -> Void)? = nil,
                               bindManagementHome: (@MainActor (@escaping HomeReturnHandler) -> Void)? = nil,
                               bindCinemaPhone: (@MainActor (@escaping @MainActor () -> Void) -> Void)? = nil,
                               onNormalLaunch: (@MainActor () -> Void)? = nil,
                               openPhone: (@MainActor () -> Void)? = nil,
                               makePhonePage: ((@escaping () -> Void) -> AnyView)? = nil,
                               homeVoiceStart: ((@escaping @MainActor (CinemaHomeVoiceState?) -> Void) -> Void)? = nil,
                               homeVoiceStop: (@MainActor () -> Void)? = nil,
                               homeVoiceCancel: (@MainActor () -> Void)? = nil,
                               onPlaybackActive: (@MainActor (Bool) -> Void)? = nil,
                               onRemoteStreaming: (@MainActor (Bool) -> Void)? = nil,
                               onImageBrowserChange: (@MainActor (Bool) -> Void)? = nil,
                               /// 1.3.6：会话路由发生变化（如进出内置浏览器）时通知外壳补发手机状态。
                               /// 只在 remote 已就绪时异步广播；启动早期保持 nil/无操作，避免重入。
                               onRemoteStateDirty: (@MainActor () -> Void)? = nil,
                               remoteImage: RemoteImageBridge? = nil,
                               remoteBrowser: RemoteBrowserBridge? = nil,
                               /// 1.3.7 手机水平滑动：文件列表/首页翻页与浏览器历史，绑定到当前会话。
                               remotePage: RemotePageBridge? = nil,
                               /// 1.3.8 缺陷二：屏幕键盘打开时手机输入的远程转发桥（main.swift 绑定到 pad）。
                               remoteKeyboard: RemoteKeyboardBridge? = nil,
                               onStandby: (@MainActor (Bool) -> Void)? = nil,
                               foregroundRequests: AsyncStream<UInt32>? = nil,
                               onHomeForegroundVisible: @escaping @MainActor (Bool) -> Void,
                               onProjectionState: (@MainActor (CinemaProjectionState) -> Void)? = nil,
                               onProjectedControllerInput: (@MainActor () -> Void)? = nil,
                               observeLease: (@escaping @MainActor (Bool) -> Void) -> Void,
                               stopLease: @escaping @MainActor () -> Void,
                               leaseIsHeld: @escaping @MainActor () -> Bool,
                               configureWorkspace: (@MainActor (T18ShellModel, T19ExitFlow) -> Void)? = nil,
                               firstLaunch: Bool? = nil, showWizard: Bool = false, startInManagement: Bool = false,
                               externalInput: AsyncStream<CinemaShellInput>? = nil,
                               alerts: AsyncStream<MTAlert>? = nil,
                               systemVolumeHUD: MTSystemVolumeHUD? = nil,
                               onInputFocus: (@MainActor (Bool) -> Void)? = nil,
                               remoteGestures: RemoteGestureQueue? = nil,
                               remoteInput: AsyncStream<MTInputEvent>? = nil,
                               remoteInputAvailability: RemoteInputAvailability? = nil,
                               onRemoteStateReady: (@MainActor (@escaping @MainActor () -> String) -> Void)? = nil,
                               onRemoteWindowChange: (@MainActor (NSWindow) -> Void)? = nil) throws {
        let app = NSApplication.shared
        // 1.5.0「启动先管理窗口」：为 true 时影院窗口只创建、不 orderFront；首页可见类通知与
        // HDMI 抢前台都要等管理窗口确认进入并拿到 homeReady 回执后放行。默认 false 保持旧行为。
        let launchGate = HomeLaunchPresentationGate(startInManagement: startInManagement)
        // 1.5.0：通知横幅抑制（把窗口抬到前台层级）也属于影院前台行为；先管理阶段确认进入前不启动，保持普通窗口。
        let notificationSuppression = CinemaNotificationSuppression()
        let env = ProcessInfo.processInfo.environment
        let field = FieldUIEvents(path: env["MT_FIELD_UI_EVENTS"])
        let screen: NSScreen
        if let targetDisplayID {
            guard env["MT_FIELD_VX_DISPLAY_ID"] == nil,
                  CGDisplayIsActive(targetDisplayID) != 0, CGDisplayIsOnline(targetDisplayID) != 0,
                  CGDisplayIsBuiltin(targetDisplayID) == 0, CGDisplayIsInMirrorSet(targetDisplayID) == 0,
                  let target = NSScreen.screens.first(where: {
                      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == targetDisplayID
                  }) else { throw MTError(code: .dependencyUnavailable, message: "有线外接目标屏已变化，不创建窗口。") }
            screen = target
        } else if let requested = env["MT_FIELD_VX_DISPLAY_ID"] {
            let screens = NSScreen.screens
            let candidates = screens.map { s -> VXScreenCandidate in
                let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
                return VXScreenCandidate(id: id, name: s.localizedName,
                    builtin: id.map { CGDisplayIsBuiltin($0) != 0 } ?? true,
                    mirrored: id.map { CGDisplayIsInMirrorSet($0) != 0 } ?? true)
            }
            guard let i = VXScreenCandidate.selectedIndex(requested, hasFieldSink: field != nil, among: candidates) else {
                throw MTError(code: .dependencyUnavailable, message: "未确认唯一、非镜像的 VX2771 外屏或安全现场回执；不创建窗口。")
            }
            screen = screens[i]
        } else {
            guard let main = NSScreen.main else { throw MTError(code: .dependencyUnavailable, message: Strings.noScreen) }
            screen = main
        }
        let window = MockWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrame(screen.frame, display: false)
        window.isReleasedWhenClosed = false
        window.title = Strings.windowTitle
        window.level = .normal
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
        window.isMovable = false
        window.hasShadow = false
        onCinemaWindowCreated?(window)
        let session = ShellPageSession(makeRoot: makeServerRoot, watchHistory: .shared,
                                       makeLocalFiles: makeLocalFiles, makeDownloads: makeDownloads,
                                       makeFiles: makeFilePage)
        session.homeVoiceStart = homeVoiceStart
        session.homeVoiceStop = homeVoiceStop
        session.homeVoiceCancel = homeVoiceCancel
        session.makeBrowser = makeBrowser
        if let gameShelf { session.installGames(gameShelf) }
        automation?.attach(session, window: window)
        remoteBrowser?.isPageVisible = { [weak session] in
            session?.browser != nil && session?.phone == nil && session?.workspace?.coversPage != true
        }
        // 1.3.6 触摸板单指拖动：仅浏览器页可见且浏览器路由存在时驱动虚拟光标；否则返回 false。
        remoteBrowser?.moveCursor = { [weak session, weak remoteBrowser] dx, dy in
            guard remoteBrowser?.isPageVisible?() == true, let browser = session?.browser else { return false }
            return browser.moveCursor(dx, dy)
        }
        // 1.3.6 触摸板双指滚动落点：虚拟光标窗口坐标；非浏览器/无光标位置返回 nil 由调用方回退 1.3.5。
        remoteBrowser?.scrollBy = { [weak session, weak remoteBrowser] pixels in
            guard remoteBrowser?.isPageVisible?() == true, let browser = session?.browser else { return false }
            return await browser.scrollBy(pixels)
        }
        remoteBrowser?.cursorWindowPoint = { [weak session, weak remoteBrowser] window in
            guard remoteBrowser?.isPageVisible?() == true, let browser = session?.browser else { return nil }
            return browser.cursorWindowPoint(window)
        }
        session.onBrowserPageFrame = { [weak remoteBrowser] window, rect in
            remoteBrowser?.note(window: window, rect: rect)
        }
        session.onBrowserPageCleared = { [weak remoteBrowser] in remoteBrowser?.clear() }
        // 1.3.7 手机水平滑动：翻页/浏览器历史绑定到当前会话（判定在 RemotePageBridge.bind(to:) 内，可单测）。
        remotePage?.bind(to: session)
        session.openPhone = openPhone
        session.makePhonePage = makePhonePage
        if let onNASActivate { session.activateNAS = { [weak window] in if let window { onNASActivate(window) } } }
        window.acceptsMouseMovedEvents = true
        let cursor = CinemaCursor(window: window)
        window.cursorActivity = { force in cursor.pointerActivity(force: force) }
        // 浏览器视频全屏窗口不是 MockWindow，本地点击/移动到不了 cinema sendEvent；
        // 用本地监视器把这些鼠标活动也算进闲置计时。
        let cursorMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel
        ]) { event in
            switch event.type {
            case .mouseMoved:
                cursor.pointerActivity()
            default:
                cursor.pointerActivity(force: true)
            }
            return event
        }
        let keyboard = KeyboardInputSource()
        keyboard.suppressNavigation = { [weak session] in session?.files?.slice.isLeaving == true }
        let events = keyboard.events() // 唯一订阅者；跨 push/pop 保持同一个流。
        window.navigationKeys = keyboard
        window.browserPageVisible = { [weak session] in session?.browser != nil && session?.workspace?.coversPage != true }
        window.webTextEditing = { [weak session] in
            session?.workspace?.coversPage != true && session?.browser?.isEditingText() == true
        }
        let delegate = MockLifecycle(app: app, window: window, field: field, publish: onHomeForegroundVisible,
                                     stopLease: stopLease, leaseIsHeld: leaseIsHeld)
        // 1.5.0：先管理阶段不启用焦点锁定；用户确认进入并拿到 homeReady 后才放行（默认启动 gate 已为 true）。
        delegate.allowsCinemaForeground = { launchGate.allowsHomeEntry }
        let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        delegate.preferredDisplayID = screenID.flatMap {
            CGDisplayIsBuiltin($0) == 0 && CGDisplayIsInMirrorSet($0) == 0 ? $0 : nil
        } ?? targetDisplayID
        delegate.userClosedUI = onUserClosedUI
        delegate.openModuleFile = openModuleFile
        delegate.openManagement = openManagement
        var lastActiveOutputs: Int?
        var standby = false, standbyTask: Task<Void,Never>?
        delegate.projectionChanged = { [weak session, weak window] state in
            let lastOutputLost = (lastActiveOutputs ?? 0) > 0 && state.externalActive == 0
            if let count = state.externalActive { lastActiveOutputs = count }
            let lost = state.waitingForSink || lastOutputLost || (standby && (state.externalActive ?? 0) == 0)
            if lost == standby, standby { return }
            if lost != standby {
                standby = lost; standbyTask?.cancel()
                if lost {
                    session?.browser?.stopMedia()
                    standbyTask = Task(priority:.utility) { @MainActor in
                        let paused = await session?.pauseForExit() ?? true
                        guard !Task.isCancelled else { return }
                        if !paused, let player = session?.files?.slice { await player.close() }
                        guard !Task.isCancelled else { return }
                        onStandby?(true); onProjectionState?(state)
                        session?.workspace?.inStandby = true; session?.browser?.setStandby(true)
                        window?.contentView?.isHidden = true
                    }; return
                } else { window?.contentView?.isHidden = false; session?.browser?.setStandby(false); session?.workspace?.inStandby = false; onStandby?(false) }
            }
            onProjectionState?(state)
        }
        defer { standbyTask?.cancel() }
        delegate.startProjectionMonitoring()
        var notifiedBackground = false
        let notifyIfHome: @MainActor () -> Void = { [weak session] in
            // launchGate 代替原来的 backgroundAllowed：先管理启动时，用户确认进入且回执 homeReady 前不放行。
            guard launchGate.allowsHomeNotifications, !notifiedBackground, session?.showingHome == true, let onBackgroundNASReady else { return }
            notifiedBackground = true; onBackgroundNASReady()
        }
        session.onRouteChange = { [weak session, weak delegate] in
            guard let session, let delegate else { return }
            delegate.showingHome = session.showingHome; delegate.refresh(); notifyIfHome()
            // 1.3.6：进出内置浏览器等路由变化后让手机重新取 `/api/state`，页面据此自动切
            // 触摸板 / Xbox 手柄。回调方只做异步广播；remote 未就绪时自行跳过。
            onRemoteStateDirty?()
        }
        let canOpenNAS = onNASSetupInContext != nil || onNASSetup != nil
        if canOpenNAS {
            delegate.openNAS = { [weak session] window in
                guard let session, session.canConfigureNAS else { return }
                session.authorizeNASNavigation()
                if let open = onNASSetupInContext {
                    let settings = session.workspace?.settings
                    open(window, settings?.nasDeferralAction(), settings?.nasVerificationAction())
                }
                else { onNASSetup?(window) }
            }
        }
        let rootTask = Task { @MainActor [weak session, weak delegate] in
            guard let serverRootRequests else { return }
            for await _ in serverRootRequests {
                guard !Task.isCancelled, let session, let delegate else { return }
                if session.workspace?.settings.page == .wizard { continue } // Never queue a catalog jump behind onboarding.
                session.showServerRoot()
                delegate.showingHome = session.showingHome; delegate.refresh()
            }
        }
        defer { rootTask.cancel() }
        let nasAction: (() -> Void)? = !canOpenNAS ? nil : { [weak delegate] in delegate?.showNAS() }
        session.openNAS = nasAction
        if canOpenNAS || showWizard {
            let settings = T18ShellModel()
            settings.watchHistory = session.watchHistory
            settings.updateStatus(.init(display: Self.metrics(screen).description, input: "窗口键盘"))
            delegate.screenChanged = { [weak settings] screen in
                settings?.updateDisplay(Self.metrics(screen).description)
            }
            let exitFlow = T19ExitFlow(onExit: { [weak window] in window?.close() })
            configureWorkspace?(settings, exitFlow)
            var ports = exitFlow.ports
            ports.pauseIfNeeded = { [weak session] in await session?.pauseForExit() ?? false }
            _ = exitFlow.install(ports: ports)
            let workspace = CinemaWorkspace(settings: settings, exit: exitFlow, volumeHUD: systemVolumeHUD)
            settings.localFiles = localFileAccess
            workspace.modules = modulePanel; workspace.openManagement = openManagement; workspace.openManagementOverview = openManagementOverview
            workspace.onPlaybackActive = onPlaybackActive
            session.installWorkspace(workspace)
            // M00 can distinguish a newly missing config *before* ConfigStore recreates it.
            // A prior UserDefaults marker must not suppress setup for that new config generation.
            if showWizard { settings.openWizard() }
            else if openManagement == nil && (targetDisplayID != nil || firstLaunch != false) { _ = workspace.prepareForHardwareWake() }
        }
        if session.workspace?.settings.page == .wizard {
            delegate.showingExplicitWizard = { [weak session] in
                guard let ws = session?.workspace else { return false }
                return ws.settings.page == .wizard && ws.settings.step == 0 && !ws.exit.isPresented
            }
        }
        delegate.showingHome = session.showingHome
        delegate.cursor = cursor
        delegate.filePageOpen = { session.files != nil || session.serverRoot != nil || session.browser != nil }
        delegate.closePage = { await session.finish() }
        // Merge the two producers, but serialize all UI effects (including async file saves).
        let inputs = CinemaInputMailbox { [weak session] in
            if let workspace = session?.workspace { workspace.cancelHolds() }
            else { session?.browser?.stick(0, 0) }
        }
        // 回家入口返回完整 HomeReturnReceipt：先发布首页（请求受理 + 路由），再等影院窗口
        // 可见、key、应用在前台且无 sheet/modal/standby 遮挡（HomeReturnWait，默认 2 秒），
        // 只有 homeReady 才算首页成功；媒体清理随后单独等待终态（pending/done/timedOut），
        // 不阻塞首页可交互，也不能把路由发布当成首页可见或媒体已停。
        bindManagementHome? { [weak session, weak window, weak inputs] timing in
            guard let session else { return .rejected(.windowNotReady) }
            // 把完整回执记回会话并让手机刷新 /api/state（阻塞原因 returnBlockedBy 向前兼容；JS 未改）。
            let record: @MainActor (HomeReturnReceipt) -> HomeReturnReceipt = { receipt in
                session.noteHomeReturn(receipt)
                // 1.5.0：先管理启动时，只有用户确认进入并拿到 homeReady 回执后才放行原启动阶段被压住的
                // 首页可见类通知（onBackgroundNASReady 等）；正常启动时 gate 已在 launch 时放行（不重复触发）。
                if receipt.homeReady, launchGate.homeReadyObserved() {
                    notifyIfHome()
                    // 先管理启动确认进入后，才启用焦点锁定与前台层级（通知横幅抑制）。
                    delegate.refresh()
                    notificationSuppression.start()
                }
                onRemoteStateDirty?()
                return receipt
            }
            guard let window else { return record(.rejected(.windowNotReady)) }
            guard let workspace = session.workspace else { return record(.rejected(.windowNotReady)) }
            let precheck = HomeReturnGate.evaluate(homeReturnObservation(
                session: session, window: window, standby: standby, mediaCleanup: session.mediaCleanup))
            guard precheck.requestAccepted else { return record(precheck) }
            inputs?.revoke()
            let base = await workspace.enterHomeFromManagement(cleanupTimeout: timing.cleanupTimeout)
            guard base.requestAccepted else { return record(base) }
            let cleanup = session.latestCleanup
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(); window.makeKeyAndOrderFront(nil)
            let wait = HomeReturnWait(startedAt: ContinuousClock.now, timeout: timing.keyWindowTimeout)
            var ready: HomeReturnReceipt?
            while !Task.isCancelled {
                let observation = homeReturnObservation(session: session, window: window, standby: standby,
                                                        mediaCleanup: cleanup?.state ?? base.mediaCleanup)
                switch wait.poll(observation, now: ContinuousClock.now) {
                case .ready(let receipt): ready = receipt
                case .blocked(let receipt), .expired(let receipt): return record(receipt)
                case .waiting:
                    do { try await Task.sleep(for: timing.pollInterval) } catch {
                        return record(HomeReturnGate.evaluate(observation))
                    }
                    continue
                }
                break
            }
            guard var receipt = ready else {
                return record(HomeReturnGate.evaluate(homeReturnObservation(
                    session: session, window: window, standby: standby, mediaCleanup: cleanup?.state ?? base.mediaCleanup)))
            }
            // 首页已可交互后才独立等待媒体清理的终态（受清理超时约束），不反向阻塞首页可见性。
            if let cleanup {
                let media: HomeReturnReceipt.MediaCleanup
                if receipt.mediaCleanup == .pending { media = await cleanup.settled() } else { media = cleanup.state }
                receipt = receipt.with(media: media)
            }
            return record(receipt)
        }
        bindCinemaPhone? { [weak session, weak window] in
            guard !standby, let session, let window else { return }
            session.showPhonePage()
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(); window.makeKeyAndOrderFront(nil)
        }
        session.workspace?.discardQueuedInput = { [weak inputs] in inputs?.revoke() }
        session.workspace?.requestCinemaClose = { [weak delegate, weak window] in
            guard let window, let delegate, window.isKeyWindow, window.attachedSheet == nil,
                  NSApp.modalWindow == nil, delegate.windowShouldClose(window) else { return }
            window.close()
        }
        delegate.cancelHeldInputs = { [weak inputs] in inputs?.revoke() }
        delegate.publishInputFocus = onInputFocus
        delegate.nativeBrowserKey = { [weak window, weak session] in
            guard NSApp.isActive, let window, session?.browserVideoFullscreen == true,
                  let key = NSApp.keyWindow, key !== window, key.isVisible, key.sheetParent == nil,
                  !(key is NSPanel), key.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            return MockLifecycle.isCoveringCinemaSurface(key, cinema: window)
        }
        delegate.browserVideoFullscreen = { [weak session] in session?.browserVideoFullscreen == true }
        let remoteInputTarget: @MainActor () -> NSWindow? = { [weak window] in
            guard !standby, let window else { return nil }
            let target = delegate.nativeBrowserKey() ? NSApp.keyWindow : window
            guard let target, target.isKeyWindow, target.isVisible, !target.isMiniaturized,
                  target.attachedSheet == nil, NSApp.modalWindow == nil else { return nil }
            return target
        }
        // commandHandler 的入队/ack 判定与 /api/state 的 inputAvailable 共用同一目标判定：
        // 管理窗口/弹 sheet/modal/standby/浏览器原生全屏使影院窗口不可输入时均为 false。
        // 1.3.8 缺陷二：屏幕键盘打开时影院窗口不是 key window，但手机输入改道屏幕键盘，
        // 故此时仍视为可输入（音量/静音也照常可用）；键盘关闭后恢复原判定。
        let remoteInputAvailable: @MainActor () -> Bool = {
            remoteInputTarget() != nil || remoteKeyboard?.isActive == true
        }
        remoteInputAvailability?.bind(remoteInputAvailable)
        remoteImage?.window = remoteInputTarget
        remoteImage?.isOpen = { [weak session] in session?.files?.slice.imageReader.isOpen == true }
        remoteImage?.step = { [weak session] forward in
            guard let reader = session?.files?.slice.imageReader, reader.isOpen else { return false }
            if forward { reader.next() } else { reader.previous() }
            return true
        }
        onRemoteStateReady? { [weak window, weak session] in
            guard let window, let session else { return "{}" }
            let slice = session.files?.slice
            let phase = slice?.playback.phase.remoteLabel
                ?? (session.browser != nil ? (session.browserMediaPlaying ? "playing" : "paused") : "idle")
            let state: [String: Any] = [
                "playing": slice.map { $0.playback.phase == .playing || $0.playback.phase == .buffering } ?? session.browserMediaPlaying,
                "imageBrowser": session.files?.slice.imageReader.isOpen == true,
                "positionMs": slice?.scrubMs ?? slice?.playback.positionMs ?? 0,
                "durationMs": slice?.playback.durationMs ?? 0,
                "phase": phase,
                "route": session.browser != nil ? "browser" : (slice?.presented != nil ? "player" : (session.showingHome ? "home" : "files")),
                "swappedButtons": session.workspace?.settings.swappedButtons ?? false,
                "windowVisible": window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible),
                "inputAvailable": remoteInputAvailable(),
                "keyboardOpen": remoteKeyboard?.isActive ?? false,
                // 回家回执的媒体清理字段单独暴露：none/pending/done/timedOut。
                // 手机页仅按 HTTP ok 判断「已返回影院」（= homeReady），不把清理未确认写成已停止。
                "mediaCleanup": session.mediaCleanup.rawValue,
                // 回家阻塞原因（HomeReturnReceipt.Block.rawValue 数组）。手机页 JS 目前仍只按 HTTP ok
                // 显示「尚未确认返回」；这些字段供兼容读取/后续页面显示「返回待完成」原因。
                "returnBlockedBy": session.lastHomeReturn?.blockedBy.map(\.rawValue) ?? []
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return "{}" }
            return json
        }
        let fullscreenSubscription = session.$browserVideoFullscreen.removeDuplicates().sink { [weak window] _ in
            let target = delegate.nativeBrowserKey() ? NSApp.keyWindow : window
            if let target { onRemoteWindowChange?(target) }
        }
        defer { fullscreenSubscription.cancel() }
        // 全屏视频预判：播放器已经摆上画面，或网页全屏正在进入。手机先切到串流，编码晚一拍再开始。
        let streamingSubscription = session.$files.map { page -> AnyPublisher<Bool, Never> in
            guard let slice = page?.slice else { return Just(false).eraseToAnyPublisher() }
            return slice.$presented.map { $0 != nil }.eraseToAnyPublisher()
        }.switchToLatest().combineLatest(session.$browserVideoFullscreen)
            .map { presented, fullscreen in presented || fullscreen }
            .removeDuplicates()
            .sink { onRemoteStreaming?($0) }
        defer { streamingSubscription.cancel() }
        let imageBrowserSubscription = session.$files.map { page -> AnyPublisher<Bool, Never> in
            guard let reader = page?.slice.imageReader else { return Just(false).eraseToAnyPublisher() }
            return reader.$isOpen.removeDuplicates().eraseToAnyPublisher()
        }.switchToLatest().removeDuplicates().sink { onImageBrowserChange?($0) }
        defer { imageBrowserSubscription.cancel() }
        let keyObserver = NotificationCenter.default.addObserver(forName:NSWindow.didBecomeKeyNotification,object:nil,queue:.main) { [weak delegate, weak window] _ in
            MainActor.assumeIsolated {
                delegate?.refresh()
                if delegate?.nativeBrowserKey() == true, let key = NSApp.keyWindow { onRemoteWindowChange?(key) }
                else if let window { onRemoteWindowChange?(window) }
            }
        }
        defer { NotificationCenter.default.removeObserver(keyObserver) }
        let keyTask = Task { for await event in events {
            // Keyboard fallback is not the remappable gamepad A/B pair.
            switch event {
            case .confirm: inputs.send(.event(.key(.enter)))
            case .back: inputs.send(.event(.key(.escape)))
            default: inputs.send(.event(event))
            }
        } }
        let padTask = Task { @MainActor [weak delegate, weak window] in
            if let externalInput { for await input in externalInput {
                // Do not queue continuous steering behind WebKit navigation or click IPC.
                if case .stick(let x, let y) = input {
                    guard window?.isKeyWindow == true, window?.attachedSheet == nil, NSApp.modalWindow == nil else { continue }
                    if let workspace = session.workspace { workspace.steerBrowser(x: x, y: y) }
                    else { session.browser?.stick(x, y) }
                    continue
                }
                if case .cancelHolds = input { } else if delegate?.projectedControllerEligible() == true { onProjectedControllerInput?() }
                if delegate?.nativeBrowserKey() == true {
                    guard let browser = session.browser else { continue }
                    switch input {
                    case .browserFullscreen: await browser.toggleFullscreen()
                    case .event(let event):
                        if case .back = session.workspace?.settings.mapped(event) ?? event { _ = await browser.handle(.back) }
                    case .confirmUp where session.workspace?.settings.swappedButtons == true: _ = await browser.handle(.back)
                    case .menuUp: _ = await browser.handle(.back); _ = session.workspace?.toggleQuickMenu()
                    default: break
                    }; continue
                }
                inputs.send(input)
            } }
        }
        let remoteInputTask = Task { @MainActor [weak delegate] in
            guard let remoteInput else { return }
            for await event in remoteInput {
                guard !Task.isCancelled, let delegate else { return }
                // 1.3.8 缺陷二：屏幕键盘打开时影院窗口不是 key window，已入队事件不能因 target == nil 被丢弃。
                // 先把事件按 RemoteKeyboardInput 映射转给键盘，未映射动作静默消费；与 main.swift 的
                // commandHandler 拦截互为兜底，避免两者竞态造成「操作失败」或事件丢失。
                if let remoteKeyboard, remoteKeyboard.isActive {
                    if let intent = RemoteKeyboardInput.intent(for: event) {
                        _ = remoteKeyboard.send(intent)
                    }
                    delegate.showingHome = session.showingHome
                    delegate.refresh()
                    continue
                }
                guard let target = remoteInputTarget() else { continue }
                // 1.3.8 缺陷一：只有键盘未打开、事件确实进入普通（浏览器）确认路径时才标记手机来源，
                // 供浏览器抑制随后由该确认触发的屏幕键盘。键盘打开时已在上面转给键盘并 continue，
                // 不会留下标记导致键盘关闭后 2 秒内物理手柄/本机点击被误抑制。
                if case .confirm = event, session.browser != nil { session.browser?.markRemoteInteraction() }
                if delegate.projectedControllerEligible() { onProjectedControllerInput?() }
                if !NSApp.isActive { NSApp.activate(); target.makeKey() }
                if delegate.nativeBrowserKey() {
                    _ = await session.browser?.handle(event)
                } else if let reader = session.files?.slice.imageReader,
                          let command = ImageReaderRemoteInput.command(
                              for: event, reader: reader,
                              coversPage: session.workspace?.coversPage,
                              overlayPresented: session.workspace?.settings.alerts.current?.surface == .overlay) {
                    // 1.3.7：图片阅读器打开且无覆盖层时，手机遥控按键直接交给阅读器并消费；
                    // 不进入 inputs，避免被 session.handle 的 isOpen 分支吞掉或与物理手柄双触发。
                    // menu/openSettings/stop 等未映射输入继续走原路径。
                    _ = reader.handle(command)
                } else {
                    inputs.send(.event(event))
                }
                delegate.showingHome = session.showingHome
                delegate.refresh()
            }
        }
        defer { remoteInputTask.cancel() }
        let remoteTask = Task { @MainActor [weak delegate, weak remoteBrowser] in
            guard let remoteGestures else { return }
            // 消费结束（取消/失焦退出等）时收尾队列：仍在队列中的 text/submit 立即 completion(false)，
            // 之后的入队返回 .closed 并回 false，不遗留挂起 continuation。
            defer { remoteGestures.finish() }
            while let gesture = await remoteGestures.next() {
                guard !Task.isCancelled else { RemoteGestureRouter.fail(gesture); break }
                guard let delegate else { RemoteGestureRouter.fail(gesture); return }
                // 1.3.8 缺陷二：屏幕键盘打开时，已入队手势按键盘语义兜底路由/消费，避免 target == nil
                // 导致 text/submit 挂起或输入落到被遮挡页面；音量手势保持原路径（availability 已为 true）。
                if let remoteKeyboard, remoteKeyboard.isActive {
                    var handled = true
                    switch gesture {
                    case .volumeDelta:
                        handled = false
                    case .text(let text, let backspaces, let completion):
                        // 文本框/退格在键盘打开时已消费：空文本且 0 退格也回 true，避免手机挂起或误报失败。
                        if let intent = RemoteKeyboardInput.intent(text: text, backspaces: backspaces) {
                            completion(remoteKeyboard.send(intent))
                        } else {
                            completion(true)
                        }
                    case .submit(let completion):
                        // 手机「回车」：提交当前键盘缓冲（不是 A 确认焦点键），键盘关闭并回执结果。
                        completion(remoteKeyboard.send(.submit))
                    case .seek(let delta):
                        if let intent = RemoteKeyboardInput.intent(forSeekMs: delta) {
                            _ = remoteKeyboard.send(intent)
                        }
                    case .tap, .pointer:
                        // 键盘打开时 tap/pointer 直接消费（不落到被遮挡页面，也不写手机来源标记：
                        // 键盘关闭后 2 秒内物理手柄/本机点击输入框不应被误抑制）。
                        break
                    }
                    if handled {
                        delegate.showingHome = session.showingHome
                        delegate.refresh()
                        continue
                    }
                }
                guard let target = remoteInputTarget() else { RemoteGestureRouter.fail(gesture); continue }
                if delegate.projectedControllerEligible() { onProjectedControllerInput?() }
                if !NSApp.isActive { NSApp.activate(); target.makeKey() }
                let crop = remoteBrowser?.logicalCrop(in: target)
                await RemoteGestureRouter.send(gesture, to: target, session: session, crop: crop)
                delegate.showingHome = session.showingHome
                delegate.refresh()
            }
        }
        window.quickMenu = { [weak session] in session?.workspace?.toggleQuickMenu() ?? false }
        window.filePagination = { [weak session] direction in
            guard let session, session.browser == nil,
                  session.workspace?.coversPage != true,
                  session.workspace?.settings.alerts.current?.surface != .overlay else { return false }
            return session.pageFromTrigger(direction)
        }
        window.exitConfirm = { [weak session] down in
            guard session?.workspace?.exit.isPresented == true else { return false }
            inputs.send(down ? .confirmDown : .confirmUp); return true
        }
        let alertTask = Task { @MainActor [weak session] in
            guard let alerts else { return }
            for await alert in alerts { guard let session else { break }; session.workspace?.settings.present(alert, playing: session.playbackOnScreen) }
        }
        let inputTask = Task { @MainActor [weak window, weak delegate] in
            for await packet in inputs.stream {
                guard inputs.valid(packet) else { continue }; let input = packet.input
                guard !Task.isCancelled, let window, let delegate else { return }
                guard !standby, window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else { session.workspace?.cancelHolds(); continue }
                let keep: Bool
                if let workspace = session.workspace { keep = await workspace.input(input) }
                else if case .stickMove(let event) = input, session.browser == nil { keep = await session.handle(event) }
                else if case .browserFullscreen = input, let browser = session.browser {
                    await browser.toggleFullscreen(); keep = true
                }
                else if case .browserKeyboard = input, let browser = session.browser {
                    browser.requestKeyboardShortcut(); keep = true
                }
                else if case .event(let event) = input { keep = await session.handle(event) }
                else if case .trigger(let direction, let fallback) = input {
                    if let browser = session.browser { await browser.page(direction); keep = true }
                    else if session.pageFromTrigger(direction) { keep = true }
                    else if let fallback { keep = await session.handle(fallback) }
                    else { continue }
                }
                else { continue }
                if !keep { window.close(); return }
                delegate.showingHome = session.showingHome
                delegate.refresh()
            }
        }
        if let field { observeLease { held in field.leaseSucceeded(home: held) } }
        if let field {
            let host = FieldHostingView(rootView: ShellSessionView(session: session))
            host.events = field; host.refreshState = { [weak delegate] in delegate?.refresh() }
            window.contentView = host
        } else {
            window.contentView = NSHostingView(rootView: ShellSessionView(session: session))
        }
        let volumeOverlay = systemVolumeHUD.map { CinemaVolumeOverlay($0, window:window) }
        delegate.refreshVolumeOverlay = { [weak window, weak volumeOverlay] in
            if let window { volumeOverlay?.refresh(window:window) }
        }
        defer { volumeOverlay?.detach(); systemVolumeHUD?.clear() }
        window.delegate = delegate
        app.delegate = delegate
        let stopSignals = (field == nil ? [] : [SIGTERM, SIGINT]).map { sig in
            let old = signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak delegate] in delegate?.finish(); app.terminate(nil) }
            source.resume(); return (sig, old, source)
        }
        defer {
            keyboard.finish(); keyTask.cancel(); padTask.cancel(); remoteTask.cancel(); alertTask.cancel(); inputs.finish(); inputTask.cancel(); session.workspace?.shutdown()
            delegate.finish()
            for (sig, old, source) in stopSignals { source.cancel(); signal(sig, old) }
        }
        let foregroundTask = Task { @MainActor in
            guard let foregroundRequests else { return }
            for await id in foregroundRequests {
                guard !Task.isCancelled else { break }
                // 1.5.0：先管理启动时，HDMI 边沿不能抢在用户确认「进入主界面」前弹出影院窗口。
                guard launchGate.allowsHardwareForeground else { continue }
                guard let screen = NSScreen.screens.first(where: {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
                }), CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0,
                    CGDisplayIsBuiltin(id) == 0, CGDisplayIsInMirrorSet(id) == 0 else { continue }
                // Move the existing window without resetting its route, settings, or playback.
                delegate.raiseForHardware(screen: screen)
            }
        }
        defer { foregroundTask.cancel() }
        let previousMenu = app.mainMenu
        let menu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu()
        menu.addItem(appItem); appItem.submenu = appMenu
        if canOpenNAS {
            NASSetupMenu.add(to: appMenu, target: delegate, action: #selector(MockLifecycle.showNAS))
            appMenu.addItem(.separator())
        }
        if openManagement != nil {
            let item = appMenu.addItem(withTitle:"打开管理窗口…",action:#selector(MockLifecycle.showManagement),keyEquivalent:","); item.target = delegate
            let close = appMenu.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w"); close.target = nil
        }
        let quit = appMenu.addItem(withTitle: "退出 MacTheater", action: #selector(MockLifecycle.quitCinema), keyEquivalent: "q")
        quit.target = delegate
        app.mainMenu = menu
        defer { app.mainMenu = previousMenu }
        app.setActivationPolicy(.regular)
        app.activate()
        if launchGate.ordersCinemaOnLaunch {
            // 默认（1.5.0 之前）的启动：显示影院主界面，随后才放行首页可见类通知与 HDMI 抢前台。
            window.makeKeyAndOrderFront(nil)
            launchGate.launchDidShowCinema()
            notifyIfHome()
            if targetDisplayID != nil { delegate.raiseForHardware(screen: screen) }
        }
        // 1.5.0 先管理启动：影院窗口已创建但保持隐藏，不 makeKeyAndOrderFront、不触发
        // onHomeReady/onBackgroundNASReady、不响应 HDMI 抢前台；等用户点「进入主界面」并确认后，
        // bindManagementHome 的 goToCinemaHome 才 makeKeyAndOrderFront 并拿到 homeReady 回执。
        delegate.refresh()
        if launchGate.ordersCinemaOnLaunch, let onHomeReady, targetDisplayID == nil {
            Task { @MainActor [weak window, weak session] in
                guard let window, window.isVisible, let session, session.workspace?.settings.page != .wizard else { return }
                session.authorizeNASNavigation() // Only explicit --connect-nas supplies this callback.
                onHomeReady(window)
            }
        }
        if let onNormalLaunch { Task { @MainActor in onNormalLaunch() } }
        // 前台时把本进程窗口抬到系统通知横幅之上：影院全屏播放/首页时其它 App 的通知和横幅
        // 不再弹出；App 自己的 SwiftUI 弹窗/HUD/管理窗口/NAS 登录面板一起抬高，照常显示。
        // 失活或退出时恢复原窗口层级（不写系统设置、不动专注模式）。
        // 1.5.0：先管理启动的未进入阶段不启用（保持普通窗口）；确认进入的 record() 里才 start()。
        if !startInManagement { notificationSuppression.start() }
        defer { notificationSuppression.stop() }
        defer { if let cursorMonitor { NSEvent.removeMonitor(cursorMonitor) } }
        withExtendedLifetime((delegate, window, notificationSuppression, cursorMonitor as Any)) { app.run() }
    }
}

@MainActor private func displayNumber(_ window: NSWindow?) -> UInt32? {
    (window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
}

/// 回家回执的窗口采样：影院窗口可见（含遮挡状态）、为 key、应用在前台，且无 sheet/modal/
/// standby/退出中/关闭中/封面层阻挡。管理窗口抢在前面时会是 `windowNotKey`；
/// 管理窗口在请求前先 orderOut，确认首页可交互后才真正关闭。
@MainActor private func homeReturnObservation(session: ShellPageSession, window: NSWindow,
                                             standby: Bool,
                                             mediaCleanup: HomeReturnReceipt.MediaCleanup) -> HomeReturnObservation {
    let workspace = session.workspace
    let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    return HomeReturnObservation(
        hasWindow: true,
        hasWorkspace: workspace != nil,
        windowVisible: visible,
        windowKey: window.isKeyWindow,
        appActive: NSApp.isActive,
        sheetAttached: window.attachedSheet != nil,
        modalPresented: NSApp.modalWindow != nil,
        standby: standby || (workspace?.inStandby ?? false),
        exitInProgress: workspace?.exit.page == .working,
        closing: workspace?.isClosingForReturn ?? false,
        showingHome: session.showingHome,
        coversPage: workspace?.coversPage ?? true,
        mediaCleanup: mediaCleanup)
}

/// 只在现场模式安装；回执来自承载 HomeView 的 AppKit 绘制/图层更新事务，而非布局、计时或 onAppear。
/// 只证明宿主渲染已提交；不等同于投影仪完成物理出画。
@MainActor private final class FieldHostingView: NSHostingView<ShellSessionView> {
    weak var events: FieldUIEvents?
    var refreshState: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) {
        captureDraw(!dirtyRect.isEmpty) { super.draw(dirtyRect) }
    }
    override func updateLayer() {
        captureDraw(!bounds.isEmpty) { super.updateLayer() }
    }
    private func captureDraw(_ hasArea: Bool, _ draw: () -> Void) {
        guard hasArea, let events, let id = displayNumber(window) else { draw(); return }
        // 首次 draw 可能早于窗口 delegate 的首条通知；先采样，不把它错过。
        refreshState?()
        let ticket = events.drawTicket(on: id), wizard = events.wizardTicket(on: id)
        guard ticket != nil || wizard != nil else { draw(); return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak events] in
            Task { @MainActor in
                guard let self, displayNumber(self.window) == id else { return }
                self.refreshState?()
                if let ticket { events?.committed(ticket, on: id) }
                if let wizard { events?.wizardCommitted(wizard, on: id) }
            }
        }
        draw(); CATransaction.commit()
    }
}

@MainActor private final class MockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    var quickMenu: (() -> Bool)?
    var exitConfirm: ((Bool) -> Bool)?
    var filePagination: ((MTDirection) -> Bool)?
    var navigationKeys: KeyboardInputSource?
    var webTextEditing: (() -> Bool)?
    var browserPageVisible: (() -> Bool)?
    private weak var pointerTarget: NSView?
    // Do not wait for a cross-process DOM focus report before delivering Enter/arrows/IME
    // to the native text-input responder selected by a real mouse press.
    private var pointerOwnsTextInput: Bool {
        guard browserPageVisible?() == true, let target = pointerTarget,
              let responder = firstResponder as? NSView, responder is NSTextInputClient else { return false }
        return responder === target || target.isDescendant(of:responder) || responder.isDescendant(of:target)
    }
    var cursorActivity: ((Bool) -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, isKeyWindow, NSApp.isActive, attachedSheet == nil,
           NSApp.modalWindow == nil, !(firstResponder is NSTextView), webTextEditing?() != true,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command],
           event.charactersIgnoringModifiers?.lowercased() == "j" {
            if event.isARepeat { return true }
            if quickMenu?() == true { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
             .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            cursorActivity?(event.type != .mouseMoved)
        default: break
        }
        if event.type == .leftMouseDown {
            if browserPageVisible?() == true, let contentView {
                pointerTarget = contentView.hitTest(contentView.superview?.convert(event.locationInWindow,from:nil) ?? event.locationInWindow)
            } else { pointerTarget = nil }
        }
        if (event.type == .keyDown || event.type == .keyUp), (pointerOwnsTextInput && event.keyCode != 53) {
            super.sendEvent(event); return
        }
        if attachedSheet == nil, NSApp.modalWindow == nil, !(firstResponder is NSTextView), webTextEditing?() != true {
            if (event.type == .keyDown || event.type == .keyUp), [36, 76].contains(event.keyCode),
               event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty,
               (event.type != .keyDown || !event.isARepeat), exitConfirm?(event.type == .keyDown) == true { return }
            if event.type == .keyDown, [116,121].contains(event.keyCode),
               event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty,
               filePagination?(event.keyCode == 116 ? .up : .down) == true { return }
            if navigationKeys?.handle(event) == true { return }
        }
        super.sendEvent(event)
    }
}

@MainActor private final class MockLifecycle: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let previous: NSApplication.PresentationOptions
    private weak var window: NSWindow?
    private let home: HomeVisibility
    private var active: Bool
    private var hidden: Bool

    private let field: FieldUIEvents?
    private let stopLease: @MainActor () -> Void
    private let leaseIsHeld: @MainActor () -> Bool
    var showingExplicitWizard: (() -> Bool)?
    var showingHome = true
    /// 1.5.0：先管理阶段（尚未确认进入主界面）不启用影院焦点锁定/前台层级，保持普通窗口。
    var allowsCinemaForeground: @MainActor () -> Bool = { true }
    private var finished = false
    private var pendingTerminate = false
    init(app: NSApplication, window: NSWindow, field: FieldUIEvents?, publish: @escaping (Bool) -> Void,
         stopLease: @escaping @MainActor () -> Void, leaseIsHeld: @escaping @MainActor () -> Bool) {
        self.stopLease = stopLease; self.leaseIsHeld = leaseIsHeld
        self.field = field
        previous = app.presentationOptions
        active = app.isActive
        hidden = app.isHidden
        self.window = window
        home = HomeVisibility(publish: publish)
    }
    var openNAS: (@MainActor (NSWindow) -> Void)?
    /// Reports a stable output change after the window has been refitted.
    var screenChanged: (@MainActor (NSScreen) -> Void)?
    private var lastScreenFrame: CGRect?
    private var lastScreenScale: CGFloat?
    private var lastScreenName: String?
    /// 大屏模式的目标外屏；开盖后系统可能短暂把窗口分到内屏，这里坚持留在原外屏。
    var preferredDisplayID: UInt32?
    private var displayRecovery: Task<Void, Never>?
    /// 显示拓扑变化后的稳定期：期间不把窗口缩回内屏，也不让投影状态瞬变触发待机。
    private var displaySettlingUntil: ContinuousClock.Instant?
    /// The cinema window is borderless and immovable, so its frame must follow the current
    /// output after a resolution/HiDPI/screen change. Resizing also gives SwiftUI a new
    /// GeometryReader size, which re-runs every scale-dependent layout and redraws the UI.
    private func preferredScreen() -> NSScreen? {
        guard let id = preferredDisplayID,
              CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0,
              CGDisplayIsBuiltin(id) == 0, CGDisplayIsInMirrorSet(id) == 0,
              let screen = NSScreen.screens.first(where: {
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
              }) else { return nil }
        return screen
    }
    private func fitWindowToScreen(force: Bool = false, display: Bool = true) {
        if preferredDisplayID != nil, preferredScreen() == nil, isDisplaySettling { return }
        guard let window, let screen = preferredScreen() ?? window.screen else { return }
        let target = CinemaScreenFit.fittedFrame(screen.frame)
        let resized = force || CinemaScreenFit.needsResize(windowFrame: window.frame, screenFrame: target)
        let changed = lastScreenFrame != screen.frame || lastScreenScale != screen.backingScaleFactor
            || lastScreenName != screen.localizedName
        if resized {
            window.setFrame(target, display: display)
        }
        if resized || changed {
            // Same-frame HiDPI changes also need a fresh AppKit/SwiftUI layout pass.
            window.contentView?.needsLayout = true
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.needsDisplay = true
            if display { window.displayIfNeeded() }
        }
        guard changed else { return }
        lastScreenFrame = screen.frame
        lastScreenScale = screen.backingScaleFactor
        lastScreenName = screen.localizedName
        screenChanged?(screen)
    }
    var openModuleFile: ((URL) -> Void)?
    var openManagement: (() -> Void)?
    @objc func showManagement() { openManagement?() }
    func application(_ application:NSApplication, open urls:[URL]) {
        if let url = urls.first(where:{ $0.isFileURL && $0.pathExtension.lowercased() == "mtmod" }) { openModuleFile?(url) }
    }
    @objc func showNAS() {
        guard let window, !finished, !pendingWindowClose, !pendingTerminate else { return }
        if let sheet = window.attachedSheet { sheet.makeKeyAndOrderFront(nil); return }
        guard NSApp.modalWindow == nil else { return }; openNAS?(window)
    }
    func raiseForHardware(screen: NSScreen) {
        guard let window, !finished, !pendingWindowClose, !pendingTerminate else { return }
        preferredDisplayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        activationCheck?.cancel()
        let app = NSApplication.shared
        // Never steal focus from an explicitly opened management or authorization window.
        if let key = app.keyWindow, key !== window, key !== window.attachedSheet { return }
        let originalFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if app.isHidden { app.unhide(nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.setFrame(screen.frame, display: true)
        fitWindowToScreen(force: true)
        let modal = window.attachedSheet ?? app.modalWindow
        let target = modal ?? window
        // This explicitly authorized hardware edge is not a passive app launch. Request activation,
        // then verify the actual key window. Mere ordering does not confer keyboard focus.
        func request() {
            if !app.isActive { app.activate(ignoringOtherApps: true) }
            target.makeKeyAndOrderFront(nil)
            if target === window { window.orderFrontRegardless() }
        }
        request()
        activationCheck = Task { @MainActor [weak self, weak target, weak window] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, !finished, !pendingTerminate, !pendingWindowClose,
                  let target, let window, target.isVisible, !app.isHidden, !window.isMiniaturized,
                  (window.attachedSheet ?? app.modalWindow ?? window) === target else { return }
            if let key = app.keyWindow, key !== target { return }
            if app.isActive && target.isKeyWindow { return }
            // Respect an intervening user app switch. Never steal focus in a polling loop.
            let nowFront = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard nowFront == originalFront || nowFront == getpid() else { return }
            if !app.isActive { app.activate(ignoringOtherApps: true) }
            target.makeKeyAndOrderFront(nil)
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            if !app.isActive || !target.isKeyWindow {
                FileHandle.standardError.write(Data("hardware-foreground: key focus not granted; no further attempts\n".utf8))
            }
        }
    }
    private var activationCheck: Task<Void, Never>?
    var nativeBrowserKey: () -> Bool = { false }
    var browserVideoFullscreen: () -> Bool = { false }
    /// WK 视频全屏窗口可能带标题样式，但仍盖住影院所在整块屏幕。
    static func isCoveringCinemaSurface(_ candidate: NSWindow, cinema: NSWindow?) -> Bool {
        guard candidate.isVisible, candidate.sheetParent == nil, !(candidate is NSPanel) else { return false }
        if candidate.styleMask.contains(.fullScreen) { return true }
        let screen = candidate.screen ?? cinema?.screen
        guard let screen else { return false }
        if candidate.frame.equalTo(screen.frame) { return true }
        if candidate.frame.contains(screen.frame.insetBy(dx: 2, dy: 2)) { return true }
        if let cinema, candidate.frame.equalTo(cinema.frame),
           candidate.frame.width >= screen.frame.width - 2,
           candidate.frame.height >= screen.frame.height - 2 { return true }
        return false
    }
    var publishInputFocus: (@MainActor (Bool) -> Void)?
    private var lastInputFocus = false
    private func inputFocus(_ active: Bool) {
        if !active { _ = field?.updateWizard(on: nil) }
        guard active != lastInputFocus else { return }; lastInputFocus = active
        if !active { cancelHeldInputs?() }; publishInputFocus?(active)
    }
    var cancelHeldInputs: (() -> Void)?
    var cursor: CinemaCursor?
    var projectionChanged: ((CinemaProjectionState) -> Void)?
    private var lastProjection: CinemaProjectionState?
    private var sinkEpisode = CinemaSinkEpisode()
    private var projectionPoll: Task<Void, Never>?
    func startProjectionMonitoring() {
        guard projectionChanged != nil else { return }
        // AppKit events drive normal edges. This fallback catches session locks, lost HDMI and
        // missing topology notifications, including when no input or render activity occurs.
        projectionPoll = Task(priority:.background) { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }; self?.refreshProjection()
            }
        }
    }
    func projectedControllerEligible() -> Bool {
        guard lastProjection?.eligible == true, lastProjection?.waitingForSink == false, NSApp.isActive, window?.isKeyWindow == true,
              window?.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return true
    }
    private func refreshProjection(forceNotKey: Bool = false) {
        guard let projectionChanged else { return }
        // 掀盖/合盖会让外屏 active/asleep 与窗口 sink 短暂不一致。稳定期内冻结投影状态，
        // 避免把一次正常的显示重配误判成“投影丢失”而暂停播放或隐藏 contentView。
        if isDisplaySettling { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32), n: UInt32 = 0
        let enumerated = CGGetOnlineDisplayList(32, &ids, &n) == .success && n < 32
        let external = ids.prefix(Int(min(n, 32))).filter { CGDisplayIsBuiltin($0) == 0 }
        let live = external.filter { CGDisplayIsActive($0) != 0 && CGDisplayIsInMirrorSet($0) == 0 }
        let session = CGSessionCopyCurrentDictionary() as? [String:Any]
        let unlocked = session?[kCGSessionOnConsoleKey as String] as? Bool == true &&
            (session?[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == getuid() && session?["CGSSessionScreenIsLocked"] as? Bool != true
        let activeNow = !finished && active && NSApp.isActive
        let ordered = !hidden && !NSApp.isHidden && window.map { $0.isVisible && !$0.isMiniaturized } == true
        let visible = ordered && window?.occlusionState.contains(.visible) == true
        let key = !forceNotKey && window?.isKeyWindow == true
        let onExternal = enumerated && displayNumber(window).map(live.contains) == true
        func uuid(_ id: UInt32) -> String? {
            guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
            return CFUUIDCreateString(nil, u) as String
        }
        let identities = Set(live.compactMap(uuid))
        let wait = sinkEpisode.sample(foreground: activeNow && ordered && key && unlocked,
            showing: visible, windowSink: onExternal ? displayNumber(window).flatMap(uuid) : nil,
            live: enumerated && identities.count == live.count ? identities : nil)
        let state = CinemaProjectionState(active: activeNow, visible: visible, key: key, unlocked: unlocked, external: onExternal,
            externalOnline: enumerated ? external.count : nil, externalActive: enumerated ? live.count : nil, waitingForSink: wait || sinkEpisode.verifiedTargetMissing)
        guard state != lastProjection else { return }; lastProjection = state; projectionChanged(state)
    }
    /// 屏幕拓扑变化（典型：合盖大屏时掀开内屏）后，WindowServer 会异步重配 backing store。
    /// 三跳恢复：前两跳只重排、尾跳才重绘；覆盖慢速 mode/scale 切换。
    private var isDisplaySettling: Bool {
        displaySettlingUntil.map { ContinuousClock.now < $0 } ?? false
    }
    private func scheduleDisplayRecovery() {
        displaySettlingUntil = ContinuousClock.now.advanced(by: .seconds(3))
        displayRecovery?.cancel()
        displayRecovery = Task { @MainActor [weak self] in
            // The first jump only re-fits without flushing a half-configured surface.
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            self?.recoverWindowSurface(flush: false)
            try? await Task.sleep(for: .milliseconds(820))
            guard !Task.isCancelled else { return }
            self?.recoverWindowSurface(flush: false)
            // Slow mode/scale switches can take up to ~2 s; the tail jump is authoritative.
            try? await Task.sleep(for: .milliseconds(2000))
            guard !Task.isCancelled else { return }
            self?.recoverWindowSurface(flush: true)
        }
    }
    private func recoverWindowSurface(flush: Bool) {
        guard let window else { return }
        // Keep the cinema on the big screen when the built-in panel comes back online.
        if let target = preferredScreen(),
           let id = (target.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
           displayNumber(window) != id {
            window.setFrame(target.frame, display: flush)
        }
        fitWindowToScreen(display: flush)
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        // A stale contentsScale is one of the ways a borderless window survives a display
        // topology change with a garbled backing store. Reapply the live screen scale.
        window.contentView?.layer?.contentsScale = window.backingScaleFactor
        window.contentView?.needsDisplay = true
        window.contentView?.layer?.setNeedsDisplay()
        guard flush else { return }
        window.displayIfNeeded()
        refresh()
    }
    func refresh() {
        fitWindowToScreen()
        let visible = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
        let cinemaKey = window?.isKeyWindow == true
        // 浏览器视频全屏时关键窗口可能是 WK 全屏窗口，或全屏窗口盖住仍保持 key 的影院窗口。
        // 全屏标志一旦成立，即使窗口样式/矩形暂时对不上，也要把光标策略留在前台。
        let coveringSurface = NSApp.windows.contains { candidate in
            candidate !== window && Self.isCoveringCinemaSurface(candidate, cinema: window)
        }
        let browserFullscreenKey = nativeBrowserKey()
        let fullscreenSurface = browserFullscreenKey || coveringSurface || browserVideoFullscreen()
        let cursorFront = !finished && active && !hidden && (visible || fullscreenSurface)
            && (cinemaKey || fullscreenSurface)
            && window?.attachedSheet == nil && NSApp.modalWindow == nil
        cursor?.setForeground(cursorFront)
        let front = !finished && active && !hidden && visible && cinemaKey
        inputFocus((front || browserFullscreenKey) && window?.attachedSheet == nil && NSApp.modalWindow == nil)
        // 首页、浏览器、设置、管理窗口、全屏播放都算前台界面：App 还在前台就保持锁定。
        // 1.5.0：先管理启动的未进入阶段不启用焦点锁定（保持普通窗口，Dock/菜单栏不被隐藏）。
        if allowsCinemaForeground() { lockForegroundPresentation() }
        let wizard = front && window?.attachedSheet == nil && NSApp.modalWindow == nil && showingExplicitWizard?() == true
        if field?.updateWizard(on: wizard ? displayNumber(window) : nil) == true { window?.contentView?.needsDisplay = true }
        field?.update(frontmost: active, visible: showingHome && !hidden && visible, displayId: displayNumber(window))
        home.update(active: active, visible: showingHome && !hidden && visible)
        refreshProjection()
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        active = true
        refresh()
    }
    func applicationWillResignActive(_ notification: Notification) {
        active = false; cancelHeldInputs?()
        refresh()
        restore()
    }
    func applicationWillHide(_ notification: Notification) { hidden = true; refresh() }
    func applicationDidUnhide(_ notification: Notification) { hidden = false; refresh() }
    func windowDidChangeScreen(_ notification: Notification) {
        scheduleDisplayRecovery()
        if field != nil { window?.contentView?.needsDisplay = true }
    }
    func windowDidChangeBackingProperties(_ notification: Notification) {
        scheduleDisplayRecovery()
    }
    func windowDidBecomeKey(_ notification: Notification) {
        if allowsCinemaForeground() { NSApp.presentationOptions = [.hideDock,.hideMenuBar] }
        refresh()
    }
    func windowDidResignKey(_ notification: Notification) {
        refresh()
        // 浏览器全屏窗口接管 key 时仍算影院前台，不要把输入焦点清掉。
        if !nativeBrowserKey() { inputFocus(false) }
        refreshProjection(forceNotKey: true)
    }
    /// App 在前台时，所有界面都隐藏 Dock 和菜单栏。切到别的 App 或退出时由 `restore()` 交还。
    private func lockForegroundPresentation() {
        guard !finished, active, !hidden else { return }
        let locked: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]
        if !NSApp.presentationOptions.isSuperset(of: locked) {
            NSApp.presentationOptions = locked
        }
    }
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        scheduleDisplayRecovery()
    }
    var refreshVolumeOverlay: (() -> Void)?
    func windowWillBeginSheet(_ notification: Notification) {
        inputFocus(false)
        Task { @MainActor [weak self] in self?.refreshVolumeOverlay?() }
    }
    func windowDidEndSheet(_ notification: Notification) { refreshVolumeOverlay?(); refresh() }
    func windowDidChangeOcclusionState(_ notification: Notification) { refresh() }
    func windowDidMiniaturize(_ notification: Notification) { refresh() }
    func windowDidDeminiaturize(_ notification: Notification) { refresh() }
    var filePageOpen: () -> Bool = { false }
    var closePage: () async -> Void = {}
    private var pendingWindowClose = false
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard filePageOpen() else { return true }
        if !pendingWindowClose {
            pendingWindowClose = true
            Task { @MainActor in await closePage(); sender.close() }
        }
        return false
    }
    var userClosedUI: (@MainActor () -> Void)?
    private func recordUserClose() {
        userClosedUI?()
        userClosedUI = nil // Closing the last window also terminates the app; count it once.
    }
    func windowWillClose(_ notification: Notification) { recordUserClose(); finish() }
    func applicationWillTerminate(_ notification: Notification) { finish() }
    func finish() {
        guard !finished else { return }; finished = true
        projectionPoll?.cancel(); projectionPoll = nil; displayRecovery?.cancel(); displayRecovery = nil; refreshProjection()
        inputFocus(false); activationCheck?.cancel(); activationCheck = nil
        cursor?.finish(); field?.finish(); stopLease(); home.end(); restore()
    }
    @objc func quitCinema() { recordUserClose(); NSApplication.shared.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if pendingTerminate { return .terminateLater }
        guard filePageOpen() || (field != nil && leaseIsHeld()) else { finish(); return .terminateNow }
        pendingTerminate = true; inputFocus(false)
        Task { @MainActor in
            await closePage(); finish()
            let deadline = ContinuousClock.now.advanced(by: .seconds(2.5))
            while self.leaseIsHeld(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    private func restore() { NSApplication.shared.presentationOptions = previous }
}
