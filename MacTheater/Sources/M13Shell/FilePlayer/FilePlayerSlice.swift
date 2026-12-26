// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FilePlayerSlice.swift · 责任: 仅组合隔离文件页、来源可信状态与播放控制
import Combine
import ContractKit
import Foundation

/// 首片装配点，不由正常 CLI、mock 首页或本地首播路径自动构造。
@MainActor final class FilePlayerSlice: ObservableObject {
    let browser: FileBrowser
    let playback: PlaybackCoordinator
    let nas: NasAvailability
    /// 图片阅读会话；与视频播放互斥，由本片统一持有以便输入分派。
    let imageReader: ImageReaderController
    /// 宿主提供的图片字节读取闭包（参数是 FileMediaEntry.path，即 smb URI）；非主线程执行，避免阻塞 UI。
    private let loadImage: @Sendable (String) async throws -> Data
    @Published private(set) var presented: FileMediaEntry?
    @Published private(set) var isLeaving = false
    @Published private(set) var controlsVisible = true
    private var hideTask: Task<Void, Never>?
    private let subtitles: (any MTSubtitleControlling)?
    @Published private(set) var subtitleNotice: String?
    var canCycleEmbeddedSubtitle: Bool {
        subtitles != nil && presented != nil && !closed && !isLeaving && (playback.phase == .playing || playback.phase == .paused)
    }
    func cycleEmbeddedSubtitle(revealControls: Bool = true) async {
        guard canCycleEmbeddedSubtitle, let subtitles else { return }
        let visit = audioGeneration
        if revealControls { showControls() }
        guard let current = await subtitles.subtitleState() else {
            if visit == audioGeneration { subtitleNotice = "暂时无法读取字幕轨" }; return
        }
        guard visit == audioGeneration, canCycleEmbeddedSubtitle else { return }
        guard !current.tracks.isEmpty else { subtitleNotice = "本片没有可用字幕轨"; return }
        let next = current.selectedID.flatMap { id in current.tracks.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        let target = next < current.tracks.count ? current.tracks[next].id : nil
        let applied = await subtitles.chooseSubtitle(id: target, generation: current.generation)
        guard visit == audioGeneration, canCycleEmbeddedSubtitle else { return }
        if let applied {
            subtitleNotice = applied.tracks.first(where: { $0.id == applied.selectedID })?.label ?? "字幕已关闭"
        } else { subtitleNotice = "未能切换字幕，请重试" }
    }
    let decode: (any MTVideoDecodeControlling)?
    var canChooseDecode: Bool {
        decode != nil && presented != nil && !isLeaving && !closed && (playback.phase == .playing || playback.phase == .paused)
    }
    @Published private(set) var scrubMs: Int64?
    var canScrub: Bool { controls.contains(.seek) && playback.durationMs > 0 }
    func previewSeek(_ position: Int64) {
        guard canScrub else { return }; hideTask?.cancel(); controlsVisible = true
        scrubMs = min(playback.durationMs, max(0, position))
    }
    func finishSeek(commit: Bool) {
        let target = scrubMs; scrubMs = nil
        if commit, let target, canScrub { playback.seek(toMs: target) }; showControls()
    }
    private let audio: (any MTCinemaAudioControlling)?
    @Published private(set) var volumePercent: Int?
    @Published private(set) var conversionNotice: String?
    private var audioGeneration = UUID()

    var canAdjustSoftwareVolume: Bool {
        !closed && !isLeaving && presented != nil && audio != nil && (playback.phase == .playing || playback.phase == .paused)
    }

    func refreshAudioNotice() async {
        let generation = audioGeneration
        guard presented != nil, !isLeaving, playback.phase == .playing || playback.phase == .paused else {
            conversionNotice = nil; return
        }
        let text = await audio?.audioConversionNotice()
        if audioGeneration == generation, !Task.isCancelled { conversionNotice = text }
    }

    func adjustPlaybackVolume(by delta: Double, revealControls: Bool = true) async {
        guard canAdjustSoftwareVolume, let audio, delta.isFinite else { return }
        let visit = audioGeneration
        if revealControls { showControls() }
        let level = await audio.adjustSoftwareVolume(by: delta)
        if visit == audioGeneration, let level, level.isFinite, (0...1).contains(level) {
            volumePercent = Int((level * 100).rounded())
        }
    }
    private var quickMenuVisible = false
    func setQuickMenuVisible(_ visible: Bool) { quickMenuVisible = visible; if visible { scrubMs = nil } }

    func showControls() {
        // Opening/using a quick menu is not a playback-HUD interaction. An existing timer may still expire.
        guard !quickMenuVisible else { return }
        hideTask?.cancel()
        controlsVisible = true
        guard scrubMs == nil, presented != nil, !isLeaving, playback.phase == .playing, playback.notice == nil else { return }
        let deadline = ContinuousClock.now + .milliseconds(2_500)
        hideTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.hideControlsIfPlaying()
        }
    }
    func hideControlsIfPlaying() {
        guard scrubMs == nil, presented != nil, !isLeaving, playback.phase == .playing, playback.notice == nil else { return }
        controlsVisible = false
    }
    @Published private var preferredControl: Control?
    private var exitWork: Task<Void, Never>?
    private var closed = false
    private let fileFocusCue = FileFocusCue()
    private let onFileFocusChange: (() -> Void)?
    /// 本地文件页的宿主授权复核；非 nil 时文件 URL 还须通过它才可开片。
    private let localPermit: (@MainActor (String) -> Bool)?
    /// Watch history: called after a video (not an image) is handed to the player, with the folder stack it was in.
    var onVideoOpened: ((FileMediaEntry, [(id: String, title: String)]) -> Void)?

    enum Control: String, CaseIterable { case pause, resume, seek, exit }

    init(browser: FileBrowser, ports: PlaybackPorts,
         subscribe: @escaping @MainActor () async throws -> AsyncThrowingStream<MTEvent, Error>,
         confirm: @escaping @MainActor () async throws -> Set<String>,
         forward: @escaping @MainActor (MTEvent) async -> Void,
         retryDelay: Duration = .seconds(1), audio: (any MTCinemaAudioControlling)? = nil,
         subtitles: (any MTSubtitleControlling)? = nil, decode: (any MTVideoDecodeControlling)? = nil,
         imageReader: ImageReaderController = ImageReaderController(),
         loadImage: @escaping @Sendable (String) async throws -> Data = { _ in throw ImageReaderError.sourceUnavailable },
         onFileFocusChange: (() -> Void)? = nil,
         localPermit: (@MainActor (String) -> Bool)? = nil) {
        self.onFileFocusChange = onFileFocusChange
        self.localPermit = localPermit
        self.decode = decode
        self.subtitles = subtitles
        self.audio = audio
        self.browser = browser
        self.imageReader = imageReader
        self.loadImage = loadImage
        // 单向弱回调，避免服务、监听任务与页面的生命周期相互持有。
        weak var player: PlaybackCoordinator?
        let nas = NasAvailability(subscribe: subscribe, confirm: confirm,
                                  onLoss: { _ in player?.sourceChanged() }, forward: forward, retryDelay: retryDelay)
        self.nas = nas
        let permitLocal = localPermit
        let playback = PlaybackCoordinator(ports: ports, permits: { entry in
            if let share = entry.share { return !share.isEmpty && nas.canOpen(share: share) }
            // 缺配置名的 NAS 条目不能被误作本地文件放行。
            guard URL(string: entry.uri)?.isFileURL == true else { return false }
            return permitLocal?(entry.uri) ?? true
        })
        self.playback = playback
        player = playback
    }
    private func permitted(_ entry: FileMediaEntry, nas: NasAvailability?) -> Bool {
        if let share = entry.share { return !share.isEmpty && nas?.canOpen(share: share) == true }
        // 缺配置名的 NAS 条目不能被误作本地文件放行。
        guard URL(string: entry.uri)?.isFileURL == true else { return false }
        if let localPermit { return localPermit(entry.uri) }
        return true
    }
    func start() {
        guard !closed else { return }
        nas.start(); browser.startLoadIfNeeded()
    }
    func canChoose(_ row: FileBrowserRow?) -> Bool {
        guard let row, browser.canBrowse, !browser.loading, !browser.loadFailed else { return false }
        if case .media(let entry) = row { return permitted(entry, nas: nas) }
        return true
    }
    /// 当前目录里可交给阅读器的图片条目，保持目录顺序；扩展名判定与解码失败提示都由模块负责。
    private var imageEntries: [FileMediaEntry] {
        browser.rows.compactMap { row -> FileMediaEntry? in
            guard case .media(let entry) = row, ImageReaderFormats.isImageFile(named: entry.title),
                  canChoose(row) else { return nil }
            return entry
        }
    }
    private var isSelectingFiles: Bool {
        !closed && !isLeaving && presented == nil && !imageReader.isOpen && !quickMenuVisible
    }
    private func signalFileFocusChange() {
        if let onFileFocusChange { onFileFocusChange() } else { fileFocusCue.play() }
    }
    /// Consume a directory paging gesture even when the list cannot move. Outside the
    /// chooser, the workspace may retain the trigger's normal mapping (e.g. seeking).
    @discardableResult func page(by direction: Int) -> Bool {
        guard isSelectingFiles, direction != 0 else { return false }
        if let id = focusedFileID {
            // A passive availability change can leave the cursor on an unavailable row.
            browser.focus(rowID: id)
            if browser.page(by: direction, canFocus: { canChoose($0) }) { signalFileFocusChange() }
        }
        return true
    }
    func choose(rowID: String) {
        guard isSelectingFiles,
              let row = browser.rows.first(where: { $0.id == rowID }), canChoose(row) else { return }
        let changed = focusedFileID != rowID
        browser.focus(rowID: rowID)
        choose()
        // Pointer activation of a different row may enter a directory, but never add a
        // navigation sound on top of the newly opened video or image reader.
        if changed, isSelectingFiles { signalFileFocusChange() }
    }
    func choose() {
        guard isSelectingFiles, canChoose(browser.selected), let entry = browser.enter() else { return }
        fileFocusCue.stop()
        // 图片打开模块自带的手柄/键盘阅读会话，不进入播放器；视频仍按原路径播放。
        if ImageReaderFormats.isImageFile(named: entry.title) {
            let entries = imageEntries
            guard let start = entries.firstIndex(where: { $0.id == entry.id }) else { return }
            let items = entries.map { ImageReaderItem(id: $0.id, title: $0.title, subtitle: $0.playbackFileDetails) }
            let load = loadImage
            let source = ImageReaderSource(items: items) { item in try await load(item.id) }
            imageReader.open(source: source, startIndex: start)
            return
        }
        preferredControl = nil; presented = entry
        playback.open(entry)
        onVideoOpened?(entry, browser.path)
        showControls()
    }

    // FileBrowser 持有跨页面记忆；使用当下可选行构造焦点图（隐藏/不可用行不占导航槽）。
    // 图坐标是单列媒体列表的逻辑顺序；真实视口统一由 browser.focus 揭示，不滚动两次。
    private var fileEngine: FocusEngine {
        let rows = browser.rows.filter { canChoose($0) }
        return engine(ids: rows.map(\.id), horizontal: false, preferred: browser.selected?.id)
    }
    private func engine(ids: [String], horizontal: Bool, preferred: String?) -> FocusEngine {
        let scopeID = horizontal ? "file.controls" : "file.rows"
        let nodes = ids.enumerated().map { i, id in
            FocusItem(id: id, scopeID: scopeID, frame: CGRect(x: horizontal ? i : 0, y: horizontal ? 0 : i, width: 1, height: 1))
        }
        let frame = CGRect(x: 0, y: 0, width: horizontal ? max(ids.count, 1) : 1,
                           height: horizontal ? 1 : max(ids.count, 1))
        return FocusEngine(items: nodes, scopes: [.init(id: scopeID, viewport: frame, contentBounds: frame, scrollAxis: nil)], preferredID: preferred)
    }
    var focusedFileID: String? {
        if let row = browser.selected, canChoose(row) { return row.id }
        return browser.rows.first { canChoose($0) }?.id
    }
    var controls: [Control] {
        guard !isLeaving, presented != nil else { return [] }
        switch playback.phase {
        case .playing: return playback.durationMs > 0 ? [.pause, .seek, .exit] : [.pause, .exit]
        case .paused: return playback.durationMs > 0 ? [.resume, .seek, .exit] : [.resume, .exit]
        default: return [.exit]
        }
    }
    private var controlEngine: FocusEngine {
        engine(ids: controls.map(\.rawValue), horizontal: true, preferred: preferredControl?.rawValue)
    }
    var focusedControl: Control? { controlEngine.currentID.flatMap(Control.init(rawValue:)) }

    func activate(_ control: Control) async {
        guard controls.contains(control), !closed else { return }
        showControls()
        switch control {
        case .pause: playback.pause(); preferredControl = .resume
        case .resume: playback.resume(); preferredControl = .pause
        case .seek: previewSeek(playback.positionMs); preferredControl = .seek
        case .exit: await leavePlayer()
        }
    }
    private func seek(by delta: Int64) {
        guard controls.contains(.seek) else { return }
        let (ms, overflow) = playback.positionMs.addingReportingOverflow(delta)
        playback.seek(toMs: overflow ? (delta > 0 ? .max : 0) : max(0, ms))
    }
    private func move(_ direction: FocusDirection) {
        if presented != nil {
            var graph = controlEngine; _ = graph.move(direction)
            preferredControl = graph.currentID.flatMap(Control.init(rawValue:))
        } else if isSelectingFiles, direction == .up || direction == .down {
            var graph = fileEngine
            let previous = graph.currentID
            _ = graph.move(direction)
            if let id = graph.currentID, browser.focus(rowID: id), previous != id { signalFileFocusChange() }
        }
    }
    @discardableResult func handle(_ event: MTInputEvent) async -> Bool {
        guard !closed, !isLeaving else { return true }
        // 阅读器打开时输入全部由模块自己的 GameController valueChangedHandler 消费；
        // 关闭后只对返回类事件做 0.35s 兜底（B 在松开沿关闭，M09 的 .back 在按下沿被吞）。
        if imageReader.isOpen { return true }
        switch event {
        case .back, .key(.escape), .key(.backspace):
            if imageReader.shouldSwallowCloseEcho() { return true }
        default: break
        }
        if let position = scrubMs, canScrub {
            let delta: Int64
            switch event {
            case .move(.left), .key(.left): delta = -10_000
            case .move(.right), .key(.right): delta = 10_000
            case .seek(let amount): delta = amount
            case .confirm, .key(.enter): finishSeek(commit: true); return true
            case .back, .key(.escape), .key(.backspace): finishSeek(commit: false); return true
            default: delta = 0
            }
            if delta != 0 {
                let (target, overflow) = position.addingReportingOverflow(delta)
                previewSeek(overflow ? (delta > 0 ? .max : 0) : target); return true
            }
        } else if scrubMs != nil { scrubMs = nil }
        if presented != nil {
            let hidden = !controlsVisible
            switch event {
            case .menu: showControls(); return true
            case .confirm, .key(.enter), .move, .key(.up), .key(.down), .key(.left), .key(.right):
                showControls()
                if hidden { return true } // 首键只唤出，不触发不可见的控件。
            case .playPause, .seek, .key(.space): showControls()
            default: break
            }
        }
        switch event {
        case .move(.up), .key(.up): move(.up)
        case .move(.down), .key(.down): move(.down)
        case .move(.left), .key(.left): move(.left)
        case .move(.right), .key(.right): move(.right)
        case .confirm, .key(.enter):
            if presented != nil { if let c = focusedControl { await activate(c) } }
            else if browser.loadFailed { browser.retry() }
            else if let id = focusedFileID { browser.focus(rowID: id); choose() }
        case .back, .key(.escape), .key(.backspace):
            if presented != nil { await leavePlayer() }
            else if browser.canGoBack { browser.back() }
            else { return false }
        case .stop: if presented != nil { await leavePlayer() }
        case .subtitle: await cycleEmbeddedSubtitle()
        case .volumeDelta(let delta): await adjustPlaybackVolume(by: delta)
        case .seek(let delta): seek(by: delta)
        case .playPause, .key(.space):
            if controls.contains(.pause) { await activate(.pause) }
            else if controls.contains(.resume) { await activate(.resume) }
        default: break
        }
        return true
    }

    func leavePlayer() async {
        if let exitWork { await exitWork.value; return }
        guard presented != nil else { return }
        isLeaving = true; scrubMs = nil
        subtitleNotice = nil; audioGeneration = UUID(); volumePercent = nil; conversionNotice = nil
        showControls()
        playback.exit()
        let work = Task { @MainActor in
            await playback.drain()
            // 失败提示仍由 playback.notice 公布，在文件页继续展示，不静默覆盖。
            presented = nil; preferredControl = nil; isLeaving = false; exitWork = nil
        }
        exitWork = work; await work.value
    }
    func close() async {
        closed = true; fileFocusCue.stop(); imageReader.close(); browser.cancelLoad()
        await leavePlayer(); await playback.drain(); nas.stop()
    }
}
