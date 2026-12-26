// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaBrowserRoute.swift · 责任: 同窗浏览器页面、语义输入与退出清理
import AppKit
import CoreKit
import M08Browser
import M14Ops
import M13Shell
import SwiftUI
import WebKit

@MainActor enum CinemaBrowserRoute {
    typealias TextInput = @MainActor (String) async -> String?

    /// 必须在用户进入浏览器时才调用。配置由 M00 绑定 M08，键盘仍由外壳唯一输入源驱动。
    static func makePage(config: any ConfigClient, keyboard: any MTTextInputPresenting,
                         onExit: @escaping @MainActor () -> Void) -> MTBrowserPage {
        makePage(config: config, textInput: { prompt in
            await keyboard.present(initial: "", prompt: prompt, mode: .text)
        }, onExit: onExit)
    }

    static func makePage(config: any ConfigClient, textInput: @escaping TextInput,
                         onExit: @escaping @MainActor () -> Void) -> MTBrowserPage {
        makePage(config:config, browserKeyboard:{ _,prompt,_ in await textInput(prompt) }, onExit:onExit)
    }

    static func makePage(config: any ConfigClient, initialURL: URL? = nil, browserKeyboard: @escaping BrowserDockedKeyboard,
                         canvasKeyboard: BrowserCanvasKeyboard? = nil, secureBrowserKeyboard: BrowserDockedKeyboard? = nil, library: MTModuleLibrary? = nil,
                         importTorrent: BrowserTorrentImporter? = nil, onExit: @escaping @MainActor () -> Void) -> MTBrowserPage {
        let controller = BrowserController(config: config, initialURL: initialURL)
        controller.setTorrentImporter(importTorrent)
        let lifetime = Lifetime()
        if let library {
            lifetime.modules = Task { @MainActor [weak lifetime, weak controller] in
                let stream = await library.events()
                @MainActor func sync() async {
                    let loaded = (try? await library.contributions()) ?? []
                    guard !Task.isCancelled, lifetime?.closed == false else { return }
                    let modules = loaded.compactMap { item -> MTBrowserResourceModule? in
                        guard let profiles = try? item.profiles.map({ try JSONDecoder().decode(MTBrowserSiteProfile.self, from: $0) }) else { return nil }
                        return MTBrowserResourceModule(id: item.manifest.id, name: item.manifest.name, version: item.manifest.version,
                            patterns: item.manifest.sitePatterns.map { .init(hosts: $0.hosts, pathPrefix: $0.pathPrefix) },
                            styles: item.styles, scripts: item.scripts, profiles: profiles, hints: item.hints)
                    }
                    guard let controller else { return }
                    controller.replaceResourceModules(modules)
                    let active = Set(controller.activeResourceModuleIDs)
                    for item in loaded where !active.contains(item.manifest.id) {
                        try? await library.reportActivationFailure(id: item.manifest.id, sha256: item.sha256)
                    }
                }
                await sync()
                for await event in stream {
                    if Task.isCancelled { break }
                    if ["installed", "updated", "enabled", "disabled", "rolledBack", "uninstalled", "activationFailed"].contains(event.kind) { await sync() }
                }
            }
        }
        let canvasDock: BrowserCanvasKeyboard? = { prompt, coverage, onBackspace in
            guard lifetime.isActive, let canvasKeyboard else { return nil }
            let result = await canvasKeyboard(prompt, coverage, onBackspace)
            return lifetime.isActive ? result : nil
        }
        let content = BrowserView(controller: controller, dockedKeyboard: { initial,prompt,coverage in
            guard lifetime.isActive else { return nil }
            let text = await browserKeyboard(initial,prompt,coverage)
            return lifetime.isActive ? text : nil
        }, canvasKeyboard: canvasDock, secureDockedKeyboard: { _,prompt,coverage in
            guard lifetime.isActive, let secureBrowserKeyboard else { return nil }
            let text = await secureBrowserKeyboard("",prompt,coverage)
            return lifetime.isActive ? text : nil
        }, onExit: {
            guard !lifetime.closed else { return }
            onExit()
        }, keyboardFallback: false, submitOnInsert: true)
        let host = NSHostingView(rootView: content)
        lifetime.host = host
        let page = MTBrowserPage(view: AnyView(Surface(host: host, lifetime: lifetime)), handle: { event in
            guard !lifetime.closed, let action = Self.action(for: event) else { return false }
            if action == .back {
                lifetime.cancelInput()
                if controller.hasTorrentDecision || !controller.escapeFullscreen() { _ = await controller.handle(.back) }
            } else if controller.hasTorrentDecision {
                if action == .confirm {
                    // Resolve before any new input can be queued behind an earlier zoom/click.
                    lifetime.cancelInput()
                    _ = await controller.handle(.confirm)
                }
            } else {
                if action == .confirm, !lifetime.hasPendingZoom {
                    // Plain confirmations are native and do not wait behind a DOM focus/scroll reply.
                    _ = await controller.handle(.confirm)
                    return true
                }
                let followsZoom = action == .confirm || action == .zoomIn || action == .zoomOut
                lifetime.submit(zoom: action == .zoomIn || action == .zoomOut, followsZoom: followsZoom) {
                    // A previously queued for the webpage is not consent to a later download prompt.
                    guard !controller.hasTorrentDecision else { return }
                    _ = await controller.handle(action)
                }
            }
            // .exitRequested 由 BrowserView.onExit 单独处理，不再向首页重放同一按键。
            return true
        }, insertRemoteText: { text, backspaces, submit in
            guard !lifetime.closed, !controller.hasTorrentDecision else { return false }
            if !text.isEmpty || backspaces > 0 {
                return await controller.handle(.remoteText(text, backspaces: backspaces)) == .textInserted
            }
            if submit { return await controller.handle(.pressEnter) == .textInserted }
            return false
        }, pressWebKey: { code, characters in
            // 1.5.0.16：AI/合成按键走网页专用通道，不再 post 进外壳 KeyboardInputSource
            // （Escape 曾触发 `.back`→无历史 goBack→`.exitRequested`→leaveBrowser 回主界面）。
            // Escape 先处理浏览器自己的安全层（种子确认、视频全屏），其余一律送进网页；
            // 这里绝不发布 `.exitRequested`，也不会退出浏览器。
            guard !lifetime.closed else { return false }
            if code == 53 {
                lifetime.cancelInput()
                if controller.hasTorrentDecision { _ = await controller.handle(.back); return true }
                if controller.escapeFullscreen() { return true }
            }
            guard let host = lifetime.host else { return false }
            return await Self.deliverWebKey(code: code, characters: characters, host: host, lifetime: lifetime)
        }, markRemoteInteraction: {
            // 1.3.8 缺陷一：手机来源交互标记。手机点按/确认/触摸板点击只聚焦字段、不呼出 Mac 屏幕键盘，
            // 随后的手机文本由 insertRemoteText 转发。物理手柄/Mac 本机点击不经过这里。
            guard !lifetime.closed else { return }
            controller.noteRemoteInteraction()
        }, tap: { point, window in
            // 浏览器/光标界面的手机点按：光标移到点按处再按 A；不移动系统鼠标。
            // 点在上方标题栏/浏览器 chrome 或窗口不匹配时 controller 返回 .ignored 且不动作；
            // 浏览器路由不回落原生点击，所以统一返回 true 表示由浏览器消费了这次点按。
            guard !lifetime.closed else { return false }
            _ = await controller.tap(atWindowPoint: point, in: window)
            return true
        }, moveCursor: { dx, dy in
            // 1.3.6 触摸板单指拖动：按浏览器视口比例 × 灵敏度移动虚拟光标；不移动系统鼠标、不点击。
            guard !lifetime.closed else { return false }
            return controller.advanceCursorNormalized(dx: dx, dy: dy)
        }, scrollBy: { pixels in
            // 1.3.7 触摸板双指/滚动摇杆：网页内按像素滚动；WKWebView 不响应 App 内合成滚轮，走 JS。
            guard !lifetime.closed, !controller.hasTorrentDecision else { return false }
            return await controller.scrollByPixels(pixels)
        }, cursorWindowPoint: { window in
            // 1.3.6 触摸板双指滚动落点：虚拟光标在目标窗口中的窗口坐标；拿不到返回 nil 由调用方回退。
            guard !lifetime.closed else { return nil }
            return controller.cursorWindowPoint(in: window)
        }, page: { direction in
            guard lifetime.isActive else { return }
            lifetime.submit { _ = await controller.handle(.triggerPage(direction == .up ? .up : .down)) }
        }, stick: { x, y in
            guard (x == 0 && y == 0) || lifetime.isActive else { return }
            controller.steerCursor(x: x, y: y)
        }, isEditingText: { controller.isEditingText }, toggleFullscreen: {
            guard !controller.hasTorrentDecision else { return }
            if controller.escapeFullscreen() { lifetime.cancelInput(); return }
            guard lifetime.isActive else { return }
            lifetime.submit { _ = await controller.handle(.toggleVideoFullscreen) }
        }, command: { command in
            // 快捷菜单「浏览器功能」二级菜单。菜单关闭后才执行，页面已重新可见。
            guard !lifetime.closed else { return }
            switch command {
            case .openAddress:
                if let text = await browserKeyboard("", "打开网址或搜索", { _ in }), !lifetime.closed { _ = await controller.handle(.search(text)) }
            case .back: controller.goBackInHistory()
            case .toggleBackButton: controller.toggleBackButtonDisabled()
            case .forward: controller.goForwardInHistory()
            case .reload: await controller.reload()
            case .clearSiteCache: await controller.clearSiteCacheAndReload()
            case .sitePanel: await controller.toggleSitePanel()
            case .startPage: controller.openHome()
            case .closePage: controller.closePage()
            case .summonKeyboard:
                // SwiftUI updates the disabled browser surface after the menu action returns
                // to the run loop. Avoid dropping the request during that focus transition.
                let pageURL = controller.currentState().url
                guard await lifetime.waitForKeyboardRoute(), controller.canSummonKeyboard,
                      controller.currentState().url == pageURL else { return }
                await controller.summonKeyboard()
            }
        }, canGoBack: {
            !lifetime.closed && controller.canGoBack
        }, canGoForward: {
            !lifetime.closed && controller.canGoForward
        }, pageState: {
            // 1.5.0.18：get_browser_state 的白名单快照。只转页面元数据，不读页面正文。
            guard !lifetime.closed else { return nil }
            let state = controller.currentState()
            return MTBrowserPageState(url: state.url?.absoluteString, title: state.title,
                                      isLoading: state.isLoading, canGoBack: state.canGoBack)
        }, canClearSiteCache: {
            !lifetime.closed && controller.canClearSiteCache
        }, canSummonKeyboard: {
            !lifetime.closed && controller.canSummonKeyboard
        }, isBackButtonDisabled: {
            !lifetime.closed && controller.isBackButtonDisabled
        }, sites: {
            guard !lifetime.closed else { return .empty }
            let links = controller.webLinks
            let current = controller.currentPageLink.map { MTBrowserLink(url: $0.url, title: $0.title) }
            return MTBrowserSiteSnapshot(
                current: current,
                isFavorite: current.map { links.isFavorite($0.url) } ?? false,
                isPinned: current.map { links.isPinned($0.url) } ?? false,
                favorites: links.favorites.map { MTBrowserLink(url: $0.url, title: $0.title) },
                pinned: links.pinnedSites.map { MTBrowserLink(url: $0.url, title: $0.title) })
        }, toggleFavorite: {
            guard !lifetime.closed, let page = controller.currentPageLink else { return }
            let links = controller.webLinks
            try? links.setFavorite(!links.isFavorite(page.url), url: page.url, title: page.title)
        }, togglePinned: {
            guard !lifetime.closed, let page = controller.currentPageLink else { return }
            let links = controller.webLinks
            try? links.setPinned(!links.isPinned(page.url), url: page.url, title: page.title)
        }, openLink: { url in
            guard !lifetime.closed else { return }
            Task { @MainActor in await controller.open(url) }
        }, setStandby: { standby in lifetime.cancelInput(); controller.setStandby(standby) }, stopMedia: { lifetime.cancelInput(); controller.stopMedia() }, shutdown: {
            guard !lifetime.closed else { return }
            lifetime.closed = true
            lifetime.cancelInput(); lifetime.modules?.cancel()
            controller.stopMedia()
            host.removeFromSuperview()
            CinemaBrowserOutputGain.clearApply(for: lifetime)
            controller.shutdown()
        })
        CinemaBrowserOutputGain.bind(lifetime) { [weak controller] level in
            controller?.applyOutputGain(level)
        }
        Task { @MainActor [weak controller] in
            let level = await CinemaBrowserOutputGain.currentLevel()
            guard let controller, !lifetime.closed else { return }
            controller.applyOutputGain(level)
        }
        // 网页视频全屏状态交给外壳：外壳据此隐藏底部按键导航条等自己的浮层。
        controller.onVideoFullscreenChanged = { [weak page] active in
            page?.onVideoFullscreenChange?(active)
        }
        controller.onMediaPlaybackChanged = { [weak page] playing in page?.onMediaPlaybackChange?(playing) }
        controller.onPageFrame = { [weak page] window, rect in page?.onPageFrame?(window, rect) }
        return page
    }

    @MainActor private final class Lifetime {
        weak var host: NSView?
        var modules: Task<Void, Never>?
        var input: Task<Void, Never>?
        var generation = UUID()
        private var zoomInFlight = false
        private struct PendingInput {
            let isZoom: Bool
            let work: @MainActor () async -> Void
        }
        private var pending: [PendingInput] = []
        var hasPendingZoom: Bool { zoomInFlight || pending.contains(where: \.isZoom) }
        func cancelInput() {
            generation = UUID()
            input?.cancel()
            input = nil
            pending.removeAll()
            zoomInFlight = false
        }
        func submit(zoom: Bool = false, followsZoom: Bool = false, _ work: @escaping @MainActor () async -> Void) {
            guard !closed else { return }
            let action = PendingInput(isZoom: zoom, work: work)
            if input != nil {
                // Keep X/Y then A ordered across async zoom persistence. Don't queue
                // unrelated actions behind editors or replay a held button without a bound.
                guard followsZoom, zoomInFlight || pending.contains(where: \.isZoom), pending.count < 8 else { return }
                pending.append(action)
                return
            }
            start(action)
        }
        private func start(_ action: PendingInput) {
            let token = generation
            zoomInFlight = action.isZoom
            input = Task { @MainActor in
                guard !Task.isCancelled else { return }
                await action.work()
                guard generation == token, !Task.isCancelled else { return }
                input = nil
                zoomInFlight = false
                if !pending.isEmpty { start(pending.removeFirst()) }
            }
        }
        func waitForKeyboardRoute() async -> Bool {
            guard let window = host?.window else { return false }
            let deadline = ContinuousClock.now + .milliseconds(450)
            repeat {
                guard !Task.isCancelled, !closed, host?.window === window,
                      NSApplication.shared.isActive else { return false }
                if isActive { return true }
                do { try await Task.sleep(for: .milliseconds(15)) }
                catch { return false }
            } while ContinuousClock.now < deadline
            return false
        }
        var closed = false
        var routeEnabled = false
        var isActive: Bool {
            !closed && routeEnabled && NSApplication.shared.isActive && host?.window?.isKeyWindow == true
        }
    }

    private struct Surface: NSViewRepresentable {
        let host: NSView
        let lifetime: Lifetime
        @Environment(\.isEnabled) private var enabled
        init(host: NSView, lifetime: Lifetime) { self.host = host; self.lifetime = lifetime }
        func makeNSView(context: Context) -> NSView {
            let container = NSView()
            host.frame = container.bounds
            host.autoresizingMask = [.width, .height]
            container.addSubview(host)
            return container
        }
        func updateNSView(_ nsView: NSView, context: Context) {
            if lifetime.routeEnabled && !enabled { lifetime.cancelInput() }
            lifetime.routeEnabled = enabled
        }
    }

    static func action(for event: MTInputEvent) -> MTBrowserInputEvent? {
        switch event {
        // 1005.7：方向键/D-pad 做“元素焦点导航”（跳到最近可交互元素），左摇杆仍是自由光标。
        // 没有可跳转元素时 M08 自动回退为移动光标一步。
        case .move(.up), .key(.up): .focus(.up)
        case .move(.down), .key(.down): .focus(.down)
        case .move(.left), .key(.left): .focus(.left)
        case .move(.right), .key(.right): .focus(.right)
        case .confirm, .key(.enter): .confirm
        case .back, .key(.escape), .key(.backspace): .back
        case .subtitle: .zoomIn       // 默认 X
        case .audioTrack: .zoomOut    // 默认 Y
        case .seek(deltaMs: -10_000): .scroll(.up)   // 默认 LB，不消费 LT
        case .seek(deltaMs: 10_000): .scroll(.down)  // 默认 RB，不消费 RT
        case .menu: .toggleSitePanel
        case .openSettings: .toggleReadingMode
        case .playPause: .toggleVideoPlayback
        case .textInput(let text): .text(text)
        default: nil
        }
    }

    // MARK: - 1.5.0.16 AI / 合成键盘 → 网页

    /// 把一次 AI/合成按键直接送给当前 WKWebView（真实 AppKit keyDown/keyUp），不经过
    /// `KeyboardInputSource`，也不经过窗口的退出/确认分支。返回是否已送进网页。
    @MainActor private static func deliverWebKey(code: UInt16, characters: String,
                                                 host: NSView, lifetime: Lifetime) async -> Bool {
        guard !lifetime.closed, let window = host.window, let web = findWebView(in: host) else { return false }
        let previous = window.firstResponder
        let previousIsWeb = previous === web || ((previous as? NSView)?.isDescendant(of: web) ?? false)
        if !previousIsWeb { _ = window.makeFirstResponder(web) }
        defer {
            if !previousIsWeb, let previous, let view = previous as? NSView, view.window === window {
                _ = window.makeFirstResponder(view)
            }
        }
        // 与 WKWebEngine.typeText 一致：先让 first responder 切换在 run-loop 里落定，
        // 再把 keyDown/keyUp 送进网页（WebKit 才会按页面焦点生成 DOM keydown/keyup）。
        if !window.isKeyWindow, window.canBecomeKey { window.makeKey() }
        try? await Task.sleep(for: .milliseconds(20))
        guard !Task.isCancelled, !lifetime.closed, web.window != nil else { return false }
        guard let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          characters: characters, charactersIgnoringModifiers: characters,
                                          isARepeat: false, keyCode: code),
              let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        characters: characters, charactersIgnoringModifiers: characters,
                                        isARepeat: false, keyCode: code) else { return false }
        web.keyDown(with: down)
        web.keyUp(with: up)
        return true
    }

    /// `BrowserView` 把 WKWebView 嵌在 SwiftUI/AppKit 视图树里；按层级找到当前网页视图。
    @MainActor private static func findWebView(in root: NSView) -> WKWebView? {
        if let web = root as? WKWebView { return web }
        for sub in root.subviews {
            if let found = findWebView(in: sub) { return found }
        }
        return nil
    }
}
