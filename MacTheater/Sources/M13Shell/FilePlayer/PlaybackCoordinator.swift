// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: PlaybackCoordinator.swift · 责任: 串行编排隔离文件页的播放与进度保存
import Combine
import ContractKit
import Foundation

/// 由宿主把 M06/M07 接口注入；不跨模块导入播放器，也不由页面解析本地路径。
@MainActor struct PlaybackPorts {
    let resolve: (FileMediaEntry) async throws -> MTMediaItem
    let updates: () -> AsyncStream<MTPlaybackSnapshot>
    let open: (MTMediaItem, Int64) async throws -> Void
    let pauseAndCapture: () async -> MTPlaybackSnapshot?
    let play: () async -> Void
    let seek: (Int64) async -> Void
    let stopAndCapture: () async -> MTPlaybackSnapshot?
    let save: (MTPlaybackSnapshot) async throws -> Void
}

/// Only the visible timeline subscribes. A position tick must not invalidate the
/// NSViewRepresentable hosting the movie (or its enclosing SwiftUI hierarchy).
@MainActor final class PlaybackClock: ObservableObject {
    private(set) var positionMs: Int64 = 0
    private var nextPaint = ContinuousClock.now
    func update(_ position: Int64, force: Bool = false) {
        let value = max(0, position)
        guard value != positionMs else { return }
        let now = ContinuousClock.now
        if force || now >= nextPaint {
            objectWillChange.send(); nextPaint = now + .milliseconds(250)
        }
        positionMs = value
    }
}

@MainActor final class PlaybackCoordinator: ObservableObject {
    @Published private(set) var phase: MTPlaybackPhase = .idle
    let clock = PlaybackClock()
    var positionMs: Int64 { clock.positionMs }
    @Published private(set) var durationMs: Int64 = 0
    @Published private(set) var mediaID: String?
    @Published private(set) var notice: String?

    private let ports: PlaybackPorts
    private let permits: @MainActor (FileMediaEntry) -> Bool
    private var entry: FileMediaEntry?
    private var epoch: UInt64 = 0
    private(set) var instance = UUID()
    private var trustRevision: UInt64 = 0
    private var queued: UInt64 = 0
    // 仅在串行命令内设置/消费，绝不从此刻 UI 选中的行反推待保存 ID。
    private var ownedID: String?
    private var tail: Task<Void, Never>?
    private var opening: Task<Void, Never>?
    private var observation: Task<Void, Never>?

    init(ports: PlaybackPorts, permits: @escaping @MainActor (FileMediaEntry) -> Bool) {
        self.ports = ports
        self.permits = permits
    }

    func open(_ selected: FileMediaEntry) {
        invalidate()
        notice = nil
        guard permits(selected) else { sourceLost(); return }
        entry = selected
        phase = .loading
        let token = epoch
        enqueue { [self] in
            await stopOwned()
            guard allowed(token) else { return }
            let work = Task { await self.performOpen(selected, token) }
            opening = work
            await work.value
            opening = nil
        }
    }

    private func performOpen(_ selected: FileMediaEntry, _ token: UInt64) async {
        guard allowed(token) else { return }
        do {
            let item = try await ports.resolve(selected)
            guard allowed(token) else { return }
            mediaID = item.id
            clock.update(item.positionMs, force: true)
            // 先订阅再提交；即使 open 挂起时首帧已到，也不会把已播放退回 loading。
            let stream = ports.updates()
            var replay = stream.makeAsyncIterator()
            // M07 的订阅会立即重放最近值（同一媒体 ID 也可能是上轮 playing）。在提交
            // open 前消费它；不能依赖收到 loading，bufferingNewest(1) 可能合并短暂阶段。
            guard await replay.next() != nil else {
                if allowed(token) { fail(Strings.FilePlayback.updatesEnded) }
                return
            }
            guard allowed(token) else { return }
            observation = Task { [weak self] in
                for await snapshot in stream {
                    guard !Task.isCancelled, let self, self.allowed(token) else { break }
                    guard snapshot.itemId == item.id, snapshot.phase != .idle else { continue }
                    let duration = max(0, snapshot.durationMs)
                    if self.durationMs != duration { self.durationMs = duration }
                    self.clock.update(snapshot.positionMs, force: snapshot.phase != .playing)
                    if self.phase != snapshot.phase { self.phase = snapshot.phase }
                    if snapshot.phase == .failed {
                        self.fail(Strings.FilePlayback.openFailed)
                        return
                    }
                }
                guard !Task.isCancelled, let self, self.allowed(token), self.phase != .ended else { return }
                self.fail(Strings.FilePlayback.updatesEnded)
            }
            ownedID = item.id
            try await ports.open(item, item.positionMs)
            _ = allowed(token) // 提交成功不是起播证据。
        } catch {
            guard allowed(token) else { return }
            fail(Strings.FilePlayback.openFailed)
        }
    }

    func requestPauseState(_ paused: Bool, generation: UUID, deadline: ContinuousClock.Instant) -> Task<Void, Never> {
        return enqueue { [self] in
            guard !Task.isCancelled, ContinuousClock.now < deadline, instance == generation,
                  let entry, permits(entry), let id = mediaID, ownedID == id else { return }
            if paused && phase == .playing {
                let snapshot = await ports.pauseAndCapture()
                await persist(snapshot, expected: id)
            } else if !paused && phase == .paused { await ports.play() }
        }
    }

    func pause() {
        guard let entry, let id = mediaID, controlsAvailable else { return }
        let trust = trustRevision
        enqueue { [self] in
            guard trust == trustRevision, permits(entry), ownedID == id else { return }
            let snapshot = await ports.pauseAndCapture()
            // 已提交的暂停在其后的退出/重开之前保存，即使调用方没有逐次等待。
            await persist(snapshot, expected: id)
        }
    }

    private var controlsAvailable: Bool { phase == .playing || phase == .paused || phase == .buffering }

    func resume() {
        guard let entry, let id = mediaID, controlsAvailable else { return }
        let trust = trustRevision
        enqueue { [self] in
            guard trust == trustRevision, permits(entry), ownedID == id else { return }
            await ports.play()
        }
    }

    func seek(toMs position: Int64) {
        guard let entry, let id = mediaID, controlsAvailable else { return }
        let trust = trustRevision
        enqueue { [self] in
            guard trust == trustRevision, permits(entry), ownedID == id else { return }
            await ports.seek(durationMs > 0 ? min(durationMs, max(0, position)) : max(0, position))
        }
    }

    func exit() {
        invalidate()
        enqueue { [self] in await stopOwned() }
    }

    /// 失信的同步通知立即撤销本代：即使下一步恢复为可信，也不能悄悄续播。
    func sourceChanged() {
        if let entry, !permits(entry) { sourceLost() }
    }

    func drain() async {
        var sequence: UInt64
        repeat { sequence = queued; await tail?.value } while queued != sequence
    }

    private func sourceLost() {
        trustRevision &+= 1
        fail(Strings.FilePlayback.sourceLost)
    }

    private func fail(_ message: String) {
        invalidate()
        phase = .failed
        notice = message
        enqueue { [self] in await stopOwned() }
    }

    private func invalidate() {
        instance = UUID()
        epoch &+= 1
        entry = nil
        observation?.cancel(); observation = nil
        opening?.cancel()
        mediaID = nil
        phase = .idle
        clock.update(0, force: true); durationMs = 0
    }

    private func allowed(_ token: UInt64) -> Bool {
        guard token == epoch, let entry else { return false }
        guard permits(entry) else { sourceLost(); return false }
        return true
    }

    @discardableResult
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        queued &+= 1
        let prior = tail
        let pending = Task { await prior?.value; await operation() }
        tail = pending
        return pending
    }

    private func stopOwned() async {
        guard let id = ownedID else { return }
        ownedID = nil
        let snapshot = await ports.stopAndCapture()
        await persist(snapshot, expected: id)
    }

    private func persist(_ snapshot: MTPlaybackSnapshot?, expected id: String) async {
        // nil 表示播放器未取得可保存位置；不得凭 UI 进度补造快照。
        guard let snapshot else { return }
        guard snapshot.itemId == id else { notice = Strings.FilePlayback.saveFailed; return }
        do { try await ports.save(snapshot) }
        catch { notice = Strings.FilePlayback.saveFailed }
    }

    deinit { observation?.cancel(); opening?.cancel() }
}
