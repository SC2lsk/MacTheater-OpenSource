// SPDX-License-Identifier: GPL-3.0-or-later
import CoreFoundation
import Foundation
import AppKit
import CoreKit
import ScreenCaptureKit

/// Chooses which ScreenCaptureKit display `screenshotJPEG` captures.
///
/// `NSScreen.frame` uses AppKit's bottom-left global coordinate space while `SCDisplay.frame`
/// uses ScreenCaptureKit's top-left coordinate space. On the external VX2771 the same display is
/// `(1408, -199, 1920, 1080)` in AppKit but `(1408, 0, 1920, 1080)` in ScreenCaptureKit, so an
/// equality check on `frame` fails on a secondary display and falls back to the built-in screen.
/// Match the window screen's `NSScreenNumber` against `SCDisplay.displayID` instead.
public enum ScreenCaptureDisplayPicker {
    struct DisplayBox: Equatable, Sendable {
        let id: UInt32
        let frame: CGRect
    }

    public static func displayID(of screen: NSScreen?) -> UInt32? {
        (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func choose(ids: [UInt32], screenID: UInt32?) -> UInt32? {
        if let screenID, ids.contains(screenID) { return screenID }
        return ids.first
    }

    /// `window.screen` 罕见为 nil（窗口离屏/过渡态）时的二级回退：用窗口 frame 中心点落在哪块
    /// NSScreen 的 frame 里（AppKit 坐标）找 displayID；不能直接 `displays.first`（那是内置屏）。
    static func displayID(containing point: CGPoint, in boxes: [DisplayBox]) -> UInt32? {
        boxes.first(where: { $0.frame.contains(point) })?.id
    }

    static func boxes(for screens: [NSScreen] = NSScreen.screens) -> [DisplayBox] {
        screens.compactMap { screen in
            guard let id = displayID(of: screen) else { return nil }
            return DisplayBox(id: id, frame: screen.frame)
        }
    }
}

/// Deliberately limited semantic adapter. Neither media paths nor generic input
/// events are exposed to the host's AI command pipeline.
@MainActor public final class CinemaAutomation {
    public enum Issue: Error, Equatable { case changed, unavailable, unconfirmed, outOfRange }
    public struct Playback: Sendable {
        public let generation: UUID
        public let phase: String
        public let positionMs, durationMs: Int64
    }
    /// R0 detail for `get_playback_state`. Every optional field is nil when its injected
    /// read-only provider is absent or could not be read; callers must print it as unknown.
    public struct PlaybackDetail: Equatable, Sendable {
        public let generation: UUID
        public let phase: String
        public let positionMs, durationMs: Int64
        public let volumePercent: Int?
        public let muted: Bool?
    }
    /// R0 detail for `get_app_state`. Only these whitelisted fields cross the boundary: no
    /// path, title, user name, file name or arbitrary key from the `/api/state` payload.
    public struct AppState: Equatable, Sendable {
        public let route: String
        public let windowVisible: Bool?
        public let inputAvailable: Bool?
        public let keyboardOpen: Bool?
        public let mediaCleanup: String?
        public let sampled: Bool
    }
    public struct SeekReceipt: Equatable, Sendable {
        public let deltaSeconds: Int
        public let fromMs: Int64
        public let targetMs: Int64
        public let readbackMs: Int64
        public let toleranceMs: Int64
    }
    /// Selection of one anonymous download-list index in the *current* snapshot.
    public struct DownloadTarget: Equatable, Sendable {
        public let index: Int
        public let id: String
        public let paused: Bool
        public let finished: Bool
    }
    public struct DownloadReceipt: Equatable, Sendable {
        public let index: Int
        public let paused: Bool
        public let changed: Bool
        public let stateText: String
    }

    private weak var session: ShellPageSession?
    private weak var window: NSWindow?
    private var audioStep: (@MainActor (Bool) async -> Int?)?
    private var audioSetMuted: (@MainActor (Bool) async -> Bool?)?
    private var memoryDirectory: URL?
    private var stateProvider: (@MainActor () -> String)?
    private var volumeProvider: (@MainActor () async -> Int?)?
    private var muteProvider: (@MainActor () -> Bool?)?
    /// 1.5.1：由 MTApp 注入的 M09 手柄输入通道（真实输入源 + 当前映射 + 外壳处理）。
    private var gamepadSimulator: ((String) -> Bool)?
    private let seekTimeout: Duration
    /// Fixed readback band: the reported position must be within ±1 s of the target.
    /// While the player was playing, forward drift equal to the elapsed wall time is allowed.
    let seekToleranceMs: Int64 = 1_000
    let downloadLimit = 20

    public init(seekTimeout: Duration = .seconds(3)) { self.seekTimeout = seekTimeout }
    func attach(_ session: ShellPageSession, window: NSWindow? = nil) { self.session = session; self.window = window }

    /// 1.5.1：AI 手柄按键模拟通道。`button` 是 GamepadButton 的 rawValue（a/b/x/y/menu/start/lb/rb/
    /// lt/rt/dpad.* / leftStick.*）；注入方负责走正在运行的 M09 输入源。未接线时工具返回不可用。
    public func setGamepadSimulator(_ simulate: ((String) -> Bool)?) { gamepadSimulator = simulate }
    public static let gamepadButtonNames: [String] = [
        "a", "b", "x", "y", "menu", "start", "lb", "rb", "lt", "rt",
        "dpad.up", "dpad.down", "dpad.left", "dpad.right",
        "leftStick.up", "leftStick.down", "leftStick.left", "leftStick.right",
    ]

    /// Injected from the same `/api/state` provider the phone uses. Read-only, main-actor only.
    public func setStateProvider(_ provider: @escaping @MainActor () -> String) { stateProvider = provider }
    /// Injected from the host's authoritative volume readback and mute state. Neither getter
    /// writes anything; a nil result (or absent provider) is reported as unknown.
    public func setPlaybackEnvironment(volume: @escaping @MainActor () async -> Int?,
                                       muted: @escaping @MainActor () -> Bool?) {
        volumeProvider = volume
        muteProvider = muted
    }

    public func openConfirmedSite(_ url: URL) throws {
        try Task.checkCancellation()
        guard let session, session.showingHome, session.homeNotice == nil, session.router.overlay == nil,
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { throw Issue.changed }
        session.openBrowser(url)
        guard session.browser != nil else { throw Issue.unconfirmed }
    }

    /// 1.5.1：把指定 http(s) 链接固定到影院主屏幕卡片。**复用浏览器现有那套**
    /// `CinemaWebLinks.setPinned(_:url:title:)`（与 `togglePinned`/快捷菜单同一份 web-links.json，
    /// 同一 URL 去重、标题校验、持久化与发布逻辑），不另建卡片存储。
    public func pinHomeCard(urlString: String, title: String = "") async throws -> String {
        guard let session else { throw Issue.unavailable }
        guard let url = URL(string: urlString), CinemaWebLinks.isSupported(url) else { throw Issue.changed }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolved = trimmed
        if resolved.isEmpty, let page = session.browser?.pageState(), page.url == url.absoluteString {
            resolved = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if resolved.isEmpty { resolved = url.host ?? url.absoluteString }
        do { try session.webLinks.setPinned(true, url: url, title: resolved) }
        catch { throw Issue.changed }
        guard session.webLinks.isPinned(url) else { throw Issue.unconfirmed }
        let stored = session.webLinks.pinnedSites.first { $0.url == url }?.title ?? resolved
        return "已把「\(stored)」固定到影院主屏幕卡片（\(url.absoluteString)）；当前共 \(session.webLinks.pinnedSites.count) 张固定卡。回首页即可看到，相同链接不会重复添加。"
    }

    /// 1.5.1：模拟手柄按键（按下→松开）。由宿主接 `WorkspaceGamepad`→M09 输入源，因此当前
    /// 手柄映射、外壳按键路径与真实手柄一致；不依赖真手柄连接。
    public func gamepadButton(_ button: String) async throws -> String {
        guard Self.gamepadButtonNames.contains(button) else { throw Issue.changed }
        guard let gamepadSimulator else { throw Issue.unavailable }
        guard gamepadSimulator(button) else { throw Issue.unavailable }
        return "已模拟手柄按键「\(button)」（按下→松开，走当前手柄映射与输入通道）。请用 get_app_state 或 screenshot 回读结果。"
    }

    public var route: String {
        guard let s = session else { return "offline" }
        if s.workspace?.coversPage == true || s.phone != nil { return "overlay" }
        if s.showingHome { return "home" }
        if s.browser != nil { return "browser" }
        if s.downloads != nil { return "downloads" }
        if s.files?.slice.presented != nil { return "player" }
        return "files"
    }

    public var playback: Playback? {
        guard route == "player", let slice = session?.files?.slice, !slice.isLeaving,
              slice.playback.mediaID != nil else { return nil }
        let player = slice.playback
        return Playback(generation: player.instance, phase: player.phase.remoteLabel,
                        positionMs: player.positionMs, durationMs: player.durationMs)
    }

    // MARK: - R0 state details

    public func appState() -> AppState {
        var windowVisible: Bool?, inputAvailable: Bool?, keyboardOpen: Bool?, mediaCleanup: String?
        if let stateProvider, let object = Self.object(stateProvider()) {
            windowVisible = Self.strictBool(object["windowVisible"])
            inputAvailable = Self.strictBool(object["inputAvailable"])
            keyboardOpen = Self.strictBool(object["keyboardOpen"])
            if let raw = object["mediaCleanup"] as? String, Self.cleanupValues.contains(raw) { mediaCleanup = raw }
        }
        return AppState(route: route, windowVisible: windowVisible, inputAvailable: inputAvailable,
                        keyboardOpen: keyboardOpen, mediaCleanup: mediaCleanup,
                        sampled: windowVisible != nil || inputAvailable != nil || keyboardOpen != nil
                            || mediaCleanup != nil)
    }

    public func appStateSummary() -> String {
        let state = appState()
        var lines = ["影院页面：\(state.route)",
                     "窗口可见：\(Self.unknownable(state.windowVisible))",
                     "可输入：\(Self.unknownable(state.inputAvailable))",
                     "键盘打开：\(Self.unknownable(state.keyboardOpen))"]
        if let cleanup = state.mediaCleanup {
            lines.append("媒体清理：\(Self.cleanupText(cleanup))")
        }
        if !state.sampled {
            lines.append("（实时窗口与输入状态采样不可用，以上为未知，未推断。）")
        }
        return lines.joined(separator: "\n")
    }

    public func playbackDetail() async -> PlaybackDetail? {
        guard let info = playback else { return nil }
        var volume: Int?
        if let volumeProvider, let value = await volumeProvider(), (0...100).contains(value) { volume = value }
        var muted: Bool?
        if let muteProvider { muted = muteProvider() }
        return PlaybackDetail(generation: info.generation, phase: info.phase, positionMs: info.positionMs,
                              durationMs: info.durationMs, volumePercent: volume, muted: muted)
    }

    /// Returns nil when there is no controllable file player (the caller keeps its existing
    /// "no player" wording). Unknown volume/mute are explicit, never guessed from 0/false.
    public func playbackSummary() async -> String? {
        guard let detail = await playbackDetail() else { return nil }
        var lines = ["播放器：\(detail.phase)，进度 \(detail.positionMs / 1000) / \(detail.durationMs / 1000) 秒"]
        if let volume = detail.volumePercent { lines.append("音量：\(volume)%") } else { lines.append("音量：未知") }
        lines.append("静音：\(Self.unknownable(detail.muted))")
        return lines.joined(separator: "\n")
    }

    private static let cleanupValues: Set<String> = ["none", "pending", "done", "timedOut"]

    private static func cleanupText(_ value: String) -> String {
        switch value {
        case "none": "无"
        case "pending": "待完成"
        case "done": "已完成"
        case "timedOut": "超时未确认"
        default: "未知"
        }
    }

    private static func unknownable(_ value: Bool?) -> String {
        guard let value else { return "未知" }
        return value ? "是" : "否"
    }

    private static func object(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    /// JSONSerialization bridges JSON `true`/`false` to CFBoolean; a number (1/0) or string must
    /// not be coerced into a boolean state reading.
    private static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    // MARK: - R1 playback

    public func setPaused(_ paused: Bool, expected: UUID) async throws {
        try Task.checkCancellation()
        guard playback?.generation == expected, let player = session?.files?.slice.playback else { throw Issue.changed }
        guard player.phase == .paused || player.phase == .playing else { throw Issue.unavailable }
        if paused == (player.phase == .paused) { return }
        let deadline = ContinuousClock.now + .seconds(3)
        let command = player.requestPauseState(paused, generation: expected, deadline: deadline)
        defer { command.cancel() }
        repeat {
            try Task.checkCancellation()
            guard playback?.generation == expected else { throw Issue.changed }
            if player.phase == (paused ? .paused : .playing) { return }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        throw Issue.unconfirmed
    }

    /// Relative seek by a bounded integer number of seconds on the file player bound at turn
    /// start. The coordinator clamps to `0...durationMs`; a clamped no-op is refused before
    /// dispatch. Readback requires both directional movement and a position within
    /// `seekToleranceMs` of the target (plus played-time drift), or throws `.unconfirmed`.
    /// Only `.changed`/`.unavailable` are thrown before `PlaybackCoordinator.seek(toMs:)` is
    /// queued; every post-dispatch failure is `.unconfirmed` so the ledger stays conservative.
    public func seek(bySeconds deltaSeconds: Int, expected: UUID, timeout: Duration? = nil) async throws -> SeekReceipt {
        try Task.checkCancellation()
        guard (-60...60).contains(deltaSeconds), deltaSeconds != 0 else { throw Issue.unavailable }
        guard let slice = session?.files?.slice, !slice.isLeaving,
              playback?.generation == expected else { throw Issue.changed }
        let player = slice.playback
        guard player.phase == .playing || player.phase == .paused else { throw Issue.unavailable }
        let before = player.positionMs
        let duration = player.durationMs
        guard duration > 0 else { throw Issue.unavailable }
        let deltaMs = Int64(deltaSeconds) * 1_000
        let (sum, overflow) = before.addingReportingOverflow(deltaMs)
        let target = overflow ? (deltaMs > 0 ? duration : 0) : min(duration, max(0, sum))
        guard target != before else { throw Issue.unavailable }
        let playing = player.phase == .playing
        let started = ContinuousClock.now
        let deadline = started + (timeout ?? seekTimeout)
        player.seek(toMs: target)
        repeat {
            try Task.checkCancellation()
            guard playback?.generation == expected, !slice.isLeaving else { throw Issue.unconfirmed }
            let phase = player.phase
            if phase == .idle || phase == .failed || phase == .ended { throw Issue.unconfirmed }
            let position = player.positionMs
            let elapsed = Self.milliseconds(from: started, to: ContinuousClock.now)
            let allowedDrift = playing ? elapsed : 0
            let moved = deltaMs > 0 ? position > before : position < before
            if moved, abs(position - target) <= seekToleranceMs + allowedDrift {
                return SeekReceipt(deltaSeconds: deltaSeconds, fromMs: before, targetMs: target,
                                   readbackMs: position, toleranceMs: seekToleranceMs)
            }
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(30))
        } while true
        throw Issue.unconfirmed
    }

    private static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int64 {
        let components = start.duration(to: end).components
        return max(0, components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - R1 downloads (anonymous index only)

    /// Anonymous rows exactly as `list_downloads` shows them: first 20 snapshot items in engine
    /// order, numbered from 1. Callers never receive or pass a task ID or path.
    public func downloadTargets(control: any MTDownloadControlling) -> [DownloadTarget] {
        Array(control.snapshot().prefix(downloadLimit).enumerated().map { index, row in
            DownloadTarget(index: index + 1, id: row.id, paused: row.isPaused, finished: row.isFinished)
        })
    }

    public func downloadTarget(index: Int, control: any MTDownloadControlling) throws -> DownloadTarget {
        guard (1...downloadLimit).contains(index) else { throw Issue.outOfRange }
        let rows = downloadTargets(control: control)
        guard rows.indices.contains(index - 1) else { throw Issue.outOfRange }
        return rows[index - 1]
    }

    /// Pause/resume the bound anonymous row, then re-read `snapshot()` and require that the same
    /// task exists and its paused state matches the request. A task that vanished, moved to a
    /// different index, changed state, or did not change is `.changed` (before dispatch) or
    /// `.unconfirmed` (after dispatch) — never success. Already-desired state is a confirmed
    /// no-op (`changed == false`) and does not call pause/resume.
    public func controlDownload(_ target: DownloadTarget, pause: Bool,
                                control: any MTDownloadControlling) async throws -> DownloadReceipt {
        try Task.checkCancellation()
        let current = try downloadTarget(index: target.index, control: control)
        guard current == target else { throw Issue.changed }
        if target.paused == pause {
            let row = control.snapshot().first { $0.id == target.id }
            return DownloadReceipt(index: target.index, paused: pause, changed: false,
                                   stateText: row?.stateText ?? "状态未知")
        }
        if pause { await control.pause(id: target.id) } else { await control.resume(id: target.id) }
        try Task.checkCancellation()
        guard let row = control.snapshot().first(where: { $0.id == target.id }) else { throw Issue.unconfirmed }
        guard row.isPaused == pause else { throw Issue.unconfirmed }
        // "Resume" must not be reported when the task actually finished instead of continuing.
        if pause == false, row.isFinished { throw Issue.unconfirmed }
        return DownloadReceipt(index: target.index, paused: pause, changed: true, stateText: row.stateText)
    }

    // MARK: - 1.5.0 全授权：导航 / 网页 / 声音 / 记忆 / 输入 / 截屏 / shell

    public func setAudioControls(step: @escaping @MainActor (Bool) async -> Int?,
                                 setMuted: @escaping @MainActor (Bool) async -> Bool?) {
        audioStep = step; audioSetMuted = setMuted
    }
    public func setMemoryDirectory(_ url: URL) { memoryDirectory = url }

    // MARK: - 1.5.0.20 媒体地图（NAS + 已授权本地目录）只读查询与本地优先播放

    private var mediaMapStore = MediaMapStore()
    public func setMediaMapStore(_ store: MediaMapStore) { mediaMapStore = store }

    /// `get_media_map`：地图状态/生成时间/总数/视频数/截断/视频文件名摘要+如何搜索（文本有上限）。
    public func mediaMapSummary() -> String {
        MediaMapSummary.text(map: mediaMapStore.load())
    }

    /// `search_media`：规范化后按文件名/目录/模糊相似度评分，返回 top ≤5 与高/中/低置信度；
    /// 无高置信度时明确提示走 browser_search。只读，不抛错。
    public func searchMedia(_ query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let map = mediaMapStore.load() else {
            return MediaMapSearch.report(query: trimmed, map: nil, hits: [])
        }
        let hits = MediaMapSearch.search(trimmed, in: map.entries)
        return MediaMapSearch.report(query: trimmed, map: map, hits: hits)
    }

    /// `search_nas_files`：只搜地图里的 NAS 文件名；多候选词分别打分后合并去重。只读，不抛错。
    public func searchNASFiles(queries: [String], kind: String, limit: Int) -> String {
        let map = mediaMapStore.load()
        let kindFilter = kind == "any" ? nil : MediaMap.Kind(rawValue: kind)
        let hits = map.map { MediaMapSearch.searchNAS(queries: queries, in: $0.entries, kind: kindFilter, limit: limit) } ?? []
        return MediaMapSearch.nasReport(queries: queries, kind: kind, map: map, hits: hits)
    }

    /// `play_media`：只播放地图里已有、且仍授权/仍连接的文件；NAS 与本地按 source 分派到
    /// ShellPageSession 的真实文件页播放链，最后独立回读 presented 与播放器阶段。
    public func playMedia(id: String) async throws -> String {
        try Task.checkCancellation()
        guard let map = mediaMapStore.load() else { throw MediaPlaybackError.mapMissing }
        guard let entry = map.entries.first(where: { $0.id == id }) else {
            throw MediaPlaybackError.entryNotFound(id)
        }
        guard entry.kind == .video || entry.kind == .audio else {
            throw MediaPlaybackError.unplayable(entry.name)
        }
        guard let session else { throw MediaPlaybackError.notConnected("会话尚未就绪") }
        let result: String
        switch entry.source {
        case .nas: result = try await session.playNASMedia(entry)
        case .local: result = try await session.playLocalMedia(entry)
        }
        guard session.files?.slice.presented?.id == entry.path,
              session.files?.slice.playback.phase == .playing || session.files?.slice.playback.phase == .paused else {
            throw MediaPlaybackError.unconfirmed("回读时播放器已不在该文件上")
        }
        return result
    }

    public func goHome() async throws -> String {
        guard let session, let workspace = session.workspace else { throw Issue.unavailable }
        let receipt = await workspace.enterHomeFromManagement()
        guard receipt.requestAccepted else { throw Issue.changed }
        return receipt.routePublished ? "已请求返回首页（路由已发布）。" : "已请求返回首页，但首页尚未发布。"
    }

    public func openURL(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil, url.user == nil, url.password == nil
        else { throw Issue.changed }
        guard let session else { throw Issue.unavailable }
        // 浏览器已打开时直接在当前 WKWebView 导航。先回家再重建会和异步拆旧引擎打架，屏幕偶发灰白。
        if let browser = session.browser {
            browser.openLink(url)
            let loaded = await waitForBrowserLoad(expecting: url)
            return loaded
                ? "已在内置浏览器打开 \(url.absoluteString)，网页加载完成。"
                : "已在内置浏览器打开 \(url.absoluteString)，网页仍在加载（请用 get_browser_state 确认加载中=否）。"
        }
        if !session.showingHome { _ = await session.workspace?.enterHomeFromManagement() }
        if let cleanup = session.latestCleanup { await cleanup.completion() }
        guard session.showingHome, session.homeNotice == nil, session.router.overlay == nil else { throw Issue.changed }
        session.openBrowser(url)
        guard session.browser != nil else { throw Issue.unconfirmed }
        // 1.5.0.18：等这次导航落定再返回（最多 6 秒）。1.5.0.17 实测 7 次 open_url 里 6 次
        // 在 browser.load.finished 之前就 screenshot，抓到的是加载中的灰白帧。
        let loaded = await waitForBrowserLoad(expecting: url)
        return loaded
            ? "已在内置浏览器打开 \(url.absoluteString)，网页加载完成。"
            : "已在内置浏览器打开 \(url.absoluteString)，网页仍在加载（请用 get_browser_state 确认加载中=否）。"
    }

    /// 等目标导航真正开始并落定，再留一帧给 WKWebView 画出内容。
    /// 打开瞬间 `isLoading` 仍可能是 false，不能据此当成已经画完。
    private func waitForBrowserLoad(timeout: Duration = .seconds(6), expecting url: URL? = nil) async -> Bool {
        guard let page = session?.browser else { return false }
        let deadline = ContinuousClock.now + timeout
        let started = ContinuousClock.now
        var sawLoading = false
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return false }
            if let state = page.pageState() {
                if state.isLoading { sawLoading = true }
                let urlReady = url.map { Self.browserURLMatches(state.url, expecting: $0) } ?? true
                let waitedEnough = started.duration(to: ContinuousClock.now) >= .milliseconds(200)
                if !state.isLoading && urlReady && (sawLoading || waitedEnough) {
                    try? await Task.sleep(for: .milliseconds(250))
                    return !Task.isCancelled
                }
            }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return false
    }

    /// 允许站点在落地 URL 上追加追踪参数；B 站搜索必须仍带着原来的 keyword。
    static func browserURLMatches(_ current: String?, expecting target: URL) -> Bool {
        guard let current, let got = URL(string: current),
              let gotHost = got.host?.lowercased(), let wantHost = target.host?.lowercased(),
              gotHost == wantHost else { return false }
        let gotPath = got.path.isEmpty ? "/" : got.path
        let wantPath = target.path.isEmpty ? "/" : target.path
        guard gotPath == wantPath || gotPath == wantPath + "/" || wantPath == gotPath + "/" else { return false }
        let wantItems = URLComponents(url: target, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let keyword = wantItems.first(where: { $0.name == "keyword" })?.value, !keyword.isEmpty else { return true }
        let gotItems = URLComponents(url: got, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return gotItems.contains { $0.name == "keyword" && $0.value == keyword }
    }

    /// 1.5.0.31：B 站视频页判定（普通视频 / 番剧播放）。只用于 `get_browser_state` 的完成度
    /// 提示，不参与任何权限、导航或放行判断。
    public static func isBilibiliVideoPage(_ raw: String?) -> Bool {
        guard let raw, let url = URL(string: raw), let host = url.host?.lowercased(),
              host == "bilibili.com" || host.hasSuffix(".bilibili.com") else { return false }
        let path = url.path
        return path.hasPrefix("/video/") || path.hasPrefix("/bangumi/play/")
            || path.hasPrefix("/medialist/play/") || path.hasPrefix("/cheese/play/")
    }

    /// 1.5.0.31：B 站搜索结果页判定（只用于完成度提示）。
    public static func isBilibiliSearchPage(_ raw: String?) -> Bool {
        guard let raw, let url = URL(string: raw), let host = url.host?.lowercased(),
              host == "bilibili.com" || host.hasSuffix(".bilibili.com") else { return false }
        return host == "search.bilibili.com" || url.path.hasPrefix("/search")
    }

    public func browserAction(_ action: String) async throws -> String {
        guard let browser = session?.browser else { throw Issue.unavailable }
        switch action {
        case "back": await browser.command(.back)
        case "forward": await browser.command(.forward)
        case "reload": await browser.command(.reload)
        case "close": await browser.command(.closePage)
        case "fullscreen":
            // Phone AI messages do not pass through the remote gesture router, which normally
            // activates the cinema window. A fullscreen request is an explicit user action, so
            // bring the window forward too; takeBilibiliFullscreen() otherwise declines while
            // another app is frontmost.
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
                try? await Task.sleep(for: .milliseconds(120))
            }
            let wasFullscreen = session?.browserVideoFullscreen ?? false
            await browser.toggleFullscreen()
            var nowFullscreen = session?.browserVideoFullscreen ?? false
            if nowFullscreen == wasFullscreen {
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(50))
                    nowFullscreen = session?.browserVideoFullscreen ?? false
                    if nowFullscreen != wasFullscreen { break }
                }
            }
            if nowFullscreen != wasFullscreen {
                return nowFullscreen ? "已进入网页视频全屏。" : "已退出网页视频全屏。"
            }
            return "网页视频全屏状态没有改变（视频全屏：\(wasFullscreen ? "是" : "否")）。请先用 get_browser_state / screenshot 确认当前在视频页（如果还在搜索页，先点开一个视频）；再重试 browser_control fullscreen。不要用 run_command、osascript 或 System Events 查窗口（会报 -1728），也不要用它们启动/激活 MacTheater。"
        default: throw Issue.changed
        }
        return "已执行浏览器操作：\(action)。"
    }

    /// 1.5.0.18：`browser_search` 的关键词 → B 站搜索 URL（百分号编码）。只允许 B 站搜索：
    /// 模型不需要自己拼 URL，也不能改用 Bing（WKWebView 下 Bing 报 JS 错误/灰白）。
    public static func bilibiliSearchURL(_ query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 300 else { return nil }
        var components = URLComponents(string: "https://search.bilibili.com/all")
        components?.queryItems = [URLQueryItem(name: "keyword", value: trimmed)]
        return components?.url
    }

    public func browserSearch(_ query: String) async throws -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = Self.bilibiliSearchURL(trimmed) else { throw Issue.changed }
        _ = try await openURL(url.absoluteString)
        let loaded = session?.browser?.pageState()?.isLoading == false
        let stateNote = loaded ? "网页加载完成。" : "网页仍在加载，请先用 get_browser_state 确认「加载中：否」。"
        return "已在 B 站搜索「\(trimmed)」：\(url.absoluteString)。\(stateNote)接着 screenshot 看结果。若用户只是要搜索结果：汇报即可（不必进视频页）；若用户要播放/看/找视频：点开最匹配的视频页并播放，再 browser_control {\"action\":\"fullscreen\"} 并用 get_browser_state 回读「视频全屏：是」——只停在搜索页不算完成。"
    }

    /// 1.5.0.18：`get_browser_state`。只返回白名单页面元数据（不含页面正文）。
    public func browserState() -> String {
        guard let session, let browser = session.browser else {
            return "当前没有打开内置浏览器页面。"
        }
        guard let state = browser.pageState() else { return "内置浏览器已打开，但页面状态暂不可用。" }
        let url: String
        if let raw = state.url, !raw.isEmpty { url = raw } else { url = "（浏览器起始页）" }
        let title = String(state.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        let videoPage = Self.isBilibiliVideoPage(state.url)
        let searchPage = Self.isBilibiliSearchPage(state.url)
        let fullscreen = session.browserVideoFullscreen
        var lines = [
            "浏览器页面：已打开",
            "网址：\(url)",
            "标题：\(title.isEmpty ? "未知" : title)",
            "加载中：\(state.isLoading ? "是" : "否")",
            "可后退：\(state.canGoBack ? "是" : "否")",
            "视频页：\(videoPage ? "是" : "否")",
            "视频全屏：\(fullscreen ? "是" : "否")",
        ]
        if !state.isLoading {
            if fullscreen {
                lines.append(videoPage
                    ? "B 站视频任务：已完成（视频页 + 视频全屏）。"
                    : "视频全屏：已进入（当前不是 B 站视频页，请确认页面是否符合用户目标）。")
            } else if videoPage {
                lines.append("B 站视频任务：未完成（当前在视频页，但尚未进入视频全屏）。请先确保视频正在播放，再 browser_control {\"action\":\"fullscreen\"} 并回读「视频全屏：是」；未全屏不算完成。")
            } else if searchPage {
                lines.append("提示：当前只是 B 站搜索/结果页，不是视频页。若用户只是要搜索结果，可直接汇报；若用户要播放/看/找视频：screenshot → 点开最匹配视频的封面或标题 → 等加载 → 播放 → browser_control {\"action\":\"fullscreen\"} → 回读「视频全屏：是」；只停在搜索结果不算完成。")
            } else {
                lines.append("提示：当前不是 B 站视频页。若用户要播放/看/找视频，请进入目标视频页并播放、进入视频全屏；普通搜索/浏览则以用户目标为准。")
            }
        }
        return lines.joined(separator: "\n")
    }

    public func audioAction(_ action: String) async throws -> String {
        switch action {
        case "up", "down":
            guard let step = audioStep, let reading = await step(action == "up") else { throw Issue.unavailable }
            return "音量已\(action == "up" ? "调大" : "调小")：\(reading)%"
        case "mute", "unmute":
            guard let set = audioSetMuted, await set(action == "mute") != nil else { throw Issue.unavailable }
            return action == "mute" ? "已静音。" : "已取消静音。"
        default: throw Issue.changed
        }
    }

    // MARK: memory notes (local JSON; no path input)

    private func memoryFile() throws -> URL {
        guard let memoryDirectory else { throw Issue.unavailable }
        try FileManager.default.createDirectory(at: memoryDirectory, withIntermediateDirectories: true)
        return memoryDirectory.appendingPathComponent("notes.json")
    }
    private func memoryLoad() throws -> [String: String] {
        let url = try memoryFile()
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        guard data.count <= 4 * 1024 * 1024, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw Issue.unavailable
        }
        return obj
    }
    private func memorySave(_ notes: [String: String]) throws {
        let url = try memoryFile()
        let data = try JSONSerialization.data(withJSONObject: notes, options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
    }
    public func memoryAction(_ action: String, key: String, text: String) throws -> String {
        switch action {
        case "list":
            let notes = try memoryLoad()
            if notes.isEmpty { return "还没有本地记忆便条。" }
            let rows = notes.keys.sorted().map { "\($0)（\(notes[$0]!.utf8.count) 字节）" }
            return "本地记忆便条 \(notes.count) 条：\n" + rows.joined(separator: "\n")
        case "read":
            guard let value = try memoryLoad()[key] else { return "没有名为「\(key)」的记忆便条。" }
            return value
        case "write":
            var notes = try memoryLoad()
            guard notes.count < 200 || notes[key] != nil else { throw Issue.outOfRange }
            notes[key] = text
            try memorySave(notes)
            return "已保存记忆便条「\(key)」（\(text.utf8.count) 字节）。"
        case "delete":
            var notes = try memoryLoad()
            guard notes.removeValue(forKey: key) != nil else { return "没有名为「\(key)」的记忆便条。" }
            try memorySave(notes)
            return "已删除记忆便条「\(key)」。"
        default: throw Issue.changed
        }
    }

    // MARK: web fetch

    public func webFetch(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil else { throw Issue.changed }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Mozilla/5.0 (Macintosh; MacTheater AI)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw Issue.unavailable }
        guard data.count <= 2 * 1024 * 1024 else { throw Issue.outOfRange }
        let raw = String(decoding: data, as: UTF8.self)
        let title = Self.htmlTitle(raw)
        let text = Self.htmlText(raw)
        let prefix = title.isEmpty ? "" : "标题：\(title)\n"
        return (prefix + text).prefix(16_000).description
    }
    nonisolated private static func htmlTitle(_ raw: String) -> String {
        guard let r = raw.range(of: #"(?is)<title[^>]*>(.*?)</title>"#, options: .regularExpression) else { return "" }
        return htmlUnescape(String(raw[r]).replacingOccurrences(of: #"(?is)<[^>]+>"#, with: "", options: .regularExpression))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    nonisolated private static func htmlText(_ raw: String) -> String {
        var s = raw
        for pattern in [#"(?is)<script[^>]*>.*?</script>"#, #"(?is)<style[^>]*>.*?</style>"#,
                        #"(?is)<noscript[^>]*>.*?</noscript>"#] {
            s = s.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: #"(?i)<(br|/p|/div|/li|/h[1-6])[^>]*>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        s = htmlUnescape(s)
        s = s.replacingOccurrences(of: #"[ \t\r\f\v]+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\n\s*\n+"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    nonisolated private static func htmlUnescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
    }

    // MARK: shell command

    /// 1.5.0.31：AI 不能用 shell 启动/控制 MacTheater 自身。旧版本共用 bundle id，应用名
    /// “MacTheater”的 LaunchServices 解析可能命中旧快照；`osascript` 激活/退出或
    /// `open -a/-b` 曾把 1.0.20（1005.7）拉起来。命中时直接拒绝，正常命令不受影响。
    public static func selfControlRefusal(for command: String) -> String? {
        let lower = command.lowercased()
        guard lower.contains("mactheater") || lower.contains("com.mactheater") else { return nil }
        return "不能用 shell/osascript/open 启动、激活、退出或查询 MacTheater 自身（可能被 LaunchServices 解析到旧版本，也会干扰当前窗口）。请改用内置工具：get_app_state、get_browser_state、browser_control（fullscreen 会先激活窗口）、screenshot；全屏失败时按工具提示确认当前在视频页后重试。"
    }

    public func runCommand(_ command: String) async throws -> String {
        if let refusal = Self.selfControlRefusal(for: command) { return "未执行：\(refusal)" }
        let result = await runShellCommand(command)
        var out = "退出码：\(result.code)" + (result.timedOut ? "（超时，已终止）" : "")
        out += "\n标准输出：\n" + (result.stdout.isEmpty ? "（空）" : result.stdout)
        if !result.stderr.isEmpty { out += "\n标准错误：\n" + result.stderr }
        return out
    }

    // MARK: mouse / keyboard

    public func mouseAction(_ action: String, x: Double, y: Double, count: Int, dy: Double) async throws -> String {
        guard let window, let content = window.contentView else { throw Issue.unavailable }
        switch action {
        case "move":
            try postMouseMove(x: x, y: y, window: window, content: content)
            return "光标已移到 (\(String(format: "%.3f", x)), \(String(format: "%.3f", y)))。"
        case "click":
            guard let session else { throw Issue.unavailable }
            for i in 0..<count {
                if i > 0 { try await Task.sleep(for: .milliseconds(120)) }
                await RemoteGestureRouter.send(.tap(x: x, y: y), to: window, session: session)
            }
            return "已点击 (\(String(format: "%.3f", x)), \(String(format: "%.3f", y)))\(count > 1 ? " ×\(count)" : "")。"
        case "scroll":
            RemoteScroll.send(fingerDY: dy, in: window)
            return "已滚动 dy=\(dy)。"
        default: throw Issue.changed
        }
    }

    private func postMouseMove(x: Double, y: Double, window: NSWindow, content: NSView) throws {
        guard let logical = RemoteGesture.point(x: x, y: y, in: content.bounds) else { throw Issue.changed }
        let wp = content.convert(logical, to: nil)
        guard let ev = NSEvent.mouseEvent(with: .mouseMoved, location: wp, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 0, pressure: 0) else { throw Issue.unavailable }
        NSApp.postEvent(ev, atStart: false)
    }

    public func keyboardAction(_ action: String, text: String, key: String) async throws -> String {
        guard let window else { throw Issue.unavailable }
        if action == "type" {
            if let view = window.firstResponder as? NSTextView {
                view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                return "已输入文字（\(text.count) 字）。"
            }
            if let browser = session?.browser, await browser.insertRemoteText(text, 0, false) {
                return "已向网页输入文字（\(text.count) 字）。"
            }
            throw Issue.changed
        }
        guard action == "press" else { throw Issue.changed }
        if key == "enter" {
            if let browser = session?.browser {
                guard await browser.insertRemoteText("", 0, true) else { throw Issue.changed }
                return "已按下回车。"
            }
            postKey(36, characters: "\r", window: window); return "已按下回车。"
        }
        guard let (code, chars) = Self.pressKeys[key] else { throw Issue.changed }
        // 1.5.0.16：浏览器内 AI/合成按键必须送到网页。绝不能 post 进 KeyboardInputSource：
        // keyCode 53 会被映射成外壳 `.back`，无历史时 goBack 发布 `.exitRequested` →
        // BrowserView.onExit → leaveBrowser 回主界面（1.5.0.15 实测三次崩溃的根因）。
        // 失败时明确报不可用，也不回退 postKey，避免再走回外壳导航/退出语义。
        if let browser = session?.browser {
            guard await browser.pressWebKey(code, chars) else { throw Issue.unavailable }
            return "已按键：\(key)。"
        }
        postKey(code, characters: chars, window: window)
        return "已按键：\(key)。"
    }

    /// AI `keyboard` 工具 press 的键位。方向键/翻页键带 AppKit 功能键字符：既是
    /// `KeyboardInputSource` 判定箭头的依据，也让 WKWebView 生成正确的 DOM `key`。
    private static let pressKeys: [String: (code: UInt16, characters: String)] = [
        "escape": (53, "\u{1b}"), "tab": (48, "\t"), "space": (49, " "),
        "delete": (117, "\u{F728}"), "backspace": (51, "\u{7f}"),
        "up": (126, "\u{F700}"), "down": (125, "\u{F701}"),
        "left": (123, "\u{F702}"), "right": (124, "\u{F703}"),
        "home": (115, "\u{F729}"), "end": (119, "\u{F72B}"),
        "pageup": (116, "\u{F72C}"), "pagedown": (121, "\u{F72D}"),
    ]

    private func postKey(_ code: UInt16, characters: String, window: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let ev = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil,
                                            characters: characters, charactersIgnoringModifiers: characters,
                                            isARepeat: false, keyCode: code) else { continue }
            NSApp.postEvent(ev, atStart: false)
        }
    }

    // MARK: screenshot (ScreenCaptureKit)

    public func screenshotJPEG() async throws -> Data {
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw Issue.unavailable }
        // 1.5.0.31：不能拿 NSScreen.frame 和 SCDisplay.frame 直接比较（两套坐标空间不同，
        // 外接屏上永远不等），否则会 fallback 到内置屏，AI 看到的是另一块屏、无法点中视频。
        // 1.5.0.33：window.screen 偶尔为 nil；此时先用窗口 frame 中心点找所在 NSScreen，再退
        // NSScreen.main；仍拿不到 displayID 就明确失败，不再静默抓 displays.first（内置屏）。
        guard let window else {
            MTLog.warn("ai.screenshot.unavailable", ["reason": "no-window"])
            throw Issue.unavailable
        }
        var screen = window.screen
        if screen == nil {
            let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
            let id = ScreenCaptureDisplayPicker.displayID(
                containing: center, in: ScreenCaptureDisplayPicker.boxes())
            screen = NSScreen.screens.first(where: { ScreenCaptureDisplayPicker.displayID(of: $0) == id })
                ?? NSScreen.main
        }
        guard let screenID = ScreenCaptureDisplayPicker.displayID(of: screen) else {
            MTLog.warn("ai.screenshot.display.unresolved", ["reason": "no-screen-id"])
            throw Issue.unavailable
        }
        let chosenID = ScreenCaptureDisplayPicker.choose(ids: content.displays.map(\.displayID), screenID: screenID)
        guard let display = content.displays.first(where: { $0.displayID == chosenID }) ?? content.displays.first
        else { throw Issue.unavailable }
        MTLog.info("ai.screenshot.display", [
            "windowScreen": String(screenID),
            "captured": "\(display.displayID)",
            "size": "\(display.width)x\(display.height)",
        ])
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = min(display.width, 3840)
        config.height = min(display.height, 2160)
        config.showsCursor = true
        let image: CGImage
        do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) }
        catch { throw Issue.unavailable }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else { throw Issue.unavailable }
        return data
    }
}

private struct ShellCommandResult: Sendable { let code: Int32; let stdout: String; let stderr: String; let timedOut: Bool }

private func runShellCommand(_ command: String) async -> ShellCommandResult {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-lc", command]
            let dir = FileManager.default.temporaryDirectory
            let outURL = dir.appendingPathComponent("mt-ai-out-\(UUID().uuidString)")
            let errURL = dir.appendingPathComponent("mt-ai-err-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: outURL.path, contents: nil)
            FileManager.default.createFile(atPath: errURL.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: outURL); try? FileManager.default.removeItem(at: errURL) }
            guard let outHandle = try? FileHandle(forWritingTo: outURL), let errHandle = try? FileHandle(forWritingTo: errURL) else {
                continuation.resume(returning: ShellCommandResult(code: -1, stdout: "", stderr: "无法创建临时输出文件。", timedOut: false)); return
            }
            process.standardOutput = outHandle; process.standardError = errHandle
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch {
                try? outHandle.close(); try? errHandle.close()
                continuation.resume(returning: ShellCommandResult(code: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)); return
            }
            let deadline = Date().addingTimeInterval(20)
            while process.isRunning && Date() < deadline { usleep(50_000) }
            var timedOut = false
            if process.isRunning {
                timedOut = true; process.terminate(); usleep(250_000)
                if process.isRunning { kill(process.processIdentifier, SIGKILL); usleep(100_000) }
            }
            process.waitUntilExit()
            try? outHandle.close(); try? errHandle.close()
            let outData = (try? Data(contentsOf: outURL)) ?? Data()
            let errData = (try? Data(contentsOf: errURL)) ?? Data()
            let stdout = String(decoding: outData.prefix(60_000), as: UTF8.self)
            let stderr = String(decoding: errData.prefix(20_000), as: UTF8.self)
            continuation.resume(returning: ShellCommandResult(code: timedOut ? -2 : process.terminationStatus, stdout: stdout, stderr: stderr, timedOut: timedOut))
        }
    }
}

extension CinemaAutomation.Issue: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .changed: "当前状态不允许该操作，或状态已变化"
        case .unavailable: "该功能当前不可用或未接线"
        case .unconfirmed: "操作结果未能确认"
        case .outOfRange: "超出范围或数量上限"
        }
    }
}
