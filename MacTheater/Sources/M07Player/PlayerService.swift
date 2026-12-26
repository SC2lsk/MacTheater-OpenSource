// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M07 · 文件: PlayerService.swift · 责任: 本地片源与 libmpv 播放生命周期
#if canImport(CMpv)
import CMpv
import ContractKit
import CoreKit
import Dispatch
import Foundation
import M13Shell

extension PlayerService: MTSubtitleControlling, MTVideoDecodeControlling {}

/// 播放控制与事件在 actor 内；影院渲染由显式配对的 AppKit 表面主线程处理。
public actor PlayerService: MTPlaybackControlling, MTPlaybackObserving, MTCinemaAudioControlling {
    private nonisolated let feed = SnapshotFeed()
    private var session: MpvSession?
    private var generation: UInt64 = 0
    private var itemID = ""
    private var state: MTPlaybackPhase = .idle
    private var position: Int64 = 0
    private var duration: Int64 = 0
    private var buffered: Int64 = 0
    private var paused = false
    private var stalled = false
    private var started = false
    private let audio: (any CinemaMixProviding)?
    private var audioTask: Task<Void, Never>?
    private var activePolicy: CinemaMixPolicy?
    private var volume = 1.0
    private let windowID: Int64?
    private let headless: Bool
    private let cinemaSurface: CinemaVideoSurface?
    private var closing: Task<Void, Never>?
    private var cinemaVideoVerified = false
    private var motionHealthTask: Task<Void,Never>?
    private var refresh: (id: UUID, poll: Task<Void,Never>)?
    private var cadenceStatus = "inactive", cadenceHz: Double?
    private var decodeSwitchPending = false
    /// Stable menu IDs. Profiles differ in vd-lavc-threads, not in a fabricated hwdec driver.
    private static let decodeModes: [(id: String, hw: String, threads: Int)] = [
        ("auto", "auto", 0), ("videotoolbox", "videotoolbox", 0), ("videotoolbox-copy", "videotoolbox-copy", 0),
        ("no", "no", 0), ("software-1", "no", 1), ("software-2", "no", 2), ("software-4", "no", 4)
    ]
    private let resolver: DirectNasSourceResolver
    private var nasOpenStarted: Date?
    private var mountName: String?
    private var pendingInvalidations: Set<String> = []
    private var authorizationWatch: Task<Void, Never>?
    private var interrupted = false

    /// 创建尚未打开媒体的播放器。
    /// - Parameters:
    ///   - windowID: 宿主持有的 `NSView` 地址；nil 由 mpv 开独立窗口。
    ///   - nasClient: M05 回环客户端，不跟随重定向；默认使用正式端口。
    /// - Note: 宿主若传视图，须保留至 `stop()` 返回；不抛错。
    public init(windowID: Int64? = nil, nasClient: MTServiceClient = .init(endpoint: .nas, maxRetries: 0)) {
        self.windowID = windowID
        self.headless = false
        self.audio = nil
        self.cinemaSurface = nil
        self.resolver = DirectNasSourceResolver(client: nasClient)
    }

    /// 影院专用配对。表面独占，须先挂窗并布局，再打开；退页前须等待 detach 或 stopAndCapture。
    @MainActor public init(cinemaSurface: CinemaVideoSurface, nasClient: MTServiceClient = .init(endpoint: .nas, maxRetries: 0),
                           audio: (any CinemaMixProviding)? = nil) {
        self.audio = audio
        self.cinemaSurface = cinemaSurface
        self.windowID = nil
        self.headless = false
        self.resolver = DirectNasSourceResolver(client: nasClient)
    }

    // 隔离夹具使用真实解码，但不需要显示器或音箱。
    package init(headless: Bool, nasClient: MTServiceClient = .init(endpoint: .nas, maxRetries: 0),
                 audio: (any CinemaMixProviding)? = nil) {
        self.windowID = nil
        self.headless = headless
        self.audio = audio
        self.cinemaSurface = nil
        self.resolver = DirectNasSourceResolver(client: nasClient)
    }

    /// 返回线程安全的正在播放标志，不抛错。
    public nonisolated var isPlaying: Bool { phase == .playing }
    /// 返回最近一次推送的播放阶段，不抛错。
    public nonisolated var phase: MTPlaybackPhase { feed.snapshot.phase }
    /// 返回最近一次可用的缓冲时长（毫秒），不抛错。
    public nonisolated var bufferAheadMs: Int64 { feed.snapshot.bufferAheadMs }
    /// 返回逐订阅者的最新快照流，立即发送当前值，不抛错。
    public nonisolated func updates() -> AsyncStream<MTPlaybackSnapshot> { feed.updates() }

    /// 停止旧片并提交本地文件或本次经 M05 解析的 NAS 文件。
    /// - Parameters:
    ///   - item: 已知媒体条目，使用稳定 ID 和规范媒体 URI。
    ///   - startAtMs: 开始位置，毫秒；负值归零。
    /// - Throws: 来源或引擎初始化的 `MTError`，或请求被取消；异步解码错误由快照推送。
    public func open(item: MTMediaItem, startAtMs: Int64) async throws {
        reset()
        itemID = item.id
        let token = generation
        state = .loading
        publish()
        do {
            if let closing { await closing.value }
            try validateOpen(token)
            let nasSource: (NasMediaURI, String)?
            if item.provider == .nas {
                guard let identity = NasMediaURI(item.uri) else { throw DirectNasSourceResolver.invalidSource }
                // SSE 日期只保留毫秒；避免漏掉同一毫秒内到达的失效通知。
                nasOpenStarted = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 * 1000) / 1000)
                let name = try await resolver.mountName(for: identity)
                try validateOpen(token)
                if pendingInvalidations.contains(name) { throw Self.nasDisconnected }
                mountName = name
                pendingInvalidations.removeAll()
                nasSource = (identity, name)
            } else {
                nasSource = nil
            }
            try validateOpen(token)
            let next = try MpvSession(windowID: windowID, headless: headless, surface: cinemaSurface) { [weak self] in
                Task { await self?.drain(generation: token) }
            }
            session = next
            if let cinemaSurface {
                let handle = next.renderHandle
                let onError: @Sendable (Int32) -> Void = { [weak self] result in
                    Task { await self?.renderFailed(result, generation: token) }
                }
                let binding = Task { @MainActor in
                    try Task.checkCancellation()
                    try cinemaSurface.bind(handle, onError: onError)
                }
                next.pendingBind = binding
                try await binding.value
                try validateOpen(token)
                guard session === next else {
                    if let failure = feed.snapshot.error { throw failure }
                    throw CancellationError()
                }
                next.pendingBind = nil
            }
            if let audio {
                let policies = try await audio.policies()
                var initial = policies.makeAsyncIterator()
                let policy = await initial.next()
                try validateOpen(token)
                guard let policy, session === next, applyMix(policy, to: next) else { throw Self.mixError }
                audioTask = Task { [weak self] in
                    for await update in policies {
                        guard !Task.isCancelled else { return }
                        await self?.refreshMix(update, token: token)
                    }
                }
            } else { next.set("volume", String(volume * 100)) }
            let source: String
            if let (identity, name) = nasSource {
                let file = try await resolver.file(for: item.uri, identity: identity, mountName: name)
                try validateOpen(token)
                guard session === next else { throw CancellationError() }
                next.sourceFile = file
                source = "fd://\(file.descriptor)" // fd:// borrows; fdclose:// would double-close.
                // SSE stops the normal UI immediately; also fail closed for other
                // hosts and lost events. Never silently resume across a new grant.
                authorizationWatch = Task { [weak self] in
                    do {
                        while !Task.isCancelled {
                            try await Task.sleep(for: .seconds(1)); try await file.validate()
                        }
                    } catch {
                        if !Task.isCancelled { await self?.authorizationLost(token) }
                    }
                }
            } else { source = try Self.localFile(item.uri).path }
            let args = ["loadfile", source, "replace", "-1", "start=\(Double(max(0, startAtMs)) / 1000)"]
            guard next.command(args, replyID: 1) else {
                throw MTError(code: .internalError, message: Strings.playbackFailed)
            }
        } catch {
            guard token == generation else { throw CancellationError() }
            if interrupted || error is CancellationError || Task.isCancelled {
                if interrupted { throw Self.nasDisconnected }
                _ = await stopAndCapture()
                throw CancellationError()
            }
            let failure = error as? MTError ?? MTError(code: .internalError, message: Strings.playbackFailed)
            retireSession()
            clearNas()
            fail(failure)
            if let closing { await closing.value }
            guard token == generation else { throw CancellationError() }
            throw failure
        }
    }

    private func authorizationLost(_ token: UInt64) {
        guard token == generation, !interrupted, session != nil else { return }
        position = session?.milliseconds("time-pos") ?? position
        interrupted = true; retireSession(); fail(Self.nasDisconnected)
    }

    private static var nasDisconnected: MTError {
        MTError(code: .nasNotMounted, message: Strings.nasDisconnected)
    }

    private func validateOpen(_ token: UInt64) throws {
        guard token == generation else { throw CancellationError() }
        if interrupted { throw Self.nasDisconnected }
        try Task.checkCancellation()
    }

    /// 宿主按到达顺序转发 M05 `nas.mount`，仅当前共享断开/重连中导致停止。
    /// - Parameter event: M05 的回环 SSE 帧，不接收外部事件源。
    /// - Note: 连通事件不自动播放；下一次 `open` 重新 stat。无返回值，不抛错。
    public func receiveNasEvent(_ event: MTEvent) async {
        guard let began = nasOpenStarted, event.ts >= began,
              event.topic == MTEventTopic.nasMount, case let .object(fields) = event.payload,
              case let .string(name)? = fields["name"],
              case let .string(status)? = fields["state"],
              status == "disconnected" || status == "reconnecting" || status == "degraded",
              state != .ended, state != .failed else { return }
        guard let mountName else {
            pendingInvalidations.insert(name)
            return
        }
        guard mountName == name else { return }
        position = session?.milliseconds("time-pos") ?? position
        retireSession()
        interrupted = true
        fail(Self.nasDisconnected)
        if let closing { await closing.value }
    }

    /// 取消暂停；无会话时为空操作，不抛错。
    public func play() async { session?.set("pause", "no") }
    /// 暂停并推送最新位置；无会话时为空操作，不抛错。
    public func pause() async { _ = pauseAndCapture() }

    /// 原子暂停并读取同一会话的实际位置；尚无有效播放位置时返回 nil，不抛错。
    public func pauseAndCapture() -> MTPlaybackSnapshot? {
        guard state != .ended, state != .failed,
              let session, started, session.set("pause", "yes") else { return nil }
        position = session.milliseconds("time-pos") ?? position
        paused = true
        state = .paused
        publish()
        return feed.snapshot
    }
    /// 绝对定位至毫秒，不抛错；负值归零。
    public func seek(toMs: Int64) async {
        session?.command(["seek", String(Double(max(0, toMs)) / 1000), "absolute+exact"])
    }
    /// 相对定位指定毫秒，不抛错。
    public func seek(byMs delta: Int64) async {
        guard delta != 0 else { return }
        session?.command(["seek", String(Double(delta) / 1000), "relative+exact"])
    }
    /// 设置当前会话的软件音量（0…1），不修改系统音量，不抛错。
    public func setVolume(_ v: Double) async {
        guard v.isFinite else { return }
        let level = min(max(v, 0), 1)
        if let session, !session.set("volume", String(level * 100)) { return }
        volume = level
        if let audio, let id = activePolicy?.deviceID {
            do { try await audio.remember(volume: level, deviceID: id) }
            catch { MTLog.warn("player.volume.save_failed", [:]) }
        }
    }
    /// Read and increment mpv's live software volume in one actor turn, without a UI-side shadow value.
    public func adjustSoftwareVolume(by delta: Double) async -> Double? {
        guard delta.isFinite, let session, started, state != .failed, state != .ended,
              let raw = session.string("volume").flatMap(Double.init), raw.isFinite else { return nil }
        let target = min(1, max(0, raw / 100 + delta))
        guard session.set("volume", String(target * 100)),
              let confirmed = session.string("volume").flatMap(Double.init), confirmed.isFinite else { return nil }
        let result = min(1, max(0, confirmed / 100))
        volume = result
        if let audio, let id = activePolicy?.deviceID {
            do { try await audio.remember(volume: result, deviceID: id) }
            catch { MTLog.warn("player.volume.save_failed", [:]) }
        }
        return result
    }

    /// Report both requested options and the decoder actually producing video. Audio-only files have no menu.
    public func videoDecodeState() -> MTVideoDecodeState? {
        guard started, [.playing, .paused, .buffering].contains(state), let session,
              let codec = session.string("current-tracks/video/codec"), let requested = session.string("vd"),
              let hardware = session.string("hwdec"), let threads = session.string("vd-lavc-threads").flatMap(Int.init),
              let mode = Self.decodeModes.first(where: { $0.hw == hardware && $0.threads == threads }) else { return nil }
        let drivers = session.decoderDrivers(for: codec)
        guard !drivers.isEmpty else { return nil }
        return .init(generation: generation, decoders: ["auto"] + drivers, decoder: requested.isEmpty ? "auto" : requested,
                     hardwareModes: Self.decodeModes.map(\.id), hardware: mode.id,
                     activeDecoder: session.string("current-tracks/video/decoder"), activeHardware: session.string("hwdec-current"),
                     softwareThreadRequest: threads,
                      motionInterpolationEnabled: session.motionRow()?.present == true || session.motionRestoreHW != nil ? true : (CinemaMotion.eligible(session) == nil ? nil : false),
                      motionOutputFPS: session.string("estimated-vf-fps").flatMap(Double.init), playbackSpeed: effectivePlaybackSpeed(session))
    }

    /// Optional per-handle interpolation. Do not change the screen. Verify a
    /// compatible 60-Hz cadence before activation. No loadfile, seek or persistent setting.
    public func chooseMotionInterpolation(enabled: Bool, generation expected: UInt64) async -> MTVideoDecodeState? {
        guard !decodeSwitchPending, expected == generation, let s = session, let before = videoDecodeState(), before.motionInterpolationEnabled != nil else { return nil }
        if !enabled {
            guard s.removeMotion() else { return nil }
            motionHealthTask?.cancel(); motionHealthTask=nil
            beginCadence(token:expected)
            return videoDecodeState()
        }
        guard state == .playing, let (w,h) = CinemaMotion.eligible(s), let row = s.motionRow() else { return nil }
        let graph = CinemaMotion.graph(width:w,height:h)
        if row.present { return row.graph == graph && s.motionGraph == graph ? before : nil }
        guard s.motionRestoreHW == nil else { return nil }
        decodeSwitchPending=true
        defer {
            if expected == generation {
                decodeSwitchPending=false
                if session === s, s.motionGraph == nil, s.motionRestoreHW == nil { beginCadence(token: expected) }
            }
        }
        endCadence()
        guard expected == generation, session === s, state == .playing, s.compatibleClock(),
              let neutral = s.number("speed"), abs(neutral - 1) <= 0.000001 else { return nil }
        if let surface = cinemaSurface {
            let ready = await CinemaRefreshController.motionOutputReady(surface: surface)
            guard ready, !Task.isCancelled, expected == generation, session === s, state == .playing else { return nil }
        }
        // For this CPU-only motion graph, decoded CPU frames avoid a GPU-to-RAM copy on every source frame.
        // Preserve the requested decoder policy and restore it on all exits from this per-movie experiment.
        if s.string("hwdec-current") == "videotoolbox" {
            guard let old=s.string("hwdec"), s.set("hwdec","no") else { return nil }
            s.motionRestoreHW=old
            for _ in 0..<50 {
                guard generation==expected,session===s else {return nil}
                if s.string("hwdec-current")=="no" {break}
                if Task.isCancelled {break};try? await Task.sleep(for:.milliseconds(30))
            }
            guard generation==expected,session===s else{return nil}
            guard !Task.isCancelled,s.string("hwdec-current")=="no" else{_ = s.removeMotion();return nil}
        }
        guard s.motionCommand(add:graph), s.motionRow()?.graph == graph else {_ = s.removeMotion();return nil}
        // Native estimated-vf-fps is a rolling figure; require consecutive measured samples, not the option string.
        var confirmed=0
        for _ in 0..<80 {
            guard expected == generation, session === s else {return nil}
            guard !Task.isCancelled, state == .playing else {break}
            if let fps=s.string("estimated-vf-fps").flatMap(Double.init), (58...62).contains(fps),
               s.string("video-out-params/w") == String(w), s.string("video-out-params/h") == String(h),
               s.motionRow()?.graph == graph {
                confirmed+=1
                if confirmed>=3 {
                    // A 60 fps filter can still drop half its output in the actual renderer. Never report
                    // this as successful merely because lavfi generated a 60 Hz PTS sequence.
                    let first = motionCounters(s)
                    try? await Task.sleep(for:.milliseconds(1500))
                    guard generation==expected, session===s else{return nil}
                    if !Task.isCancelled, state == .playing, let first, let last=motionCounters(s),
                       (1100...2200).contains(last.time-first.time), (0...9).contains(last.drops-first.drops),
                       let fps=s.string("estimated-vf-fps").flatMap(Double.init), (58...62).contains(fps), s.motionRow()?.graph == graph {
                        s.motionGraph=graph
                        watchMotion(generation:expected)
                        return videoDecodeState()
                    };break
                }
            } else {confirmed=0}
            try? await Task.sleep(for:.milliseconds(75))
        }
        if generation==expected,session===s {_ = s.removeMotion()};return nil
    }

    private func motionCounters(_ s:MpvSession) -> (time:Int64,drops:Int)? {
        guard let t=s.milliseconds("time-pos"),let d=s.string("frame-drop-count").flatMap(Int.init) else{return nil};return(t,d)
    }
    private func watchMotion(generation token:UInt64) {
        motionHealthTask?.cancel()
        motionHealthTask=Task { [weak self] in
            var last:(Int64,Int)?, bad=0
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(2))} catch{return}
                guard !Task.isCancelled, let sample=await self?.motionSample(token) else{return}
                // Ignore discontinuities (seek/pause/buffering); two bad steady windows mean fallback.
                if let last, let point=sample.point, (1450...2600).contains(point.time-last.0) {
                    bad = point.drops-last.1 > 15 || !sample.valid ? bad+1 : 0
                }else {bad=0}
                last=sample.point
                if bad>=2 {await self?.undoMotion(token);return}
            }
        }
    }
    private func motionSample(_ token:UInt64) async -> (point:(time:Int64,drops:Int)?,valid:Bool)? {
        guard generation==token, let s=session, let graph=s.motionGraph, state != .ended && state != .failed else{return nil}
        let ready: Bool
        if let surface=cinemaSurface { ready=await CinemaRefreshController.motionOutputReady(surface:surface) } else { ready=true }
        guard generation==token, session===s, s.motionGraph==graph else{return nil}
        return (state == .playing ? motionCounters(s) : nil, ready && s.motionRow()?.graph==graph && (s.string("estimated-vf-fps").flatMap(Double.init).map{(56...64).contains($0)} == true))
    }
    private func undoMotion(_ token:UInt64) {
        guard token == generation, let s=session, s.motionGraph != nil else{return}
        if s.removeMotion() { beginCadence(token:token); MTLog.warn("player.motion.sustained_drops_restored", [:]) }
    }

    /// libmpv reconfigures these options in-place and retains the playback clock, track IDs, pause and render handle.
    /// No loadfile/seek/close, even on rollback. A stale menu can never mutate the next session.
    public func chooseVideoDecode(decoder: String, hardware: String, generation expected: UInt64) async -> MTVideoDecodeState? {
        guard !decodeSwitchPending, expected == generation, let current = session, current.motionGraph == nil, current.motionRestoreHW == nil, let old = videoDecodeState(),
              old.decoders.contains(decoder), let mode = Self.decodeModes.first(where: { $0.id == hardware }) else { return nil }
        if old.decoder == decoder && old.hardware == hardware { return old }
        decodeSwitchPending = true
        defer { if expected == generation { decodeSwitchPending = false } }
        func apply(_ d: String, _ h: String) -> Bool {
            guard let profile = Self.decodeModes.first(where: { $0.id == h }) else { return false }
            let vd = d == "auto" ? "" : d, threads = String(profile.threads)
            return (current.string("vd-lavc-threads") == threads || current.set("vd-lavc-threads", threads)) &&
                   (current.string("hwdec") == profile.hw || current.set("hwdec", profile.hw)) &&
                   (current.string("vd") == vd || current.set("vd", vd))
        }
        if apply(decoder, hardware) {
            for attempt in 0..<50 {
                guard expected == generation, session === current else { return nil }
                if Task.isCancelled { break }
                if let active = current.string("current-tracks/video/decoder"), !active.isEmpty,
                   decoder == "auto" || active == decoder,
                   let hw = current.string("hwdec-current"), !hw.isEmpty, mode.hw == "auto" || hw == mode.hw,
                   let live = videoDecodeState(), live.decoder == decoder, live.hardware == hardware { return live }
                if attempt < 49 { try? await Task.sleep(for: .milliseconds(30)) }
            }
        }
        if expected == generation, session === current { _ = apply(old.decoder, old.hardware) }
        return nil
    }

    /// 按 mpv 音轨 ID 切换，不抛错。
    public func selectAudioTrack(index: Int) async {
        guard index > 0 else { return }
        session?.set("aid", String(index))
    }
    /// Read the current file's actual track list. Never synthesize an ID, language or selected state.
    public func subtitleState() -> MTSubtitleState? {
        guard started, state == .playing || state == .paused || state == .buffering, let session,
              let raw = session.string("track-list/count"), let count = Int(raw), (0...2048).contains(count) else { return nil }
        func text(_ name: String) -> String? {
            guard let s = session.string(name) else { return nil }
            let clean = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(96)).trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : clean
        }
        var tracks = [MTCinemaSubtitleTrack]()
        for i in 0..<count {
            let base = "track-list/\(i)/"
            guard let type = session.string(base + "type") else { return nil }; guard type == "sub" else { continue }
            guard let id = session.string(base + "id").flatMap(Int.init), id > 0,
                  !tracks.contains(where: { $0.id == id }), let source = session.string(base + "external"), ["yes","no"].contains(source) else { return nil }
            tracks.append(.init(id: id, language: text(base + "lang"), title: text(base + "title"), external: source == "yes"))
        }
        let sid = session.string("sid")
        let selected = sid.flatMap(Int.init)
        guard tracks.isEmpty || sid == "no" || selected.map({ id in tracks.contains { $0.id == id } }) == true else { return nil }
        return .init(generation: generation, tracks: tracks.filter { !$0.external } + tracks.filter(\.external), selectedID: selected)
    }
    public func chooseSubtitle(id: Int?, generation expected: UInt64) -> MTSubtitleState? {
        guard expected == generation, let session, let before = subtitleState(),
              id == nil || before.tracks.contains(where: { $0.id == id }),
              session.set("sid", id.map(String.init) ?? "no"), let after = subtitleState(), after.selectedID == id else { return nil }
        return after
    }
    /// Convenience for the original playback protocol; new UI uses the generation-bound method.
    public func selectSubtitle(index: Int?) async { _ = chooseSubtitle(id: index, generation: generation) }
    /// 关闭会话并推送带旧条目标识和最终位置的 idle 快照，不抛错。
    public func stop() async { _ = await stopAndCapture() }

    /// 等待渲染解绑与内核销毁；允许先停存进度再调用，也允许后续在同一表面重开。
    public func detach() async { await stop() }

    /// 原子停止并封存旧条目的位置；重复停止或首帧前取消时返回 nil。不抛错。
    public func stopAndCapture() async -> MTPlaybackSnapshot? {
        guard session != nil || state != .idle else {
            if let closing { await closing.value }
            return nil
        }
        let canSave = started || state == .ended
        position = session?.milliseconds("time-pos") ?? position
        generation &+= 1
        retireSession()
        clearNas()
        state = .idle
        started = false
        buffered = 0
        publish()
        let snapshot = canSave ? feed.snapshot : nil
        if let closing { await closing.value }
        return snapshot
    }

    // 同包验收探针：读取 libmpv 实际选中的输出及流，非配置值。
    package func outputDiagnostics() -> [String: String] {
        let keys = ["current-vo", "current-ao", "hwdec-current", "video-codec", "audio-codec", "pause",
                    "decoder-frame-drop-count", "frame-drop-count", "mistimed-frame-count", "display-fps", "container-fps",
                    "video-params/gamma", "video-params/primaries", "video-params/pixelformat"]
        guard let session else { return [:] }
        var result = Dictionary(uniqueKeysWithValues: keys.compactMap { key in
            session.string(key).map { (key, $0) }
        })
        for key in ["speed", "duration", "time-pos", "avsync", "display-fps-override", "video-speed-correction", "audio-speed-correction", "video-sync-max-video-change", "vsync-ratio", "estimated-display-fps"] {
            if let value = session.number(key) { result[key] = String(value) }
        }
        result["effective-playback-speed"] = effectivePlaybackSpeed(session).map { String($0) }
        result["video-sync"] = session.string("video-sync")
        result["display-sync-active"] = session.string("display-sync-active")
        result["audio-pitch-correction"] = session.string("audio-pitch-correction")
        result["cadence-status"] = cadenceStatus
        result["cadence-confirmed-hz"] = cadenceHz.map { String($0) }
        return result
    }

    static func localFile(_ uri: String) throws -> URL {
        guard let url = URL(string: uri), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
              !url.path.utf8.contains(0) else {
            throw MTError(code: .badRequest, message: Strings.localOnly)
        }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        guard let info = try? canonical.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey]),
              info.isRegularFile == true, info.isReadable == true else {
            throw MTError(code: .notFound, message: Strings.unreadable)
        }
        return canonical
    }

    private func reset() {
        generation &+= 1
        if let session {
            position = session.milliseconds("time-pos") ?? position
            state = .idle
            buffered = 0
            publish()
        }
        retireSession()
        clearNas()
        position = 0; duration = 0; buffered = 0
        paused = false; stalled = false; started = false
    }

    private static var mixError: MTError { MTError(code: .dependencyUnavailable, message: "无法应用播放器音频策略") }

    private func applyMix(_ policy: CinemaMixPolicy, to current: MpvSession) -> Bool {
        let previous = activePolicy
        if previous?.stereo != policy.stereo,
           !current.set("audio-channels", policy.stereo ? "stereo" : "auto") { return false }
        if previous?.delayMs != policy.delayMs,
           !current.set("audio-delay", String(Double(policy.delayMs) / 1000)) { return false }
        if previous == nil || previous?.deviceID != policy.deviceID {
            // Unseen destinations must not suddenly amplify an already quiet session.
            let level = policy.rememberedVolume ?? volume
            guard current.set("volume", String(100 * level)) else { return false }
            volume = level
        }
        activePolicy = policy
        return true
    }

    /// Refresh settings from this device only. Never target an old session after an output switch.
    public func applyCinemaSettings(deviceID: String, volume level: Double?, delayMs: Int?) throws {
        guard let session, let policy = activePolicy, policy.deviceID == deviceID,
              state != .ended, state != .failed else { return } // idle/new route consumes persisted preferences at open.
        if let level {
            guard level.isFinite, (0...1).contains(level), session.set("volume", String(level * 100)),
                  let v = session.string("volume").flatMap(Double.init), abs(v / 100 - level) < 0.001 else { throw Self.mixError }
            volume = level
        }
        if let delayMs {
            let seconds = Double(delayMs) / 1000
            guard (-500...500).contains(delayMs), session.set("audio-delay", String(seconds)),
                  let actual = session.string("audio-delay").flatMap(Double.init), abs(actual - seconds) < 0.001 else { throw Self.mixError }
        }
    }

    private func refreshMix(_ policy: CinemaMixPolicy, token: UInt64) {
        guard token == generation, let session, state != .failed, state != .ended else { return }
        if !applyMix(policy, to: session) { finishFailure(Self.mixError, releaseLegacy: true) }
    }

    /// Current libmpv property readbacks, not a claim about the hardware DAC or audible output.
    public func audioReadback(forDevice uid: String?) -> [String: String] {
        guard let uid, activePolicy?.deviceID == uid else { return [:] }; return audioReadback()
    }

    public func audioReadback() -> [String: String] {
        guard let session, started, state != .failed, state != .ended else { return [:] }
        let names = ["current-ao", "audio-delay", "audio-channels", "volume", "current-tracks/audio/codec",
                     "current-tracks/audio/codec-profile", "audio-out-params/channel-count",
                     "audio-out-params/format", "audio-out-params/samplerate"]
        return Dictionary(uniqueKeysWithValues: names.compactMap { key in session.string(key).map { (key, $0) } })
    }

    /// Decoder source identity plus real PCM AO properties; unknown/SPDIF/null paths produce no badge.
    public func audioConversionNotice() -> String? {
        let out = audioReadback()
        guard out["current-ao"] == "coreaudio", let format = out["audio-out-params/format"],
              ["u8", "s16", "s32", "s64", "float", "double", "u8p", "s16p", "s32p", "s64p", "floatp", "doublep"].contains(format),
              (Int(out["audio-out-params/channel-count"] ?? "") ?? 0) > 0,
              (Int(out["audio-out-params/samplerate"] ?? "") ?? 0) > 0 else { return nil }
        switch (out["current-tracks/audio/codec"]?.lowercased(), out["current-tracks/audio/codec-profile"]?.lowercased()) {
        case ("truehd", _): return "TrueHD → LPCM"
        case ("dts", "dts-hd ma"), ("dts", "dts-hd master audio"), ("dts", "dts-hd ma + dts:x"): return "DTS-HD MA → LPCM"
        default: return nil
        }
    }

    deinit {
        authorizationWatch?.cancel(); audioTask?.cancel(); motionHealthTask?.cancel()
        refresh?.poll.cancel()
    }

    private func beginCadence(token: UInt64) {
        guard generation == token, refresh == nil, !decodeSwitchPending, started, state != .failed, state != .ended,
              let surface = cinemaSurface, let s = session, s.motionGraph == nil, s.motionRestoreHW == nil else { return }
        let id = UUID()
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                let hz = await CinemaRefreshController.currentHz(surface: surface)
                await self?.cadenceTick(token, id: id, hz: hz)
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        refresh = (id, poll)
    }

    private func cadenceTick(_ token: UInt64, id: UUID, hz: Double?) async {
        guard generation == token, refresh?.id == id, let s = session else { return }
        let validVideo = s.string("current-tracks/video/image") == "no" && s.compatibleClock()
        let fixed = validVideo ? hz : nil
        let configured = s.configureFixedPacing(hz: fixed, sourceFPS: s.number("container-fps"))
        cadenceHz = fixed
        if fixed == nil || !configured { cadenceStatus = "audio-clock" }
        else { cadenceStatus = s.string("display-sync-active") == "yes" ? "display-resample" : "waiting-for-display-sync" }
        // Reuse the existing 1 Hz heartbeat, never fetch demux statistics from a draw callback.
        await cinemaSurface?.recordSourceTiming(s.renderHandle, nas:mountName != nil, cache:s.milliseconds("demuxer-cache-duration"), stalled:stalled, outputDrops:s.string("frame-drop-count").flatMap(Int.init), decoderDrops:s.string("decoder-frame-drop-count").flatMap(Int.init), hz:hz)
    }
    private func endCadence() {
        refresh?.poll.cancel(); refresh = nil; cadenceStatus = "inactive"; cadenceHz = nil
        if cinemaSurface != nil { _ = session?.configureFixedPacing(hz: nil, sourceFPS: nil) }
    }
    private func effectivePlaybackSpeed(_ s: MpvSession) -> Double? {
        guard let base = s.number("speed") else { return nil }
        guard s.string("display-sync-active") == "yes" else { return base }
        return s.number("video-speed-correction").map { base * $0 }
    }
    private func retireSession() {
        authorizationWatch?.cancel(); authorizationWatch = nil
        motionHealthTask?.cancel(); motionHealthTask=nil
        audioTask?.cancel()
        audioTask = nil
        activePolicy = nil
        cinemaVideoVerified = false
        decodeSwitchPending = false
        endCadence()
        if let session {
            self.session = nil
            closing = session.beginClose()
        }
    }

    private func renderFailed(_ result: Int32, generation token: UInt64) {
        guard token == generation, session != nil else { return }
        finishFailure(MTError(code: .dependencyUnavailable, message: Strings.playbackFailed,
                              detail: "libmpv render: \(result)"))
    }

    private func finishFailure(_ error: MTError, releaseLegacy: Bool = false) {
        if cinemaSurface != nil || releaseLegacy || session?.sourceFile != nil { retireSession() }
        fail(error)
    }

    private func clearNas() {
        nasOpenStarted = nil
        mountName = nil
        pendingInvalidations.removeAll()
        interrupted = false
    }

    private func drain(generation token: UInt64) {
        guard token == generation, let session else { return }
        var dirty = false
        // 每次最多处理有限批量，避免事件洪峰长期占用 actor。
        for _ in 0..<128 {
            guard let event = mpv_wait_event(session.handle, 0)?.pointee else { break }
            if event.event_id == MPV_EVENT_NONE {
                if dirty { publish() }
                return
            }
            switch event.event_id {
            case MPV_EVENT_HOOK:
                guard let hook = event.data?.assumingMemoryBound(to: mpv_event_hook.self).pointee else { continue }
                if event.reply_userdata == 8, let measured = session.milliseconds("duration"), measured > 0 {
                    duration = measured
                }
                // Release even for unseekable inputs with no duration. Never synthesize it.
                let result = mpv_hook_continue(session.handle, hook.id)
                if result < 0 {
                    finishFailure(MTError(code: .internalError, message: Strings.playbackFailed,
                                          detail: "on_loaded: \(result)"), releaseLegacy: true)
                    return
                }
            case MPV_EVENT_PLAYBACK_RESTART:
                if let cinemaSurface, !cinemaVideoVerified {
                    // Render API supports both hardware and software frames. In automatic mode a
                    // software-only codec must still become visible and expose the live decoder menu.
                    let renderHandle = session.renderHandle
                    cinemaVideoVerified = true
                    started = true; beginCadence(token: token)
                    Task { @MainActor in cinemaSurface.allowVideo(renderHandle) }
                }
                started = true
                updateActivePhase()
                dirty = true
            case MPV_EVENT_PROPERTY_CHANGE:
                guard state != .ended, state != .failed,
                      let data = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                      let value = data.data else { continue }
                switch event.reply_userdata {
                case 2: position = MpvSession.toMilliseconds(value.load(as: Double.self)) ?? position
                case 3: duration = MpvSession.toMilliseconds(value.load(as: Double.self)) ?? duration
                case 4: buffered = MpvSession.toMilliseconds(value.load(as: Double.self)) ?? 0
                case 5: paused = value.load(as: Int32.self) != 0; updateActivePhase()
                case 6: stalled = value.load(as: Int32.self) != 0; updateActivePhase()
                case 7:
                    // Property observations carry the value when queued; query current state so a
                    // late initial "no" does not invalidate an already established hardware path.
                    if cinemaVideoVerified, !decodeSwitchPending,
                       session.string("hwdec").map({ ["videotoolbox", "videotoolbox-copy"].contains($0) }) == true,
                       session.string("hwdec-current") == "no" {
                        finishFailure(MTError(code: .dependencyUnavailable,
                                              message: "影院播放的 VideoToolbox 硬解已失效"))
                        return
                    }
                    continue
                default: continue
                }
                dirty = true
            case MPV_EVENT_END_FILE:
                guard let detail = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee else { continue }
                buffered = 0
                if detail.reason == MPV_END_FILE_REASON_ERROR {
                    finishFailure(MTError(code: .internalError, message: Strings.playbackFailed,
                                          detail: "libmpv \(detail.error)"))
                } else {
                    if session.sourceFile != nil { retireSession() } else { endCadence() }
                    motionHealthTask?.cancel(); motionHealthTask=nil
                    state = .ended
                    if detail.reason == MPV_END_FILE_REASON_EOF, duration > 0 { position = duration }
                    publish()
                }
                return
            case MPV_EVENT_COMMAND_REPLY where event.reply_userdata == 1 && event.error < 0:
                finishFailure(MTError(code: .internalError, message: Strings.playbackFailed, detail: "libmpv \(event.error)"))
                return
            case MPV_EVENT_SHUTDOWN:
                finishFailure(MTError(code: .dependencyUnavailable, message: Strings.engineExited), releaseLegacy: true)
                return
            default: break
            }
        }
        if dirty { publish() }
        Task { [weak self] in await self?.drain(generation: token) }
    }

    private func updateActivePhase() {
        guard state != .failed, state != .ended else { return }
        if !started, cinemaSurface != nil { state = .loading }
        else if paused { state = .paused }
        else if !started { state = .loading }
        else { state = stalled ? .buffering : .playing }
    }

    private func fail(_ error: MTError) {
        state = .failed
        buffered = 0
        publish(error: error)
    }

    private func publish(error: MTError? = nil) {
        feed.send(MTPlaybackSnapshot(itemId: itemID, phase: state, positionMs: position,
                                     durationMs: duration, bufferAheadMs: buffered, error: error))
    }
}

// 仅复制 Sendable 值；不让 C 指针跨越 actor。每个订阅者只积压一张快照。
private final class SnapshotFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var current = MTPlaybackSnapshot(itemId: "", phase: .idle, positionMs: 0, durationMs: 0)
    private var listeners: [UUID: AsyncStream<MTPlaybackSnapshot>.Continuation] = [:]
    var snapshot: MTPlaybackSnapshot { lock.withLock { current } }

    func updates() -> AsyncStream<MTPlaybackSnapshot> {
        let id = UUID()
        let (stream, sink) = AsyncStream<MTPlaybackSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        sink.onTermination = { [weak self] _ in
            // 取消订阅可能与 yield 同时发生，不在终止回调里重入锁。
            Task { self?.remove(id) }
        }
        lock.withLock { listeners[id] = sink; _ = sink.yield(current) }
        return stream
    }

    private func remove(_ id: UUID) { lock.withLock { listeners[id] = nil } }

    func send(_ snapshot: MTPlaybackSnapshot) {
        lock.withLock {
            current = snapshot
            for sink in listeners.values { sink.yield(snapshot) }
        }
    }

    deinit { for sink in listeners.values { sink.finish() } }
}
#endif
