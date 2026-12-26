// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Foundation

/// In-memory fixture. Never opens a media URI, starts a decoder, emits sound, or writes configuration.
public final class NullPlayback: MTPlaybackControlling, MTPlaybackObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var current = MTPlaybackSnapshot(itemId: "", phase: .idle, positionMs: 0, durationMs: 0)
    private var observers: [UUID: AsyncStream<MTPlaybackSnapshot>.Continuation] = [:]
    public init() {}
    public var phase: MTPlaybackPhase { lock.withLock { current.phase } }
    public var isPlaying: Bool { phase == .playing }
    public var bufferAheadMs: Int64 { 0 }

    public func updates() -> AsyncStream<MTPlaybackSnapshot> {
        let (stream, sink) = AsyncStream<MTPlaybackSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        sink.onTermination = { [weak self] _ in self?.remove(token) }
        lock.withLock { observers[token] = sink; _ = sink.yield(current) }
        return stream
    }
    private func remove(_ token: UUID) { _ = lock.withLock { observers.removeValue(forKey: token) } }
    deinit { for sink in observers.values { sink.finish() } }

    private func change(_ make: (MTPlaybackSnapshot) -> MTPlaybackSnapshot) {
        lock.withLock {
            let next = make(current)
            guard next.itemId != current.itemId || next.phase != current.phase || next.positionMs != current.positionMs || next.durationMs != current.durationMs else { return }
            current = next
            for sink in observers.values { sink.yield(next) }
        }
    }
    /// Route entry/exit updates the same observable fixture used for presentation of passive alerts.
    public func setMockPlaying(_ playing: Bool) {
        change { _ in MTPlaybackSnapshot(itemId: playing ? "t09.mock" : "", phase: playing ? .playing : .idle,
                                         positionMs: 0, durationMs: 0) }
    }
    public func open(item: MTMediaItem, startAtMs: Int64) async throws {
        change { _ in MTPlaybackSnapshot(itemId: item.id, phase: .playing,
                                         positionMs: min(max(0, item.durationMs), max(0, startAtMs)), durationMs: max(0, item.durationMs)) }
    }
    private func updated(_ old: MTPlaybackSnapshot, phase: MTPlaybackPhase? = nil, position: Int64? = nil) -> MTPlaybackSnapshot {
        guard old.phase != .idle else { return old }
        return MTPlaybackSnapshot(itemId: old.itemId, phase: phase ?? old.phase,
                                  positionMs: min(old.durationMs, max(0, position ?? old.positionMs)), durationMs: old.durationMs)
    }
    public func play() async { change { updated($0, phase: .playing) } }
    public func pause() async { change { updated($0, phase: .paused) } }
    public func seek(toMs: Int64) async { change { updated($0, position: toMs) } }
    public func seek(byMs delta: Int64) async {
        change {
            let (sum, overflow) = $0.positionMs.addingReportingOverflow(delta)
            return updated($0, position: overflow ? (delta < 0 ? 0 : $0.durationMs) : sum)
        }
    }
    public func setVolume(_ v: Double) async {}
    public func selectAudioTrack(index: Int) async {}
    public func selectSubtitle(index: Int?) async {}
    public func stop() async { setMockPlaying(false) }
}

public typealias NullPlaybackObserver = NullPlayback

/// T09 does not present a text keyboard; callers observe cancellation, not confirmation of an empty string.
public struct NullTextInput: MTTextInputPresenting {
    public init() {}
    @MainActor public func present(initial: String, prompt: String, mode: MTTextInputMode) async -> String? { nil }
}
